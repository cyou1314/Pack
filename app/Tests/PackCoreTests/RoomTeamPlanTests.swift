import Foundation
import XCTest
import PackCore
@testable import PackApp

final class RoomTeamPlanTests: XCTestCase {
    private func member(_ id: Int, _ name: String, api: Bool = false, readonly: Bool = false,
                        external: Bool = false) -> PackRoomTeam.Member {
        .init(id: id, name: name, displayName: nil, provider: "fixture",
              kind: external ? "external" : "internal", accessMode: readonly ? "readonly" : "queue",
              localAPI: api)
    }

    private func status(_ name: String, _ used: Double? = 30, idle: Bool = true,
                        heartbeat: Double? = 990, updated: Double? = 950,
                        reset: Double? = 1500, provider: String? = "fixture") -> RoomTeamPlan.Status {
        .init(name: name, provider: provider, idle: idle, heartbeat: heartbeat,
              used: used, updated: updated, reset: reset)
    }

    func testComplementaryTasksFitRosterAndKeepOneIndependentReviewerSlot() throws {
        let goal = "逐字检查西语台词和镜头连续性"
        XCTAssertNil(RoomTeamPlan(goal: goal, memberCount: 1))
        XCTAssertNil(RoomTeamPlan(goal: " \n ", memberCount: 4))
        XCTAssertNotNil(RoomTeamPlan(goal: String(repeating: "字", count: 2000), memberCount: 4))
        XCTAssertNil(RoomTeamPlan(goal: String(repeating: "字", count: 2001), memberCount: 4))
        XCTAssertNil(RoomTeamPlan(goal: "a\0b", memberCount: 4))
        for n in 2...12 {
            let plan = try XCTUnwrap(RoomTeamPlan(goal: goal, memberCount: n))
            XCTAssertEqual(plan.goal, goal)
            XCTAssertEqual(plan.tasks.count, min(3, n - 1))
            XCTAssertTrue(plan.tasks.allSatisfy { $0.contains("不执行外部操作") && $0.count < 3000 })
            let all = plan.tasks.joined()
            for term in ["台词差异", "衔接", "画幅"] {
                XCTAssertEqual(all.components(separatedBy: term).count, 2)
            }
            let lanes = plan.tasks.map { PackRoomWorkItem(work: $0) }
            XCTAssertTrue(lanes.allSatisfy { $0.member.isEmpty && $0.backups.isEmpty })
            XCTAssertFalse(plan.reviewChosen(brief: goal, lanes: lanes, reviewer: "review"))
        }
    }

    func testEngineeringAndGenericGoalsProduceDifferentReviewableDrafts() throws {
        let engineering = try XCTUnwrap(RoomTeamPlan(goal: "修复 Swift 编译问题", memberCount: 4))
        let generic = try XCTUnwrap(RoomTeamPlan(goal: "准备项目周报", memberCount: 4))
        XCTAssertNotEqual(engineering.tasks, generic.tasks)
        XCTAssertTrue(engineering.tasks.joined().contains("回滚步骤"))
        XCTAssertTrue(generic.tasks.joined().contains("成果草案"))
    }

    func testNoSelfReviewOrStandbyReviewOrSilentGoalChanges() throws {
        let goal = "café"
        let plan = try XCTUnwrap(RoomTeamPlan(goal: goal, memberCount: 2))
        let lane = PackRoomWorkItem(member: "author", work: plan.tasks[0], backups: ["backup"])
        XCTAssertFalse(plan.reviewChosen(brief: goal, lanes: [lane], reviewer: ""))
        XCTAssertFalse(plan.reviewChosen(brief: goal, lanes: [lane], reviewer: "author"))
        XCTAssertFalse(plan.reviewChosen(brief: goal, lanes: [lane], reviewer: "backup"))
        XCTAssertFalse(plan.reviewChosen(brief: "cafe\u{301}", lanes: [lane], reviewer: "review"))
        XCTAssertTrue(plan.reviewChosen(brief: goal, lanes: [lane], reviewer: "review"))
    }

    func testConfiguredPriceExampleUsesCheckedArithmetic() throws {
        func price(_ rate: Int64) throws -> AgentModelPricing {
            try AgentModelPricing(providerID: "demo", modelID: "offline",
                inputMicrosUSDPerMillionTokens: rate, outputMicrosUSDPerMillionTokens: 2_000_000,
                pricingVersion: "test", effectiveFrom: "2026-01-01", sourceURL: "https://example.invalid/rates")
        }
        XCTAssertEqual(RoomTeamPlan.samplePrice(try price(1_000_000)), 3_000)
        XCTAssertNil(RoomTeamPlan.samplePrice(try price(.max)))
    }

    func testOnlyKnownIdleFreshQueueMembersAreSuggestedAndSorted() {
        let roster = [member(1, "B"), member(2, "C"), member(3, "A"), member(4, "paid", api: true),
                      member(5, "guest", external: true), member(6, "viewer", readonly: true),
                      member(7, "busy"), member(8, "owner")]
        let statuses = [status("C", 8), status("A", 20), status("B", 20),
                        status("paid", 0), status("guest", 0), status("viewer", 0),
                        status("busy", 1, idle: false), status("owner", 2), status("outside", 0)]
        let picks = RoomTeamPlan.suggest(roster: roster, statuses: statuses, now: 1000)
        XCTAssertEqual(picks.map(\.name), ["C", "A", "B"])
        XCTAssertEqual(picks.map(\.used), [8, 20, 20])
    }

    func testSkipStaleAmbiguousExhaustedAndMalformedTelemetry() {
        let a = member(1, "a")
        let rows = [status("a", nil), status("a", .nan), status("a", .infinity),
                    status("a", -1), status("a", 95), status("a", 100),
                    status("a", heartbeat: 954), status("a", heartbeat: 1001),
                    status("a", updated: 759), status("a", updated: nil), status("a", updated: 1001),
                    status("a", reset: 1000), status("a", reset: .infinity), status("a", provider: "other")]
        for row in rows {
            XCTAssertTrue(RoomTeamPlan.suggest(roster: [a], statuses: [row], now: 1000).isEmpty)
        }
        let valid = status("a")
        XCTAssertTrue(RoomTeamPlan.suggest(roster: [a], statuses: [valid, valid], now: 1000).isEmpty)
        XCTAssertTrue(RoomTeamPlan.suggest(roster: [a, member(1, "other")], statuses: [valid], now: 1000).isEmpty)
        XCTAssertTrue(RoomTeamPlan.suggest(roster: [a, member(2, "a")], statuses: [valid], now: 1000).isEmpty)
    }

    func testAdviceUsesOriginalRankingAndKeepsReasonsSeparateFromApiPrices() throws {
        let unconfigured = PackRoomTeam.Member(id: 7, name: "unconfigured", displayName: nil,
            provider: nil, kind: "internal", accessMode: "queue", localAPI: false)
        let roster = [member(1, "first"), member(2, "second"), member(3, "stale"), member(4, "unknown"),
                      member(5, "readonly", readonly: true), member(6, "api", api: true), unconfigured]
        let reports = [
            status("first", 20, heartbeat: 988, updated: 910),
            status("second", 45),
            status("stale", 2, updated: 759),
            status("unknown", nil),
            status("readonly", 0),
            status("api", 0)
        ]
        let advice = RoomTeamPlan.queueAdvice(roster: roster, statuses: reports, now: 1000)
        XCTAssertEqual(advice.suggestions.map(\.name), ["first", "second"])
        XCTAssertEqual(advice.suggestions.map(\.used), [20, 45])
        XCTAssertEqual(advice.suggestions, RoomTeamPlan.suggest(roster: roster, statuses: reports, now: 1000))
        let rows = Dictionary(uniqueKeysWithValues: advice.evidence.map { ($0.name, $0) })
        let first = try XCTUnwrap(rows["first"])
        XCTAssertEqual(first.heartbeat, 988)
        XCTAssertEqual(first.quotaUpdated, 910)
        XCTAssertNil(first.exclusion)
        XCTAssertEqual(rows["stale"]?.quotaUpdated, 759)
        XCTAssertEqual(rows["stale"]?.exclusion, .quotaStale)
        XCTAssertEqual(rows["unknown"]?.exclusion, .quotaUnknown)
        XCTAssertNil(rows["unknown"]?.used)
        XCTAssertEqual(rows["readonly"]?.exclusion, .readOnly)
        XCTAssertNil(rows["readonly"]?.quotaUpdated, "Do not use an ineligible identity's observation as advice")
        XCTAssertEqual(rows["unconfigured"]?.exclusion, .providerMissing)
        XCTAssertNil(rows["api"], "Never rank or describe official API prices as queue quota evidence")
    }

    func testQueueAdviceExplainsUnknownTimeWithoutInventingAnUpdate() throws {
        let roster = [member(1, "case")]
        let rows: [(RoomTeamPlan.Status, RoomTeamPlan.QueueExclusion, Double?)] = [
            (status("case", heartbeat: 954), .heartbeatStale, 950),
            (status("case", updated: nil), .quotaTimeUnknown, nil),
            (status("case", updated: 1_001), .quotaTimeUnknown, nil),
            (status("case", 95), .quotaAtThreshold, 950),
            (status("case", reset: 1_000), .quotaReset, 950),
            (status("case", idle: false), .unavailable, 950),
            (status("case", provider: "other"), .observationConflicts, nil)
        ]
        for (status, reason, updated) in rows {
            let advice = RoomTeamPlan.queueAdvice(roster: roster, statuses: [status], now: 1000)
            let evidence = try XCTUnwrap(advice.evidence.first)
            XCTAssertEqual(evidence.exclusion, reason)
            XCTAssertEqual(evidence.quotaUpdated, updated)
            XCTAssertTrue(advice.suggestions.isEmpty)
        }
    }

    func testEightLineScriptFixtureKeepsRecommendationSeparateFromReview() throws {
        let goal = "逐字核对这 8 行西语台词，保留原语言、顺序和标点，再安排独立复核。"
        let plan = try XCTUnwrap(RoomTeamPlan(goal: goal, memberCount: 4))
        XCTAssertEqual(plan.tasks.count, 3)
        let drafts = plan.tasks.map { PackRoomWorkItem(work: $0) }
        XCTAssertTrue(drafts.allSatisfy { $0.member.isEmpty && $0.backups.isEmpty })
        XCTAssertFalse(plan.reviewChosen(brief: goal, lanes: drafts, reviewer: "fixture-checker"))
        let original = """
        No me mientas.
        ¿Dónde está Mateo?
        Lo vi salir.
        La puerta sigue cerrada.
        No le digas nada.
        Tengo la llave.
        Vuelve antes del amanecer.
        Aquí estoy.
        """
        let candidate = original.replacingOccurrences(of: "No me mientas.", with: "No me mientas")
            .replacingOccurrences(of: "Aquí estoy.", with: "Estoy aquí.")
        var audit = try TrialTeamAudit(trial: "eight-lines-fixture", room: 1,
            request: .init(original: original, candidate: candidate, scenario: .missed, budget: 12))
        XCTAssertEqual(audit.groups.map(\.rows.count), [6, 2])
        while audit.canAdvance { try audit.apply(.advance) }
        XCTAssertEqual(audit.changes, [0, 7])
        XCTAssertEqual(audit.phase, .held)
        let report = try XCTUnwrap(audit.report)
        XCTAssertTrue(report.contains("第 1 行"))
        XCTAssertTrue(report.contains("第 8 行"))
        XCTAssertTrue(audit.history.contains { $0.contains("仅改派第 1 组") })
    }

}
