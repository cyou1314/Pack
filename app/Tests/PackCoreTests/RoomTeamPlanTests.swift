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
}
