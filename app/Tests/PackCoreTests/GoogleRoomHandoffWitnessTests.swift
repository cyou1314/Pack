import CryptoKit
import Foundation
import XCTest
@testable import PackApp

final class GoogleRoomHandoffWitnessTests: XCTestCase {
    private let room = 7
    private let task = 83
    private let id = String(repeating: "b", count: 32)
    private let instance = String(repeating: "a", count: 32)
    private let peer = PackMac(name: "fixture receiver", key: Data(repeating: 7, count: 32))

    private func binding(epoch: UUID, host: String = "https://pack.example.test/mcp", scope: String = "1:2:room",
                         receiver: String? = nil) -> GoogleRoomHandoffWitness.Binding {
        .init(loginEpoch: epoch, senderPublicKey: Data(repeating: 3, count: 32), endpoint: host,
              scope: scope, room: room, task: task, recipient: receiver ?? peer.id)
    }

    private func receipt(moved: Bool, fresh: Bool = false, invalid: Bool = false,
                         actor: Int = 3) -> GoogleRoomReceipt {
        let snapshot = RoomTransfer(id: id, version: 1, title: "Fixture", brief: "No provider calls", memory: "Example",
            items: [.init(source: task, work: "Review", checkpoint: "", review: false)])
        return GoogleRoomReceipt(snapshot: snapshot, digest: id + id, moved: moved,
            handoff: invalid ? nil : .init(instance: instance, actor: actor, room: room, task: task,
                                           recipient: peer.id, freshStop: fresh))
    }

    func testLegacyAndExistingStopCannotAuthorizeUploadOrChangeSource() throws {
        let epoch = UUID()
        let current = binding(epoch: epoch)
        var legacy = GoogleRoomHandoffWitness(binding: current, receipt: receipt(moved: false, invalid: true))
        XCTAssertEqual(legacy.phase, .unsupported)
        XCTAssertThrowsError(try legacy.beginStop(current: current))
        var existing = GoogleRoomHandoffWitness(binding: current, receipt: receipt(moved: true, fresh: true))
        XCTAssertEqual(existing.phase, .stoppedElsewhere)
        XCTAssertThrowsError(try existing.beginUpload(current: current))
        XCTAssertTrue(existing.status.contains("无法判断之前是否上传"))

        var active = GoogleRoomHandoffWitness(binding: current, receipt: receipt(moved: false))
        for foreign in [binding(epoch: UUID()), binding(epoch: epoch, host: "https://different.example.test/mcp"),
                        binding(epoch: epoch, scope: "8:2:room"), binding(epoch: epoch, receiver: String(repeating: "c", count: 64))] {
            XCTAssertThrowsError(try active.beginStop(current: foreign))
        }
        _ = try active.beginStop(current: current)
        XCTAssertThrowsError(try active.confirmStop(receipt(moved: true, fresh: true, actor: 4), current: current))
        XCTAssertEqual(active.phase, .stopUnconfirmed)
        XCTAssertTrue(active.status.contains("本次未调用上传"))
        XCTAssertThrowsError(try active.beginStop(current: current))
        XCTAssertThrowsError(try active.beginUpload(current: current))
        try active.confirmStop(receipt(moved: true), current: current)
        XCTAssertThrowsError(try active.beginUpload(current: current))
    }

    @MainActor
    func testVersionedConfirmationNeverUsesOldWriteEvenIfItWouldStopSource() async throws {
        enum OldHub: Error { case missingTool }
        let review = receipt(moved: false)
        let proof = try XCTUnwrap(review.handoff)
        var calls = [String]()
        var stopped = false
        @MainActor func oldOnly(_ tool: String, _ args: [String: Any]) async throws -> [String: Any] {
            calls.append(tool)
            guard tool == "room_team_move" else { throw OldHub.missingTool }
            if let confirm = args["confirm"] as? String, !confirm.isEmpty { stopped = true }
            return ["moved": stopped]
        }
        // A compatible read is safe; switching to an old server between
        // preview and confirm must not feed the legacy irreversible route.
        _ = try await GoogleRoomHandoffRoute.call(room: room, task: task, recipient: peer.id, confirm: "",
                                                source: nil, invoke: oldOnly)
        do {
            _ = try await GoogleRoomHandoffRoute.call(room: room, task: task, recipient: peer.id, confirm: review.digest,
                                                    source: proof, invoke: oldOnly)
            XCTFail("an old Hub cannot perform the versioned stop")
        } catch OldHub.missingTool {}
        XCTAssertEqual(calls, ["room_team_move", "room_team_move_v1"])
        XCTAssertFalse(stopped)
        // Prove the fixture actually has the older unsafe mutating path,
        // not one that merely rejects all writes.
        _ = try await oldOnly("room_team_move", ["confirm": review.digest])
        XCTAssertTrue(stopped)
        print("PASS old Hub contract: preview allowed, versioned stop missing, legacy mutation would stop but was never used")
    }

    @MainActor
    func testOnlyNewBoundStopCanSendOnceEvenIf401RedirectOrLostResponse() async throws {
        for failure in ["unauthorized", "redirect", "redirected-success", "lost-response"] {
            let current = binding(epoch: UUID())
            var witness = GoogleRoomHandoffWitness(binding: current, receipt: receipt(moved: false))
            _ = try witness.beginStop(current: current)
            try witness.confirmStop(receipt(moved: true, fresh: true), current: current)
            XCTAssertEqual(witness.phase, .stoppedHere)
            XCTAssertTrue(witness.status.contains("本次未启动上传"))
            let original = GoogleIdentity(subject: "fixture", email: "fixture@example.test",
                token: "fixture-access", expires: Date().addingTimeInterval(600), epoch: current.loginEpoch)
            var calls: [String] = []
            var exchanges = 0
            let renewal = GoogleLoginRenewal(clientID: original.clientID, subject: original.subject,
                epoch: original.epoch, identity: original,
                remembered: .init(clientID: original.clientID, subject: original.subject, token: "fixture-refresh"),
                exchange: { _ in exchanges += 1; throw GoogleConnectionError.revoked },
                save: { _ in XCTFail("no credential mutation") }, invalidated: { _, _ in })
            let drive = PackDrive(identity: original,
                                  cipher: GoogleRoomCipher(subject: original.subject, secret: .init()),
                                  renewal: renewal) { request, _ in
                calls.append(request.httpMethod ?? "")
                if failure == "unauthorized" { throw GoogleConnectionError.expired }
                if failure == "lost-response" { throw URLError(.networkConnectionLost) }
                let url = failure == "redirected-success"
                    ? URL(string: "https://other.example.test/") : request.url
                let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(url),
                    statusCode: failure == "redirect" ? 307 : 200, httpVersion: "HTTP/1.1", headerFields: nil))
                try GoogleHTTP.checkHandoffResponse(response, for: request)
                XCTFail("strict handoff accepted a redirected or redirectable response")
                return Data()
            }
            let snapshot = try witness.beginUpload(current: current)
            do {
                try await drive.send(snapshot, to: peer, sealed: Data("synthetic only".utf8))
                XCTFail("a lost or rejected response cannot be acknowledged")
            } catch { }
            XCTAssertEqual(calls, ["POST"])
            XCTAssertEqual(exchanges, 0)
            XCTAssertEqual(witness.phase, .uploadUnconfirmed)
            XCTAssertThrowsError(try witness.beginUpload(current: current))
            XCTAssertTrue(witness.status.contains("可能已接收"))
            let reopened = GoogleRoomHandoffWitness(binding: current, receipt: receipt(moved: true))
            XCTAssertEqual(reopened.phase, .stoppedElsewhere)
        }
        print("PASS one-shot handoff: new same-scope source receipt, POST consumed before 401/redirect/loss, no replay after reopen")
    }
}
