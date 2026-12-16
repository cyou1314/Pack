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
    private func scope(_ session: PackTrialLaunch.Session, roomGeneration: Int = 1, clientGeneration: Int = 1,
                       url: String = PackTrialLaunch.hubURL) -> HubPresenceMonitor.StartScope {
        .init(session: session, target: AgentRoomReplyTarget(roomID: 1, room: "fixture",
            hubURL: url, clientGeneration: clientGeneration, roomGeneration: roomGeneration))
    }

    @MainActor
    func testStartConfirmationCannotCrossRoomConnectionOrTrial() throws {
        let trial = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/isolation"), id: "trial")
        let other = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/another"), id: "other")
        let monitor = HubPresenceMonitor()
        let original = scope(trial)
        var opens = 0
        @MainActor func open(_ scope: HubPresenceMonitor.StartScope) throws -> HubPresenceSession {
            opens += 1
            throw HubPresenceSession.Problem.inactive
        }
        XCTAssertNil(monitor.prepare(nil))
        XCTAssertNil(monitor.prepare(scope(trial, url: "https://example.invalid")))
        let changed: [HubPresenceMonitor.StartScope?] = [
            nil, scope(other), scope(trial, roomGeneration: 2), scope(trial, clientGeneration: 2)
        ]
        for target in changed {
            let consent = try XCTUnwrap(monitor.prepare(original))
            monitor.start(consent, current: target, open: open)
            monitor.start(consent, current: original, open: open) // ABA cannot revive the consumed ticket.
        }
        XCTAssertEqual(opens, 0)
        let superseded = try XCTUnwrap(monitor.prepare(original))
        let current = try XCTUnwrap(monitor.prepare(original))
        XCTAssertNotEqual(superseded, current)
        monitor.start(superseded, current: original, open: open)
        XCTAssertEqual(opens, 0)
        monitor.stop()
        monitor.start(current, current: original, open: open)
        XCTAssertEqual(opens, 0, "disconnect/disappearance clears unconsumed consent")
        let fresh = try XCTUnwrap(monitor.prepare(original))
        monitor.start(fresh, current: original, open: open)
        monitor.start(fresh, current: original, open: open)
        XCTAssertEqual(opens, 1)
        print("PASS local presence consent: stale room/trial/connection, superseded review, cancellation and replay rejected")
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
        // Drive the real monitor and short-lived local Hub lease. Simulate
        // one accepted heartbeat whose reply never reached the App.
        let monitor = HubPresenceMonitor()
        let approvedScope = scope(selected)
        var actions: [String] = []
        var lost: [String: String] = [:]
        var registrations = 0
        var loseBeat = true
        @MainActor func channel(_ scope: HubPresenceMonitor.StartScope) -> HubPresenceSession {
            HubPresenceSession(session: scope.session) { packet, proof in
                let json = try JSONSerialization.jsonObject(with: Data(packet.utf8)) as? [String: String]
                let action = try XCTUnwrap(json?["action"])
                actions.append(action)
                if action == "register" { registrations += 1 }
                let args = ["packet": packet, "proof": proof]
                let answer = try await first.roomWorkerCall(tool, args)
                if action == "beat", loseBeat {
                    lost = args
                    throw URLError(.networkConnectionLost)
                }
                return answer
            }
        }
        @MainActor func settled() async throws {
            let deadline = ContinuousClock().now.advanced(by: .seconds(5))
            while monitor.busy && ContinuousClock().now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(monitor.busy, "presence monitor did not settle")
        }
        let ended = try XCTUnwrap(monitor.prepare(approvedScope))
        monitor.start(ended, current: approvedScope, open: channel)
        let uncertain = try XCTUnwrap(monitor.active)
        try await settled()
        XCTAssertNil(monitor.active)
        XCTAssertEqual(actions, ["register", "beat"])
        XCTAssertEqual(registrations, 1)
        XCTAssertTrue(monitor.note.contains("不会自动重连"))
        XCTAssertTrue(uncertain.devices.isEmpty)
        await reject(first, lost) // The first heartbeat was in fact committed.
        monitor.start(ended, current: approvedScope, open: channel)
        XCTAssertNil(monitor.active)
        XCTAssertEqual(registrations, 1, "lost receipt cannot cause implicit re-enrollment")
        loseBeat = false
        let inspected = try XCTUnwrap(monitor.prepare(approvedScope))
        monitor.start(inspected, current: approvedScope, open: channel)
        let replacement = try XCTUnwrap(monitor.active)
        XCTAssertNotEqual(replacement.id, uncertain.id)
        try await settled()
        XCTAssertEqual(actions, ["register", "beat", "register", "beat"])
        XCTAssertEqual(registrations, 2)
        XCTAssertTrue(replacement.devices.contains { $0.id == replacement.id && $0.recent(elapsed: .zero) })
        XCTAssertTrue(replacement.devices.contains { $0.id == uncertain.id })
        monitor.revoke(uncertain.id, in: replacement)
        try await settled()
        XCTAssertEqual(actions.last, "revoke")
        XCTAssertFalse(replacement.devices.contains { $0.id == uncertain.id })
        XCTAssertTrue(monitor.note.contains("本机 Hub 已回执"))
        XCTAssertTrue(monitor.note.contains("Google 名录未作更改"))
        print("PASS local revocation result: signed receipt excludes target; no Google directory inference")
        monitor.stop()
        XCTAssertNil(monitor.active)
        let exitDeadline = ContinuousClock().now.advanced(by: .seconds(5))
        while !replacement.devices.isEmpty && ContinuousClock().now < exitDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(replacement.devices.isEmpty)
        XCTAssertEqual(actions.last, "disconnect")
        XCTAssertEqual(registrations, 2)
        print("PASS local presence reconnect: packaged Hub, committed heartbeat without ACK, old consent not replayed; explicit fresh identity")
        let marker = work.appendingPathComponent("presence-proof")
        try Data("verified".utf8).write(to: marker)
        print("PASS trial presence: actual packaged Hub; two signing clients; replay, foreign owner/workspace, dispatcher and revoked device denied")
    }
}
