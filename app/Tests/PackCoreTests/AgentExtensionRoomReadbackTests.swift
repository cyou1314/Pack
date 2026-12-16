import XCTest
@testable import PackApp
@testable import PackCore

final class AgentExtensionRoomReadbackTests: XCTestCase {
    private let scope = AgentExtensionSubmissionScope(instanceID: String(repeating: "a", count: 32),
                                                      ownerID: 7, roomID: 12)
    private let stale = AgentRoomExtension(familyKey: String(repeating: "c", count: 32),
        activeReference: String(repeating: "c", count: 32) + ":1@" + String(repeating: "d", count: 40),
        previousReference: nil, releaseRevision: 1)

    func testReopenAndDisconnectedScopeNeverUseCachedPinForControls() {
        var readback = AgentExtensionRoomReadback()
        XCTAssertEqual(readback.summary(current: nil, family: stale.familyKey), .unread)
        XCTAssertEqual(readback.summary(current: scope, family: stale.familyKey), .unread)
        XCTAssertFalse(readback.summary(current: scope, family: stale.familyKey).canManage)
        XCTAssertEqual(readback.summary(current: scope).label, "房间状态：未核对")
        XCTAssertTrue(readback.acceptMatchedObservation(scope, current: scope, releases: [stale]))
        XCTAssertTrue(readback.summary(current: scope, family: stale.familyKey).canManage)
        XCTAssertEqual(readback.summary(current: scope, family: stale.familyKey).label, "房间状态：已核对，使用 v1")
        XCTAssertFalse(readback.summary(current: nil, family: stale.familyKey).canManage)
        readback.forgetObservation()  // The connection was interrupted.
        XCTAssertFalse(readback.summary(current: scope, family: stale.familyKey).canManage,
                       "Reconnecting to the same identity is not an extension readback")
        XCTAssertTrue(readback.records(current: scope).isEmpty)
    }

    func testLostReceiptAndFailedRefreshRequireMatchingReadbackBeforeControlsReappear() {
        var readback = AgentExtensionRoomReadback()
        XCTAssertTrue(readback.acceptMatchedObservation(scope, current: scope, releases: [stale]))
        readback.beginWrite()
        XCTAssertEqual(readback.summary(current: scope, family: stale.familyKey), .awaitingWriteReceipt)
        XCTAssertFalse(readback.summary(current: scope, family: stale.familyKey).canManage)

        readback.forgetObservation()  // Readback began, but did not return a valid room.
        XCTAssertFalse(readback.acceptMatchedObservation(scope, current: nil, releases: [stale]))
        XCTAssertEqual(readback.summary(current: scope, family: stale.familyKey).label, "房间状态：变更回执待核对")
        XCTAssertFalse(readback.summary(current: scope, family: stale.familyKey).canManage)

        let updated = AgentRoomExtension(familyKey: stale.familyKey, activeReference: nil,
                                         previousReference: stale.activeReference, releaseRevision: 2)
        XCTAssertTrue(readback.acceptMatchedObservation(scope, current: scope, releases: [updated]))
        XCTAssertEqual(readback.records(current: scope), [updated])
        XCTAssertTrue(readback.summary(current: scope, family: updated.familyKey).canManage)
        XCTAssertEqual(readback.summary(current: scope, family: updated.familyKey).label, "房间状态：已核对，未启用")
    }

    func testSameRoomAndOwnerOnNewHubDoNotInheritOldObservation() {
        let replacement = AgentExtensionSubmissionScope(instanceID: String(repeating: "b", count: 32),
                                                         ownerID: scope.ownerID, roomID: scope.roomID)
        var readback = AgentExtensionRoomReadback()
        XCTAssertTrue(readback.acceptMatchedObservation(scope, current: scope, releases: [stale]))
        XCTAssertEqual(readback.summary(current: replacement, family: stale.familyKey), .unread)
        XCTAssertFalse(readback.acceptMatchedObservation(scope, current: replacement, releases: [stale]))
        XCTAssertFalse(readback.summary(current: replacement, family: stale.familyKey).canManage)
        XCTAssertTrue(readback.acceptMatchedObservation(replacement, current: replacement, releases: []))
        XCTAssertEqual(readback.summary(current: replacement), .verified(nil))
        XCTAssertTrue(readback.records(current: replacement).isEmpty)
        XCTAssertFalse(readback.acceptMatchedObservation(scope, current: replacement, releases: [stale]))
        XCTAssertTrue(readback.records(current: replacement).isEmpty)
        XCTAssertTrue(readback.summary(current: replacement).canManage)
    }
}
