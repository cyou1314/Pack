import Foundation
import XCTest
@testable import PackApp

final class HubPresenceTests: XCTestCase {
    func testFreshnessIncludesFullRoundTripAndNeverInfersOffline() {
        let device = HubPresenceSession.Device(id: "fixture", age: 85000)
        XCTAssertTrue(device.recent(elapsed: .seconds(4)))
        XCTAssertFalse(device.recent(elapsed: .seconds(5)))
        XCTAssertFalse(device.recent(elapsed: .seconds(-1)))
        XCTAssertFalse(HubPresenceSession.Device(id: "unknown", age: -1).recent(elapsed: .zero))
    }

    @MainActor
    func testPackagedHubPresence() async throws {
        guard let folder = ProcessInfo.processInfo.environment["PACK_TEST_LOCAL_PRESENCE"] else {
            throw XCTSkip("requires temporary packaged trial Hub")
        }
        let work = URL(fileURLWithPath: folder, isDirectory: true)
        let root = work.deletingLastPathComponent()
        guard work.lastPathComponent == "chat-destination",
              root.lastPathComponent.hasPrefix("pack-trial-zero-cost-") else { throw HubPresenceSession.Problem.invalid }
        let foreign = root.appendingPathComponent("other-presence-owner")
        func session(_ dir: URL) throws -> PackTrialLaunch.Session {
            let id = try String(contentsOf: dir.appendingPathComponent(".pack-trial-id"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(workspace: dir, id: id)
        }
        func client(_ dir: URL, _ field: String) throws -> HubClient {
            let raw = try Data(contentsOf: dir.appendingPathComponent("config.json"))
            guard let config = try JSONSerialization.jsonObject(with: raw) as? [String: String],
                  config["hubUrl"] == PackTrialLaunch.hubURL, let token = config[field], !token.isEmpty
            else { throw HubPresenceSession.Problem.invalid }
            return HubClient(cfg: PackConfig(hubUrl: PackTrialLaunch.hubURL, token: token, ownerToken: nil))
        }
        let selected = try session(work)
        let first = try client(work, "ownerToken")
        let second = try client(work, "ownerToken")
        let outside = try client(foreign, "ownerToken")
        let dispatcher = try client(work, "token")
        let tool = "trial_device_presence"
        var last = [String: String]()
        var receipt: [String: Any]?
        var replayReply = false
        let a = HubPresenceSession(session: selected) { packet, proof in
            if replayReply, let receipt { return receipt }
            let result = try await first.roomWorkerCall(tool, ["packet": packet, "proof": proof])
            receipt = result
            return result
        }
        let b = HubPresenceSession(session: selected) { packet, proof in
            last = ["packet": packet, "proof": proof]
            return try await second.roomWorkerCall(tool, last)
        }
        @MainActor func reject(_ client: HubClient, _ args: [String: String]) async {
            do {
                _ = try await client.roomWorkerCall(tool, args)
                XCTFail("Hub accepted a stale, unauthenticated or replayed assertion")
            } catch HubError.toolError(_) { }
            catch { XCTFail("Expected explicit owner Hub rejection, not a transport failure") }
        }
        try await a.perform("register")
        XCTAssertEqual(a.devices.count, 1)
        XCTAssertEqual(a.devices.first?.age, -1)
        try await b.perform("register")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(b.devices.count, 2)
        try await b.perform("beat")
        let previous = last
        XCTAssertFalse(previous.isEmpty)
        try await a.perform("beat")
        let seen = try XCTUnwrap(a.devices.first { $0.id == b.id })
        XCTAssertTrue(seen.recent(elapsed: .zero))
        try await b.perform("read")
        await reject(first, previous) // delayed/replayed heartbeat
        await reject(first, ["packet": try XCTUnwrap(last["packet"]), "proof": String(repeating: "0", count: 128)])
        for (context, connection) in [(selected, outside), (selected, dispatcher), (try session(foreign), second)] {
            let wrong = HubPresenceSession(session: context) { packet, proof in
                try await connection.roomWorkerCall(tool, ["packet": packet, "proof": proof])
            }
            do {
                try await wrong.perform("register")
                XCTFail("cross-owner, dispatcher or foreign workspace enrollment")
            } catch HubError.toolError(_) { }
        }
        try await a.perform("revoke", target: b.id)
        XCTAssertEqual(a.devices.map(\.id), [a.id])
        do {
            try await b.perform("beat")
            XCTFail("removed client revived")
        } catch HubError.toolError(_) { }
        try await a.perform("read")
        XCTAssertEqual(a.devices.map(\.id), [a.id])
        replayReply = true
        do {
            try await a.perform("read")
            XCTFail("replayed signed response")
        } catch HubPresenceSession.Problem.invalid { }
        XCTAssertTrue(a.devices.isEmpty)
        let fresh = HubPresenceSession(session: selected) { packet, proof in
            try await second.roomWorkerCall(tool, ["packet": packet, "proof": proof])
        }
        try await fresh.perform("register")
        try await fresh.perform("disconnect")
        XCTAssertTrue(fresh.devices.isEmpty)
        let marker = work.appendingPathComponent("presence-proof")
        try Data("verified".utf8).write(to: marker)
        print("PASS trial presence: actual packaged Hub; two signing clients; replay, foreign owner/workspace, dispatcher and revoked device denied")
    }
}
