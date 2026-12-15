import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

final class WorkspaceStagingReviewTests: XCTestCase {
    private typealias Review = WorkspaceStagingReview
    private typealias Preview = WorkspaceMediaRecoveryPreview
    private typealias Archive = WorkspaceLargeMediaArchive

    private let epoch = UUID()
    private let destination = UUID()

    private func selection(roomOnly: Bool = false) throws -> Preview {
        let archive = UUID()
        let assets = [4, 20].map { length in
            Archive.Asset(id: UUID(), room: roomOnly ? 3 : 0, message: roomOnly ? 8 : 0, kind: .png,
                          length: length, sha256: String(repeating: "a", count: 64),
                          approvedSelection: roomOnly ? nil : archive)
        }
        let item = WorkspaceMediaBackupController.Item(id: "private-file", archive: archive,
                                                       workspace: UUID(), keyID: "private-key")
        return Preview(item: item, revision: String(repeating: "b", count: 64),
                       sessionEpoch: epoch, destinationWorkspace: destination,
                       plan: try Archive.Plan(id: archive, assets: assets))
    }

    func testStagingSummaryRequiresMatchingPrivateRecoveryAndReturnsOnlyCounts() throws {
        let selected = try selection()
        let sample = Review.PendingSample(epoch: epoch, destination: destination, count: 2)
        let summary = Review(epoch: epoch, destination: destination, busy: false, pending: sample,
                             selected: selected, restored: selected, stagedPlan: selected.plan)
        XCTAssertEqual(summary.state, .staged(files: 2, bytes: 24))
        XCTAssertEqual(summary.pendingCount, 2)
        XCTAssertTrue(summary.detail.contains("不是可释放空间"))
        XCTAssertTrue(summary.detail.contains("保存恢复副本"))
        for secret in [selected.item.id, selected.item.keyID, selected.item.archive.uuidString,
                       selected.revision, epoch.uuidString, destination.uuidString] {
            XCTAssertFalse(summary.detail.contains(secret))
        }
        XCTAssertTrue(Review.safety.contains("无法确认"))
        XCTAssertTrue(Review.safety.contains("不移动或删除"))
        print("PASS protected staging review: matching session, trial, catalog and plan; logical counts only")
    }

    func testEmptyRecordOrCloudCatalogDoesNotClaimDiskUsage() throws {
        let empty = Review(epoch: epoch, destination: destination, busy: false, pending: nil,
                           selected: nil, restored: nil, stagedPlan: nil)
        XCTAssertEqual(empty.state, .unknown)
        XCTAssertNil(empty.pendingCount)
        XCTAssertTrue(empty.detail.contains("不代表"))
        let catalog = Review(epoch: epoch, destination: destination, busy: false, pending: nil,
                             selected: try selection(), restored: nil, stagedPlan: nil)
        XCTAssertEqual(catalog.state, .catalogOnly)
        XCTAssertTrue(catalog.detail.contains("不能据此计算"))
    }

    func testSwitchedScopeChangedRevisionForeignPlanAndRoomAssetsHideDetails() throws {
        let selected = try selection()
        let room = try selection(roomOnly: true)
        let other = try selection()
        let altered = Preview(item: selected.item, revision: String(repeating: "c", count: 64),
                              sessionEpoch: epoch, destinationWorkspace: destination, plan: selected.plan)
        let sample = Review.PendingSample(epoch: epoch, destination: destination, count: 2)
        func check(_ current: UUID, _ trial: UUID?, _ active: Preview?, _ previous: Preview?,
                   _ plan: Archive.Plan?, _ pending: Review.PendingSample? = nil) {
            let result = Review(epoch: current, destination: trial, busy: false, pending: pending,
                                selected: active, restored: previous, stagedPlan: plan)
            XCTAssertEqual(result.state, .changed)
            XCTAssertNil(result.pendingCount)
        }
        check(UUID(), destination, selected, selected, selected.plan)
        check(epoch, UUID(), selected, selected, selected.plan)
        check(epoch, nil, selected, selected, selected.plan)
        check(epoch, destination, altered, selected, selected.plan, sample)
        check(epoch, destination, selected, selected, other.plan, sample)
        check(epoch, destination, selected, nil, selected.plan)
        check(epoch, destination, nil, selected, selected.plan)
        check(epoch, destination, room, room, room.plan)
        check(UUID(), destination, nil, nil, nil, sample)
        check(epoch, UUID(), nil, nil, nil, sample)
    }

    func testActiveWorkHidesOldSummaryAndDoesNotAssumeAbandonment() throws {
        let selected = try selection()
        let sample = Review.PendingSample(epoch: epoch, destination: destination, count: 1)
        let busy = Review(epoch: epoch, destination: destination, busy: true, pending: sample,
                          selected: selected, restored: selected, stagedPlan: selected.plan)
        XCTAssertEqual(busy.state, .busy)
        XCTAssertNil(busy.pendingCount)
        XCTAssertFalse(busy.detail.contains("24"))
    }
}
