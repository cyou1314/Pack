import CryptoKit
import Foundation
import XCTest
@testable import PackApp

final class SharedHubPreflightTests: XCTestCase {
    private typealias Check = SharedHubPreflight
    private typealias Key = P256.Signing.PrivateKey

    // No discovery, sockets, credentials or Keychain. Independent, in-memory
    // installation keys only; neither identity comes from a local trial.
    private struct Fixture {
        let a = Key()
        let b = Key()
        let hub = Key()
        let owner = UUID()
        let workspace = UUID()
        let generation = UUID()
        let first = UUID()
        let second = UUID()
        let epochA = UUID()
        let epochB = UUID()
        let endpoint = "https://fixture.pinggy-free.link/mcp"

        func pin(endpoint: String? = nil, key: Key? = nil, owner: UUID? = nil,
                 workspace: UUID? = nil, generation: UUID? = nil, second: UUID? = nil,
                 epochB: UUID? = nil, peer: Key? = nil, reverse: Bool = false) -> Check.Pin {
            let left = Check.Pin.Device(id: first, generation: epochA, publicKey: a.publicKey.x963Representation)
            let right = Check.Pin.Device(id: second ?? self.second, generation: epochB ?? self.epochB,
                                         publicKey: (peer ?? b).publicKey.x963Representation)
            return .init(endpoint: endpoint ?? self.endpoint,
                         hubKeySHA256: Data(SHA256.hash(data: (key ?? hub).publicKey.x963Representation)),
                         owner: owner ?? self.owner, workspace: workspace ?? self.workspace,
                         authorityGeneration: generation ?? self.generation,
                         local: reverse ? right : left, peer: reverse ? left : right)
        }

        func evidence(_ pair: Check.Pin?, url: String? = nil, key: Key? = nil) -> Check.Evidence {
            .init(tlsEndpoint: url ?? pair?.endpoint ?? endpoint,
                  hubPublicKey: (key ?? hub).publicKey.x963Representation, activeOwnerPair: pair)
        }

        @MainActor
        func sign(_ check: Check, reverse: Bool = false) throws -> (Data, Data, Data) {
            let local = try (reverse ? b : a).signature(for: check.localMessage).rawRepresentation
            let peer = try (reverse ? a : b).signature(for: check.peerMessage).rawRepresentation
            let service = try hub.signature(for: check.hubMessage(local: local, peer: peer)).rawRepresentation
            return (local, peer, service)
        }
    }

    @MainActor
    func testLocalControlNeverOffersRemoteOrCrossWorkspace() {
        let a = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/trial/a"), id: "A")
        let b = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/trial/b"), id: "A")
        let target = PackTrialLaunch.hubURL
        XCTAssertEqual(Check.inspect(a, launched: a, active: a, ownerEndpoint: target), .localOnly)
        XCTAssertEqual(Check.inspect(a, launched: a, active: a, ownerEndpoint: nil), .ownerUnavailable)
        XCTAssertEqual(Check.inspect(a, launched: nil, active: a, ownerEndpoint: target), .contextChanged)
        XCTAssertEqual(Check.inspect(a, launched: a, active: b, ownerEndpoint: target), .contextChanged)
        XCTAssertEqual(Check.inspect(a, launched: a, active: a, ownerEndpoint: Fixture().endpoint), .contextChanged)
        XCTAssertTrue(Check.Report.localOnly.permitsLocalPresence)
        for report in [Check.Report.ownerUnavailable, .contextChanged, .offlineProofOnly] {
            XCTAssertFalse(report.permitsLocalPresence)
        }
    }

    @MainActor
    func testIndependentInstallationsMustEachObtainFreshProofFromSameHub() throws {
        let f = Fixture()
        for reverse in [false, true] {
            let pin = f.pin(reverse: reverse)
            let evidence = f.evidence(pin)
            let check = try Check(approved: pin, current: evidence)
            let (a, b, hub) = try f.sign(check, reverse: reverse)
            XCTAssertEqual(try check.check(current: evidence, local: a, peer: b, hub: hub), .offlineProofOnly)
            XCTAssertThrowsError(try check.check(current: evidence, local: a, peer: b, hub: hub))
            let next = try Check(approved: pin, current: evidence)
            XCTAssertThrowsError(try next.check(current: evidence, local: a, peer: b, hub: hub))
        }
        print("PASS shared Hub preflight: two independent signing keys, same pinned Hub, offline only; no connection")
    }

    @MainActor
    func testNoApprovalAmbiguousEndpointOrClonedInstallation() {
        let f = Fixture()
        XCTAssertThrowsError(try Check(approved: nil, current: f.evidence(f.pin())))
        for value in [PackTrialLaunch.hubURL, "http://fixture.pinggy-free.link/mcp", f.endpoint + "?token=fixture",
                      "https://owner@fixture.pinggy-free.link/mcp", "https://fixture.pinggy-free.link:443/mcp",
                      "https://fixture.pinggy-free.link/%6dcp", "https://a.b.pinggy-free.link/mcp",
                      "https://xn--a.pinggy-free.link/mcp", "https://fixture.pinggy-free.link.invalid/mcp",
                      f.endpoint + "#suffix", f.endpoint + "\n"] {
            let pin = f.pin(endpoint: value)
            XCTAssertThrowsError(try Check(approved: pin, current: f.evidence(pin)))
        }
        for bad in [f.pin(second: f.first), f.pin(peer: f.a), f.pin(peer: f.hub)] {
            XCTAssertThrowsError(try Check(approved: bad, current: f.evidence(bad)))
        }
    }

    @MainActor
    func testOwnerWorkspaceHubDeviceAndEpochRecheckedEvenOnValidSignatures() throws {
        let f = Fixture()
        let pin = f.pin()
        let good = f.evidence(pin)
        let changed: [Check.Evidence] = [f.evidence(nil), f.evidence(pin, key: Key()),
                       f.evidence(pin, url: "https://other.pinggy-free.link/mcp"),
                       f.evidence(f.pin(owner: UUID())), f.evidence(f.pin(workspace: UUID())),
                       f.evidence(f.pin(generation: UUID())), f.evidence(f.pin(epochB: UUID())),
                       f.evidence(f.pin(second: UUID())), f.evidence(f.pin(peer: Key())),
                       f.evidence(f.pin(reverse: true))]
        for state in changed {
            XCTAssertThrowsError(try Check(approved: pin, current: state))
            let check = try Check(approved: pin, current: good)
            let (a, b, hub) = try f.sign(check)
            XCTAssertThrowsError(try check.check(current: state, local: a, peer: b, hub: hub))
            XCTAssertThrowsError(try check.check(current: good, local: a, peer: b, hub: hub))
        }
    }

    @MainActor
    func testSignatureLossDelayAndClockRegressionFailClosed() throws {
        let f = Fixture()
        let pin = f.pin()
        let good = f.evidence(pin)
        let tick = ContinuousClock().now
        let wall = Date()
        for i in 0..<7 {
            let check = try Check(approved: pin, current: good, now: tick, date: wall)
            let (a, b, hub) = try f.sign(check)
            let bad = Data(repeating: 0, count: 64)
            let delta = i == 3 ? 30 : (i == 4 ? -1 : 0)
            let date = wall.addingTimeInterval(i == 5 ? 30 : (i == 6 ? -1 : 0))
            XCTAssertThrowsError(try check.check(current: good, local: i == 0 ? bad : a,
                                                  peer: i == 1 ? bad : b, hub: i == 2 ? bad : hub,
                                                  now: tick.advanced(by: .seconds(delta)), date: date))
        }
    }
}
