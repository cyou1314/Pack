import CryptoKit
import Foundation
import PackCore
import XCTest

private typealias Channel = WorkspaceDeviceTransport

/// Synthetic issuer only. No URLs, platform credentials or service-side
/// authorization claims. Both clients pin a verification key before exchange.
@MainActor
private final class DeviceFixtureIssuer {
    let key = Curve25519.Signing.PrivateKey()
    var serverTime = Date(timeIntervalSince1970: 1_800_000_000)
    var records = [Channel.Observation]()
    var replies = [Channel.Signed]()
    var calls = 0
    var loseNext = false
    var replay = false
    var corrupt = false
    var stray: Channel.Observation?
    var late: (() -> Void)?

    func respond(_ query: Channel.Request) throws -> Channel.Signed {
        calls += 1
        if replay, let previous = replies.last { return previous }
        if let event = query.mutation {
            records.removeAll { $0.event.id == event.id && (event.kind == .remove || $0.event.kind == event.kind) }
            records.append(.init(event: event, accepted: serverTime))
        }
        if loseNext {
            loseNext = false
            throw URLError(.networkConnectionLost)
        }
        var observed = records
        if let stray { observed.append(stray) }
        let body = Channel.Receipt(request: query, serverNow: serverTime, observations: observed)
        let bytes = try JSONEncoder().encode(body)
        var signature = try key.signature(for: Channel.Receipt.signatureInput(bytes))
        if corrupt { signature[0] ^= 1 }
        let signed = Channel.Signed(payload: bytes, signature: signature)
        replies.append(signed)
        late?()
        return signed
    }
}

final class WorkspaceDeviceTransportTests: XCTestCase {
    @MainActor
    func testTwoPinnedClientsLossReopenReplayTamperAndRemoval() async throws {
        let scope = try WorkspaceDeviceDirectory.Scope(vault: UUID(), account: "subject", workspace: "space")
        let server = DeviceFixtureIssuer()
        var aDisk: Data?, bDisk: Data?
        var clock: Double = 2
        let a = try Channel(scope: scope, save: { aDisk = $0 }, pinned: server.key.publicKey,
                            now: { clock }, exchange: { try server.respond($0) })
        var b = try Channel(scope: scope, save: { bDisk = $0 }, pinned: server.key.publicKey,
                            now: { clock }, exchange: { try server.respond($0) })
        do { try await b.refresh(); XCTFail("implicit consent") }
        catch { XCTAssertEqual(error as? Channel.Problem, .inactive) }
        XCTAssertEqual(server.calls, 0)
        server.loseNext = true
        do { try await a.optIn(alias: "home"); XCTFail("lost registration ACK") }
        catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        XCTAssertEqual(a.devices.first?.membership, .pending)
        try await a.refresh() // authoritative read, not another registration
        let id = try XCTUnwrap(a.devices.first?.id)
        XCTAssertEqual(a.devices.first?.membership, .registered)
        try await b.optIn(alias: "studio")
        let before = try XCTUnwrap(b.devices.first { $0.id == id })
        XCTAssertNil(before.alias)
        XCTAssertEqual(before.presence, .unknown)
        try await a.heartbeat()
        server.corrupt = true
        let saved = bDisk
        do { try await b.refresh(); XCTFail("tampered signature") }
        catch { XCTAssertEqual(error as? Channel.Problem, .invalid) }
        server.corrupt = false
        XCTAssertEqual(bDisk, saved)
        try await b.refresh()
        XCTAssertEqual(b.devices.first { $0.id == id }?.presence, .online)
        clock += 120
        XCTAssertEqual(b.devices.first { $0.id == id }?.presence, .unknown)
        server.replay = true
        do { try await b.refresh(); XCTFail("old signed nonce accepted") }
        catch { XCTAssertEqual(error as? Channel.Problem, .invalid) }
        server.replay = false
        let other = try WorkspaceDeviceDirectory.Scope(vault: UUID(), account: "subject", workspace: "space")
        let wrong = try WorkspaceDeviceDirectory(scope: other) { _ in }
        server.stray = .init(event: try wrong.optIn(alias: "unrelated"), accepted: server.serverTime)
        do { try await b.refresh(); XCTFail("cross-scope event") }
        catch { XCTAssertEqual(error as? Channel.Problem, .invalid) }
        server.stray = nil
        b.stop()
        b = try Channel(scope: scope, checkpoint: XCTUnwrap(bDisk), save: { bDisk = $0 }, pinned: server.key.publicKey,
                        now: { clock }, exchange: { try server.respond($0) })
        try await b.optIn(alias: "studio")
        XCTAssertEqual(b.devices.first { $0.id == id }?.presence, .unknown)
        try await a.heartbeat()
        server.serverTime = server.serverTime.addingTimeInterval(121)
        try await b.refresh()
        XCTAssertEqual(b.devices.first { $0.id == id }?.presence, .unknown)
        try await b.removePeer(id)
        XCTAssertEqual(b.devices.first { $0.id == id }?.membership, .removed)
        try await a.refresh()
        XCTAssertEqual(a.devices.first { $0.id == id }?.membership, .removed)
        XCTAssertNotNil(aDisk)
        let count = server.calls
        do { try await a.heartbeat(); XCTFail("removed ID issued heartbeat") } catch {}
        XCTAssertEqual(server.calls, count)
        server.late = { b.stop() }
        do { try await b.refresh(); XCTFail("late callback") }
        catch { XCTAssertEqual(error as? Channel.Problem, .inactive) }
        server.late = nil
        print("PASS pinned device receipt: two clients; ACK loss, forged signature, replay, foreign scope, age and logout")
    }
}
