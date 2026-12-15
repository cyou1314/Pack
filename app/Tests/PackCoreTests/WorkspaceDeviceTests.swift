import Foundation
import XCTest
import PackCore

final class WorkspaceDeviceTests: XCTestCase {
    private typealias Directory = WorkspaceDeviceDirectory
    private typealias Health = WorkspaceSyncHealth

    private let vault = UUID()
    private func scope() throws -> Directory.Scope {
        try .init(vault: vault, account: "fixture-subject", workspace: "fixture-workspace")
    }

    private func timing(_ requested: Double, _ received: Double, age: Double = 0) -> Directory.Timing {
        let server = Date(timeIntervalSince1970: 1_800_000_000)
        return .init(serverAccepted: server.addingTimeInterval(-age), serverNow: server,
                     requestedAt: requested, receivedAt: received)
    }

    private func row(_ directory: Directory, _ id: UUID, _ time: Double) throws -> Directory.Device {
        try XCTUnwrap(directory.devices(at: time).first { $0.id == id })
    }

    func testIndependentFilesLostAckAndReplayAfterReopen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func open(_ name: String) throws -> Directory {
            let url = root.appendingPathComponent(name)
            let saved: Data?
            if FileManager.default.fileExists(atPath: url.path) { saved = try Data(contentsOf: url) }
            else { saved = nil }
            return try Directory(scope: scope(), checkpoint: saved) { try $0.write(to: url, options: .atomic) }
        }

        let first = try open("A")
        var b = try open("B")
        XCTAssertNil(first.session)
        XCTAssertThrowsError(try first.heartbeat())
        XCTAssertThrowsError(try first.optIn(alias: "unsafe\nalias"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let registration = try first.optIn(alias: "家里")
        let lostSession = try XCTUnwrap(first.session)
        XCTAssertEqual(try row(first, registration.id, 0).membership, .pending)
        XCTAssertThrowsError(try first.heartbeat())

        // Lose the registration acknowledgement; both sides reopen from their
        // own files, never a shared identity or restored automatic consent.
        let peer = try b.optIn(alias: "工作室")
        let oldB = try XCTUnwrap(b.session)
        try b.receive(peer, session: oldB)
        try b.receive(registration, session: oldB)
        XCTAssertNotEqual(peer.id, registration.id)
        XCTAssertNil(try row(b, registration.id, 0).alias)
        try b.rename(registration.id, alias: "一号")
        first.stop()
        let a = try open("A")
        XCTAssertNil(a.session)
        XCTAssertEqual(try a.optIn(alias: "家里"), registration)
        XCTAssertThrowsError(try a.receive(registration, session: lostSession))
        let epoch = try XCTUnwrap(a.session)
        try a.receive(registration, session: epoch)
        XCTAssertEqual(try row(a, registration.id, 0).alias, "家里")
        XCTAssertEqual(try row(a, registration.id, 0).presence, .unknown)
        _ = try a.heartbeat() // dropped
        let pulse = try a.heartbeat()
        XCTAssertEqual(pulse.sequence, 3)
        try b.receive(pulse, session: oldB, timing: timing(1, 2))
        XCTAssertEqual(try row(b, registration.id, 2).presence, .online)
        b = try open("B")
        XCTAssertNil(b.session)
        XCTAssertEqual(try b.optIn(alias: "工作室"), peer)
        let current = try XCTUnwrap(b.session)
        XCTAssertEqual(try row(b, registration.id, 3).alias, "一号")
        XCTAssertThrowsError(try b.receive(pulse, session: oldB, timing: timing(3, 4)))
        try b.receive(pulse, session: current, timing: timing(3, 4))
        XCTAssertEqual(try row(b, registration.id, 4).presence, .unknown)
        try b.receive(a.heartbeat(), session: current, timing: timing(5, 6))
        XCTAssertEqual(try row(b, registration.id, 6).presence, .online)
        print("PASS device-directory: two files; lost registration ACK; dropped beat; replay and stale session held")
    }

    func testRegistrationIsNotLivenessAndStaleSkewedOrMissingClockIsUnknown() throws {
        let a = try Directory(scope: scope()) { _ in }
        let b = try Directory(scope: scope()) { _ in }
        let reg = try a.optIn(alias: "A")
        try a.receive(reg, session: XCTUnwrap(a.session))
        _ = try b.optIn(alias: "B")
        let ticket = try XCTUnwrap(b.session)
        let early = try a.heartbeat()
        XCTAssertThrowsError(try b.receive(early, session: ticket, timing: timing(0, 1)))
        try b.receive(reg, session: ticket, timing: timing(0, 1))
        let registered = try row(b, reg.id, 1)
        XCTAssertEqual(registered.membership, .registered)
        XCTAssertEqual(registered.presence, .unknown)
        let pulse = try a.heartbeat()
        try b.receive(pulse, session: ticket, timing: timing(5, 7, age: 3))
        XCTAssertEqual(try row(b, reg.id, 121).presence, .online)
        XCTAssertEqual(try row(b, reg.id, 122).presence, .unknown)
        try b.receive(early, session: ticket, timing: timing(122, 123))
        XCTAssertEqual(try row(b, reg.id, 123).presence, .unknown)
        XCTAssertEqual(try row(b, reg.id, 8).presence, .unknown) // clock rollback
        let invalid: [(Directory.Timing?, Double)] = [
            (nil, 9), (timing(10, 11, age: -1), 11), (timing(11, 12, age: 120), 12),
            (timing(14, 13), 13), (timing(15, 135), 135), (timing(135, 136, age: 119), 136)
        ]
        for (sample, observedAt) in invalid {
            try b.receive(a.heartbeat(), session: ticket, timing: sample)
            XCTAssertEqual(try row(b, reg.id, observedAt).presence, .unknown)
        }
        try b.receive(a.heartbeat(), session: ticket, timing: timing(136, 137))
        XCTAssertEqual(try row(b, reg.id, 137).presence, .online)
        b.stop()
        XCTAssertEqual(try row(b, reg.id, 138).presence, .unknown)
    }

    func testSingleDeviceTombstoneOutlivesLateHeartbeatsAndReRegistration() throws {
        var disk: Data?
        var a = try Directory(scope: scope()) { disk = $0 }
        let b = try Directory(scope: scope()) { _ in }
        let owner = try a.optIn(alias: "A")
        let peer = try b.optIn(alias: "B")
        let epoch = try XCTUnwrap(a.session)
        let oldPeer = try XCTUnwrap(b.session)
        try a.receive(owner, session: epoch)
        try a.receive(peer, session: epoch)
        try b.receive(peer, session: oldPeer)
        let delayed = try b.heartbeat()
        let removal = try a.remove(peer.id)
        let later = try b.heartbeat() // offline peer has not seen its removal
        a = try Directory(scope: scope(), checkpoint: XCTUnwrap(disk)) { disk = $0 }
        XCTAssertEqual(try a.optIn(alias: "A"), owner)
        let current = try XCTUnwrap(a.session)
        XCTAssertEqual(try a.remove(peer.id), removal)
        for stale in [peer, later, delayed] {
            try a.receive(stale, session: current, timing: timing(0, 1))
        }
        XCTAssertEqual(try row(a, peer.id, 1).membership, .removed)
        XCTAssertEqual(try row(a, peer.id, 1).presence, .unknown)
        XCTAssertEqual(try a.heartbeat().id, owner.id)
        try b.receive(removal, session: oldPeer)
        XCTAssertNil(b.session)
        XCTAssertThrowsError(try b.heartbeat())
        let replacement = try b.optIn(alias: "B")
        XCTAssertNotEqual(peer.id, replacement.id)
        try a.receive(replacement, session: current)
        try a.receive(removal, session: current)
        XCTAssertEqual(try row(a, replacement.id, 2).membership, .registered)
        XCTAssertEqual(try row(a, peer.id, 2).membership, .removed)
    }

    func testScopedWireAndStorageFailureDoesNotIssueEvent() throws {
        var disk: Data?
        var fail = false
        let d = try Directory(scope: scope()) { bytes in
            if fail { throw CocoaError(.fileWriteOutOfSpace) }
            disk = bytes
        }
        let event = try d.optIn(alias: "Local Only")
        let bytes = try JSONEncoder().encode(event)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["partition", "kind", "id", "sequence"])
        XCTAssertEqual(try JSONDecoder().decode(Directory.Event.self, from: bytes), event)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Local Only"))
        let local = try XCTUnwrap(disk)
        for value in ["fixture-subject", "fixture-workspace", vault.uuidString] {
            XCTAssertFalse(String(decoding: local, as: UTF8.self).contains(value))
        }
        XCTAssertThrowsError(try Directory(scope: scope(), checkpoint: Data(local.prefix(6))) { _ in })
        let otherScopes = try [
            Directory.Scope(vault: UUID(), account: "fixture-subject", workspace: "fixture-workspace"),
            Directory.Scope(vault: vault, account: "other", workspace: "fixture-workspace"),
            Directory.Scope(vault: vault, account: "fixture-subject", workspace: "other")
        ]
        for other in otherScopes {
            XCTAssertThrowsError(try Directory(scope: other, checkpoint: local) { _ in })
            let foreign = try Directory(scope: other) { _ in }
            _ = try foreign.optIn(alias: "C")
            XCTAssertThrowsError(try foreign.receive(event, session: XCTUnwrap(foreign.session)))
            XCTAssertEqual(foreign.devices(at: 0).count, 1)
        }
        try d.receive(event, session: XCTUnwrap(d.session))
        let good = disk
        fail = true
        XCTAssertThrowsError(try d.heartbeat()) { XCTAssertEqual($0 as? Directory.Problem, .storage) }
        XCTAssertNil(d.session)
        XCTAssertEqual(disk, good)
        fail = false
        let next = try Directory(scope: scope(), checkpoint: XCTUnwrap(good)) { disk = $0 }
        XCTAssertThrowsError(try next.heartbeat())
        XCTAssertEqual(try next.optIn(alias: "Local Only"), event)
        XCTAssertEqual(try next.heartbeat().sequence, 2)
    }

    func testSyncBackoffIsBoundedAndLateCompletionCannotRestart() throws {
        var h = Health()
        XCTAssertNil(h.begin(at: 0))
        h.start()
        var now: Double = 0
        for (index, delay) in [15.0, 30, 60, 120, 240, 300].enumerated() {
            let ticket = try XCTUnwrap(h.begin(at: now))
            XCTAssertNil(h.begin(at: now))
            h.finish(ticket, failure: .network, at: now)
            now += delay
            h.start()
            h.finish(ticket, at: now)
            XCTAssertEqual(h.phase, .waiting(reason: .network, failures: index + 1, retryAt: now))
            XCTAssertNil(h.begin(at: now - 1))
        }
        let last = try XCTUnwrap(h.begin(at: now))
        h.finish(last, failure: .network, at: now)
        XCTAssertEqual(h.phase, .paused(reason: .network))
        XCTAssertNil(h.begin(at: now + 3600))
        h.start()
        let stale = try XCTUnwrap(h.begin(at: now))
        h.stop()
        h.finish(stale, at: now)
        XCTAssertEqual(h.phase, .disabled)
        h.start()
        let live = try XCTUnwrap(h.begin(at: 0))
        h.finish(stale, failure: .network, at: now)
        XCTAssertEqual(h.phase, .syncing)
        h.finish(live, failure: .rateLimited, at: 1, retryAfter: 90)
        XCTAssertEqual(h.phase, .waiting(reason: .rateLimited, failures: 1, retryAt: 91))
        let retry = try XCTUnwrap(h.begin(at: 91))
        h.finish(retry, at: 92)
        XCTAssertEqual(h.phase, .ready)
        let next = try XCTUnwrap(h.begin(at: 92))
        h.finish(next, failure: .network, at: 93)
        XCTAssertEqual(h.phase, .waiting(reason: .network, failures: 1, retryAt: 108))
        XCTAssertNil(h.begin(at: 90))
        XCTAssertEqual(h.phase, .paused(reason: .clock))
        print("PASS sync-health: six bounded delays; stop and stale completion held; server hint and reset checked")
    }

    func testPermanentFailureAndUserPauseRequireExplicitAction() throws {
        var h = Health()
        let reasons: [Health.Failure] = [.authentication, .permission, .conflict, .invalidData, .localStorage, .rateLimited]
        for reason in reasons {
            h.start()
            let id = try XCTUnwrap(h.begin(at: 0))
            h.finish(id, failure: reason, at: 1, retryAfter: 7200)
            XCTAssertEqual(h.phase, .paused(reason: reason))
            XCTAssertNil(h.begin(at: 7201))
        }
        h.start()
        let ticket = try XCTUnwrap(h.begin(at: 0))
        h.pause()
        h.finish(ticket, at: 30)
        XCTAssertEqual(h.phase, .paused(reason: .user))
    }
}
