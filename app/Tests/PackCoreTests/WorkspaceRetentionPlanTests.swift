import Foundation
import XCTest
@testable import PackApp

final class WorkspaceRetentionPlanTests: XCTestCase {
    private func revision(_ id: String, _ parents: [String] = [], file: String? = nil) -> HistoryVersion {
        let record = PackDrive.File(id: file ?? "file-\(id)", name: id,
                                    appProperties: ["kind": "revision-v2"], createdTime: nil)
        return HistoryVersion(id: id, parents: parents, file: record)
    }

    private func plan(_ graph: HistoryGraph, cursor: HistoryCursor? = nil,
                      review: HistoryReview? = nil, busy: Bool = false) -> WorkspaceRetentionPlan {
        WorkspaceRetentionPlan(graph: graph, cursor: cursor, review: review, busy: busy)
    }

    func testSharedAncestorsAndConflictingTipsStayProtected() throws {
        let graph = try HistoryGraph([revision("left", ["base"]), revision("right", ["base"]),
                                      revision("base", ["old"]), revision("old")])
        let preview = plan(graph, cursor: HistoryCursor(id: "old", baseline: "local"))
        XCTAssertEqual(preview.state, .cached)
        XCTAssertEqual(preview.versions, 4)
        XCTAssertEqual(preview.branches, 2)
        XCTAssertEqual(preview.ancestors, 2)
        XCTAssertTrue(preview.detail.contains("2 个分支都保留"))
        XCTAssertThrowsError(try HistoryGraph([revision("left", ["base"])]))
        XCTAssertThrowsError(try HistoryGraph([revision("a", ["b"]), revision("b", ["a"])]))
    }

    func testResolutionKeepsBothOldBranches() throws {
        let before = [revision("base"), revision("left", ["base"]), revision("right", ["base"])]
        let graph = try HistoryGraph(before + [revision("resolved", ["left", "right"])])
        let preview = plan(graph)
        XCTAssertEqual(preview.branches, 1)
        XCTAssertEqual(preview.ancestors, 3)
        XCTAssertEqual(preview.versions, 4)
        XCTAssertEqual(preview.estimatedSlots, HistoryGraph.writeLimit - 4)
        XCTAssertTrue(graph.includes("left", in: "resolved"))
        XCTAssertTrue(graph.includes("right", in: "resolved"))
    }

    func testDuplicatesConsumePhysicalWriteBudget() throws {
        let count = HistoryGraph.writeLimit + 1
        let entries = (0..<count).map { revision("one", file: "physical-\($0)") }
        let preview = plan(try HistoryGraph(entries))
        XCTAssertEqual(preview.versions, 1)
        XCTAssertEqual(preview.records, count)
        XCTAssertEqual(preview.repeatedRecords, count - 1)
        XCTAssertEqual(preview.estimatedSlots, 0)
        XCTAssertTrue(preview.detail.contains("另建空间"))
        XCTAssertEqual(plan(try HistoryGraph(Array(entries.dropLast()))).estimatedSlots, 0)
        XCTAssertEqual(plan(try HistoryGraph(Array(entries.dropLast(2)))).estimatedSlots, 1)
    }

    func testInFlightAndMissingCursorDoNotOfferCapacity() throws {
        let graph = try HistoryGraph([revision("first")])
        let pending = plan(graph, busy: true)
        XCTAssertEqual(pending.state, .refreshing)
        XCTAssertNil(pending.estimatedSlots)
        XCTAssertTrue(pending.detail.contains("进行中操作"))
        let stale = plan(graph, cursor: HistoryCursor(id: "unlisted", baseline: "private"))
        XCTAssertEqual(stale.state, .stale)
        XCTAssertNil(stale.estimatedSlots)
        XCTAssertTrue(stale.title.contains("刷新"))
        XCTAssertFalse((stale.title + stale.detail).contains("unlisted"))
    }

    func testChangedReviewOrPhysicalRecordWithSameTipsRequiresRefresh() throws {
        let header = WorkspaceHeader(id: String(repeating: "a", count: 32), drafts: ["main": "private"],
                                     seen: [:], room: "main", repository: nil)
        let names = ["rooms", "messages", "tasks", "skills", "collaboration_room_extensions",
                     "member_memory", "attachments"]
        let tables = Dictionary(uniqueKeysWithValues: names.map { ($0, [String]()) })
        let body: [String: Any] = ["schema": 1, "agents": [String: String](), "tables": tables]
        var bytes = try JSONEncoder().encode(header)
        bytes.append(10)
        bytes.append(try JSONSerialization.data(withJSONObject: body))
        let cursor = HistoryCursor(id: "base", baseline: "original")
        let reviewed = revision("base", file: "private-record")
        let review = HistoryReview(version: reviewed, content: try HistoryContent(export: bytes),
                                   local: "original", tips: ["base"], cursor: cursor,
                                   summary: "private-summary", draftOnly: false, safetyVerified: true)
        let first = try HistoryGraph([reviewed])
        let stable = plan(first, cursor: cursor, review: review)
        XCTAssertEqual(stable.state, .cached)
        XCTAssertTrue(stable.detail.contains("正在核对的版本"))
        XCTAssertFalse((stable.title + stable.detail).contains("private"))
        let replaced = try HistoryGraph([revision("base", file: "other-record")])
        let conflict = try HistoryGraph([reviewed, revision("new")])
        let newer = HistoryCursor(id: "base", baseline: "changed")
        for preview in [plan(replaced, cursor: cursor, review: review),
                        plan(conflict, cursor: cursor, review: review),
                        plan(first, cursor: newer, review: review)] {
            XCTAssertEqual(preview.state, .stale)
            XCTAssertNil(preview.estimatedSlots)
        }
    }

    func testUnconfirmedSyncWithholdsEstimateUntilReadOnlyRecheck() throws {
        let base = revision("base", file: "private-original")
        let copy = revision("base", file: "private-duplicate")
        let left = revision("left", ["base"])
        let right = revision("right", ["base"])
        let graph = try HistoryGraph([left, right, base, copy])
        let reordered = try HistoryGraph([right, left, copy, base])
        XCTAssertTrue(reordered.preservesCatalog(graph))
        let substitute = try HistoryGraph([right, left, base, revision("base", file: "replacement")])
        XCTAssertEqual(substitute.tips, graph.tips)
        XCTAssertEqual(substitute.recordCount, graph.recordCount)
        XCTAssertFalse(substitute.preservesCatalog(graph))
        let missing = try HistoryGraph([left, right, base])
        XCTAssertFalse(missing.preservesCatalog(graph))
        XCTAssertThrowsError(try HistoryGraph([base, revision("foreign", file: "private-original")]))

        let held = WorkspaceRetentionPlan(graph: graph, cursor: nil, review: nil, busy: false,
                                         needsCheck: true, possibleUnconfirmedWrites: true)
        XCTAssertEqual(held.state, .needsCheck)
        XCTAssertNil(held.estimatedSlots)
        XCTAssertTrue(held.detail.contains("未确认"))
        XCTAssertTrue(held.detail.contains("本预览不会上传或删除"))
        let confirmedList = WorkspaceRetentionPlan(graph: reordered, cursor: nil, review: nil, busy: false,
                                                  needsCheck: false, possibleUnconfirmedWrites: true)
        XCTAssertEqual(confirmedList.state, .cached)
        XCTAssertEqual(confirmedList.estimatedSlots, HistoryGraph.writeLimit - 4)
        XCTAssertTrue(confirmedList.detail.contains("不能证明未发布分块不存在"))
        XCTAssertFalse((confirmedList.title + confirmedList.detail + held.detail).contains("private-"))
    }

    func testEmptyCatalogAndScopeCopy() throws {
        let empty = plan(try HistoryGraph([]))
        XCTAssertEqual(empty.versions, 0)
        XCTAssertEqual(empty.ancestors, 0)
        XCTAssertEqual(empty.estimatedSlots, HistoryGraph.writeLimit)
        XCTAssertTrue(empty.detail.contains("云端可能已变化"))
        XCTAssertTrue(WorkspaceRetentionPlan.scope.contains("只影响本机本次会话"))
        XCTAssertTrue(WorkspaceRetentionPlan.scope.contains("同一账号的所有设备"))
        XCTAssertTrue(WorkspaceRetentionPlan.scope.contains("不会删除"))
    }
}
