import Foundation
import XCTest
@testable import PackApp

final class TrialTeamAuditTests: XCTestCase {
    typealias Run = TrialTeamAudit

    private func request(_ a: String = "A\nB", _ b: String = "A\nC",
                         _ scenario: Run.Scenario = .normal, budget: Int = 12) -> Run.Request {
        .init(original: a, candidate: b, scenario: scenario, budget: budget)
    }

    private func make(_ input: Run.Request) throws -> Run {
        try Run(trial: "trial-a", room: 7, request: input)
    }

    private func advance(_ run: inout Run) throws {
        while run.canAdvance { try run.apply(.advance) }
    }

    func testHoldsForLocalApprovalOnlyAfterIndependentReviewAndAssembly() throws {
        var run = try make(request())
        XCTAssertFalse(run.canAccept)
        XCTAssertThrowsError(try run.apply(.accept))
        XCTAssertThrowsError(try run.apply(.raiseLimit))
        try run.apply(.advance)
        XCTAssertEqual(run.phase, .review)
        XCTAssertNil(run.report)
        try run.apply(.advance)
        XCTAssertEqual(run.phase, .assemble)
        XCTAssertNil(run.report)
        XCTAssertThrowsError(try run.apply(.accept))
        try advance(&run)
        XCTAssertEqual(run.phase, .held)
        XCTAssertEqual(run.changes, [1])
        XCTAssertEqual(run.spent, 4)
        XCTAssertEqual(run.counts, ["轻量校对": 1, "逐字复核": 1, "交付整理": 1])
        let report = try XCTUnwrap(run.report)
        XCTAssertTrue(report.contains("第 2 行\n原文「B」\n待核「C」"))
        XCTAssertThrowsError(try run.apply(.advance))
        try run.apply(.accept)
        XCTAssertEqual(run.phase, .accepted)
        XCTAssertEqual(run.report, report)
        XCTAssertThrowsError(try run.apply(.accept))
        try run.validate(trial: "trial-a", room: 7)
    }

    func testCoverageAndQuotaSelectionDoNotDropLastPartialGroup() throws {
        let text = (1...19).map { "Row \($0)" }.joined(separator: "\n")
        var run = try make(request(text, text))
        try advance(&run)
        XCTAssertEqual(run.groups.flatMap(\.rows), Array(0..<19))
        XCTAssertEqual(run.groups.compactMap(\.author), ["轻量校对", "轻量校对", "长文校对", "长文校对"])
        XCTAssertNil(run.counts["未知额度"])
        XCTAssertEqual(run.spent, 9)
        XCTAssertEqual(run.phase, .held)
        XCTAssertEqual(run.changes, [])
    }

    func testCapabilityLimitAndExplicitBudgetIncreasePreservePriorWork() throws {
        let text = Array(repeating: String(repeating: "a", count: 480), count: 24).joined(separator: "\n")
        var run = try make(request(text, text, .missed, budget: 6))
        try advance(&run)
        XCTAssertEqual(run.spent, 6)
        XCTAssertEqual(run.counts, ["长文校对": 3])
        XCTAssertTrue(run.needsBudget)
        XCTAssertThrowsError(try run.apply(.advance))
        XCTAssertThrowsError(try run.apply(.accept))
        try run.apply(.raiseLimit)
        XCTAssertEqual(run.spent, 6)
        XCTAssertEqual(run.limit, 20)
        try advance(&run)
        XCTAssertEqual(run.groups.compactMap(\.author), ["补位校对", "长文校对", "长文校对", "长文校对"])
        XCTAssertEqual(run.changes, [])
        XCTAssertEqual(run.spent, 16)
        XCTAssertEqual(run.phase, .held)
        try run.validate(trial: "trial-a", room: 7)
    }

    func testOnlyFailedGroupReplannedAndCheckedAgain() throws {
        var run = try make(request("1\n2\n3\n4\n5\n6\n7", "x\n2\n3\n4\n5\n6\ny", .missed))
        try run.apply(.advance)
        try run.apply(.advance)
        let unaffected = run.groups[1]
        XCTAssertEqual(run.changes, [6])
        try run.apply(.advance)
        XCTAssertNil(run.groups[0].author)
        XCTAssertEqual(run.phase, .work)
        XCTAssertNil(run.report)
        try advance(&run)
        XCTAssertEqual(run.groups[0].author, "长文校对")
        XCTAssertEqual(run.groups[1], unaffected)
        XCTAssertEqual(run.counts["逐字复核"], 2)
        XCTAssertEqual(run.changes, [0, 6])
        XCTAssertEqual(run.spent, 9)
    }

    func testKnownPreflightRefusalVersusUncertainAcknowledgment() throws {
        var rejected = try make(request("one", "two", .depleted))
        try rejected.apply(.advance)
        XCTAssertEqual(rejected.spent, 0)
        XCTAssertNil(rejected.groups[0].author)
        try advance(&rejected)
        XCTAssertEqual(rejected.groups[0].author, "长文校对")
        XCTAssertEqual(rejected.spent, 5)
        XCTAssertEqual(rejected.phase, .held)
        var uncertain = try make(request("one", "two", .unknown))
        try advance(&uncertain)
        XCTAssertEqual(uncertain.spent, 1)
        XCTAssertEqual(uncertain.phase, .uncertain)
        XCTAssertNil(uncertain.report)
        XCTAssertNil(uncertain.next)
        XCTAssertFalse(uncertain.canAdvance)
        XCTAssertThrowsError(try uncertain.apply(.advance))
        XCTAssertThrowsError(try uncertain.apply(.accept))
        XCTAssertThrowsError(try uncertain.apply(.raiseLimit))
        try uncertain.validate(trial: "trial-a", room: 7)
    }

    func testLiteralComparisonKeepsSpacesUnicodeCompositionAndMissingRows() throws {
        var run = try make(request("é\r\nA \r\n\r\nB\r\n", "e\u{301}\nA\n\nB"))
        try advance(&run)
        XCTAssertEqual(run.changes, [0, 1, 4])
        XCTAssertTrue(try XCTUnwrap(run.report).contains("待核（缺行）"))
        XCTAssertThrowsError(try make(request("   \n", "B")))
        XCTAssertThrowsError(try make(request("good", String(repeating: "a\n", count: 24))))
        XCTAssertThrowsError(try make(request(String(repeating: "人", count: 4097), "B")))
        XCTAssertThrowsError(try make(request("A", "B", budget: 7)))
    }

    func testReplayRejectsCorruptOutcomesWrongRoomAndWrongSession() throws {
        var run = try make(request())
        try advance(&run)
        XCTAssertThrowsError(try run.validate(trial: "trial-b", room: 7))
        XCTAssertThrowsError(try run.validate(trial: "trial-a", room: 8))
        let bytes = try JSONEncoder().encode(run)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        object["phase"] = Run.Phase.accepted.rawValue
        let forged = try JSONDecoder().decode(Run.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(try forged.validate(trial: "trial-a", room: 7))
    }

    private func withWorkspace(_ test: (PackTrialLaunch.Session) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        try test(.init(workspace: root, id: "trial-a"))
    }

    func testRestartsNeverResubmitAndStaleWindowsCannotApproveOrErase() throws {
        try withWorkspace { session in
            let first = TrialTeamAuditStore(session: session, room: 7)
            let second = TrialTeamAuditStore(session: session, room: 7)
            XCTAssertNil(try first.load())
            let started = try first.begin(request())
            XCTAssertThrowsError(try second.begin(request()))
            let scan = try first.apply(.advance, to: started)
            XCTAssertThrowsError(try second.apply(.advance, to: started))
            XCTAssertThrowsError(try second.clear(started))
            XCTAssertNil(try TrialTeamAuditStore(session: session, room: 8).load())
            var resumed = try XCTUnwrap(second.load())
            XCTAssertEqual(scan, resumed)
            while resumed.canAdvance { resumed = try second.apply(.advance, to: resumed) }
            XCTAssertEqual(resumed.phase, .held)
            XCTAssertEqual(resumed.spent, 4)
            XCTAssertEqual(try first.load(), resumed)
            let accepted = try first.apply(.accept, to: resumed)
            XCTAssertThrowsError(try second.apply(.accept, to: resumed))
            XCTAssertThrowsError(try second.clear(resumed))
            XCTAssertEqual(try second.load(), accepted)
            try first.clear(accepted)
            XCTAssertNil(try second.load())
            let replacement = try first.begin(request())
            XCTAssertNotEqual(replacement.id, started.id)
            XCTAssertThrowsError(try second.apply(.advance, to: started))
        }
    }

    func testConfirmedReceiptHistoryIsRedactedBoundedAndIdempotent() throws {
        let privateInput = "Private sample line present only in the original"
        let privateCandidate = "Private candidate line not retained in the receipt"
        var first = try make(request(privateInput, privateCandidate))
        try advance(&first)
        var history = TrialTeamAuditHistory(trial: "trial-a", room: 7)
        XCTAssertThrowsError(try history.retain(first))
        try first.apply(.accept)
        try history.retain(first)
        try history.retain(first) // An archive write may complete before the active file changes.
        XCTAssertEqual(history.entries.map(\.id), [first.id])
        XCTAssertEqual(history.entries.first?.changedRows, [1])
        XCTAssertEqual(history.entries.first?.spent, 4)
        let encoded = try JSONEncoder().encode(history)
        let doc = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let rows = try XCTUnwrap(doc["entries"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(rows.first).keys), ["id", "scenario", "rowCount", "changedRows", "spent", "limit"])
        let json = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(json.contains(privateInput))
        XCTAssertFalse(json.contains(privateCandidate))
        var reopened = try JSONDecoder().decode(TrialTeamAuditHistory.self, from: encoded)
        try reopened.validate(trial: "trial-a", room: 7)
        XCTAssertEqual(reopened, history)
        XCTAssertThrowsError(try reopened.validate(trial: "trial-a", room: 8))
        for _ in 1..<TrialTeamAuditHistory.capacity {
            var next = try make(request())
            try advance(&next)
            try next.apply(.accept)
            try reopened.retain(next)
        }
        var extra = try make(request())
        try advance(&extra)
        try extra.apply(.accept)
        let full = reopened
        XCTAssertThrowsError(try reopened.retain(extra)) {
            XCTAssertEqual($0 as? TrialTeamAuditHistory.Issue, .full)
        }
        XCTAssertEqual(reopened, full)
        XCTAssertEqual(reopened.entries.first?.id, first.id)
    }

    func testRetainConfirmedReviewWhileStartingAnotherAndReopen() throws {
        try withWorkspace { session in
            let store = TrialTeamAuditStore(session: session, room: 7)
            let original = request("A full private original line", "A full private candidate line")
            var first = try store.begin(original)
            let secondRequest = request("B original", "B candidate")
            XCTAssertThrowsError(try store.beginAnother(secondRequest, after: first))
            XCTAssertEqual(try store.load(), first)
            XCTAssertEqual(try store.confirmedHistory(), [])
            while first.canAdvance { first = try store.apply(.advance, to: first) }
            first = try store.apply(.accept, to: first)
            let activePath = session.workspace.appendingPathComponent("Agents/team-audit-v1-7.json")
            let originalOnDisk = try Data(contentsOf: activePath)
            let second = try store.beginAnother(secondRequest, after: first)
            let reopened = TrialTeamAuditStore(session: session, room: 7)
            XCTAssertEqual(try reopened.load(), second)
            XCTAssertEqual(second.phase, .work)
            XCTAssertEqual(second.request, secondRequest)
            XCTAssertNotEqual(second.id, first.id)
            let history = try reopened.confirmedHistory()
            XCTAssertEqual(history.map(\.id), [first.id])
            let other = TrialTeamAuditStore(session: session, room: 8)
            XCTAssertEqual(try other.confirmedHistory(), [])

            // Isolated storage fixture for the boundary between two commits:
            // the archive is durable, but the active file still holds A.
            try originalOnDisk.write(to: activePath, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: activePath.path)
            XCTAssertEqual(try reopened.load(), first)
            let retried = try reopened.beginAnother(secondRequest, after: first)
            XCTAssertEqual(try reopened.load(), retried)
            XCTAssertEqual(try reopened.confirmedHistory(), history)
            XCTAssertThrowsError(try reopened.beginAnother(secondRequest, after: first))
            XCTAssertEqual(try reopened.load(), retried)

            try reopened.clearConfirmedHistory(history)
            XCTAssertEqual(try store.confirmedHistory(), [])
            XCTAssertEqual(try store.load(), retried)
        }
    }

    func testCorruptOrLinkedCheckpointIsNotAutomaticallyOverwritten() throws {
        try withWorkspace { session in
            let store = TrialTeamAuditStore(session: session, room: 7)
            let started = try store.begin(request())
            let url = session.workspace.appendingPathComponent("Agents/team-audit-v1-7.json")
            let link = session.workspace.appendingPathComponent("other")
            try FileManager.default.linkItem(at: url, to: link)
            XCTAssertThrowsError(try store.load())
            try FileManager.default.removeItem(at: link)
            try Data("bad".utf8).write(to: url)
            XCTAssertThrowsError(try store.load())
            XCTAssertThrowsError(try store.clear(started))
            XCTAssertThrowsError(try store.begin(request()))
            XCTAssertEqual(try Data(contentsOf: url), Data("bad".utf8))
            try FileManager.default.moveItem(at: url, to: link)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: link)
            XCTAssertThrowsError(try store.begin(request()))
            XCTAssertEqual(try Data(contentsOf: link), Data("bad".utf8))
        }
    }
}
