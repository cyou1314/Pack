import Foundation
import XCTest
@testable import PackCore

final class AgentExtensionDemoPlanTests: XCTestCase {
    private func date(_ string: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: string))
    }

    func testReadBoundaryDoesNotBroadenToAnEntireWorkspaceOrUnknownDocument() throws {
        let chosen = try AgentExtensionDemoPlan.fixtureRead(connector: "Notion", id: "demo-notion-status", fields: ["交付日"])
        XCTAssertEqual(chosen, ["交付日": "12 月 18 日"])
        XCTAssertEqual(try AgentExtensionDemoPlan.fixtureRead(connector: "Google Drive", id: "demo-drive-brief",
                                                             fields: ["负责人"]), ["负责人": "示例制作组"])
        for input in [
            ("Notion", "demo-notion-status", ["进度", "访问令牌"]),
            ("Notion", "demo-notion-status", ["进度", "进度"]),
            ("Notion", "demo-notion-status", [String]()),
            ("Notion", "demo-drive-brief", ["交付日"]),
            ("Google Drive", "*", ["负责人"]),
            ("Google Drive", "https://example.org/real-file", ["负责人"])
        ] {
            XCTAssertThrowsError(try AgentExtensionDemoPlan.fixtureRead(connector: input.0, id: input.1, fields: input.2)) {
                XCTAssertEqual($0 as? AgentExtensionDemoPlan.DemoError, .outsideFixture)
            }
        }
    }

    func testCustomerTemplateDisclosesBothSourcesAndLeavesConflictInDraft() throws {
        let draft = try XCTUnwrap(AgentExtensionAuthoring.localDraft(brief: "客户进度日报"))
        let template = try draft.definition()
        let plan = try AgentExtensionDemoPlan(template: template)
        XCTAssertEqual(plan.sources.map(\.id), ["demo-notion-status", "demo-drive-brief"])
        XCTAssertEqual(plan.sources.map(\.fields), [["进度", "交付日"], ["负责人", "交付日"]])
        XCTAssertTrue(plan.conflictingDates)
        XCTAssertTrue(plan.submissionSample.contains("Notion 摘录（手填）"))
        XCTAssertTrue(plan.submissionSample.contains("Google Drive 摘录（手填）"))
        XCTAssertTrue(plan.submissionSample.contains("12 月 18 日"))
        XCTAssertTrue(plan.submissionSample.contains("12 月 19 日"))
        XCTAssertTrue(plan.deliverySample.contains("交付日期有冲突"))
        XCTAssertTrue(plan.deliverySample.contains("交付日期待确认"))
        XCTAssertTrue(plan.deliverySample.contains("未发送到任何群聊"))
        XCTAssertEqual(plan, try AgentExtensionDemoPlan(template: template))
        let saved = String(decoding: try JSONEncoder().encode(template), as: UTF8.self)
        XCTAssertFalse(saved.contains("demo-notion-status"))
        XCTAssertFalse(saved.contains("demo-drive-brief"))
        XCTAssertFalse(saved.contains("12 月 18 日"))
    }

    func testDemoRejectsOtherTemplatesChangedScopesAndChangedFields() throws {
        XCTAssertThrowsError(try AgentExtensionDemoPlan(template: AgentExtensionDraft.documentReviewExample().definition()))
        var draft = try XCTUnwrap(AgentExtensionAuthoring.localDraft(brief: "客户进度日报"))
        draft.skillNames = ["一个不应加入演练的权限"]
        XCTAssertThrowsError(try AgentExtensionDemoPlan(template: draft.definition()))
        draft.skillNames = []
        draft.inputFields.swapAt(2, 3)
        XCTAssertThrowsError(try AgentExtensionDemoPlan(template: draft.definition()))
    }

    func testPreviewIsStrictlyInFutureAndUsesSelectedLocalWallClock() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let from = try date("2026-12-16T01:15:00Z")
        let times = try AgentExtensionDemoPlan.upcoming(after: from, timeZone: zone, hour: 9, minute: 15)
        let expected = try [17, 18, 19].map { try date("2026-12-\($0)T01:15:00Z") }
        XCTAssertEqual(times, expected)
        XCTAssertThrowsError(try AgentExtensionDemoPlan.upcoming(after: from, timeZone: zone, hour: 24, minute: 0))
        XCTAssertThrowsError(try AgentExtensionDemoPlan.upcoming(after: from, timeZone: zone, hour: 8, minute: 60))
    }

    func testPreviewSkipsMissingSpringTimeAndDoesNotRepeatFallDate() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let spring = try date("2026-03-08T08:00:00Z")
        let march = try AgentExtensionDemoPlan.upcoming(after: spring, timeZone: zone, hour: 2, minute: 30)
        XCTAssertEqual(march.first, try date("2026-03-09T09:30:00Z"))
        let fall = try date("2026-11-01T07:00:00Z")
        let november = try AgentExtensionDemoPlan.upcoming(after: fall, timeZone: zone, hour: 1, minute: 30)
        XCTAssertEqual(november, try [
            date("2026-11-01T08:30:00Z"),
            date("2026-11-02T09:30:00Z"),
            date("2026-11-03T09:30:00Z")
        ])
    }
}
