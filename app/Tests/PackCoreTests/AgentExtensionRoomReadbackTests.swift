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

    func testWireReadbackOfRollbackRequiresNestedScopeAndPreservesExactPins() throws {
        let family = stale.familyKey
        let pinA = try XCTUnwrap(stale.activeReference)
        let pinB = family + ":1@" + String(repeating: "e", count: 40)
        let before = AgentRoomExtension(familyKey: family, activeReference: pinB,
                                        previousReference: pinA, releaseRevision: 2)
        var readback = AgentExtensionRoomReadback()
        XCTAssertTrue(readback.acceptMatchedObservation(scope, current: scope, releases: [before]))
        readback.beginWrite()

        let nestedScope: [String: Any] = ["room_id": scope.roomID, "instance_id": scope.instanceID,
                                          "owner_id": scope.ownerID]
        let row: [String: Any] = ["family_id": family, "active_ref": pinA, "previous_ref": pinB,
                                   "release_revision": 3]
        let wire: [String: Any] = [
            "room_id": scope.roomID, "scoped_release_version": 2,
            "submission_scope": nestedScope, "extensions": [row],
        ]
        var wrongRoom = wire
        var otherScope = nestedScope
        otherScope["room_id"] = scope.roomID + 1
        wrongRoom["submission_scope"] = otherScope
        var legacy = wire
        legacy["scoped_release_version"] = 1
        for invalid in [wrongRoom, legacy] {
            XCTAssertThrowsError(try HubClient.decodeScopedRoomExtensions(invalid, roomID: scope.roomID,
                                                                          requireReleaseChecks: true))
            XCTAssertEqual(readback.summary(current: scope, family: family), .awaitingWriteReceipt)
            XCTAssertTrue(readback.records(current: scope).isEmpty)
        }

        let (observed, observedScope) = try HubClient.decodeScopedRoomExtensions(wire, roomID: scope.roomID,
                                                                                 requireReleaseChecks: true)
        XCTAssertTrue(readback.acceptMatchedObservation(observedScope, current: scope, releases: observed))
        let current = try XCTUnwrap(readback.records(current: scope).first)
        XCTAssertEqual(readback.records(current: scope).count, 1)
        XCTAssertEqual(current.activeReference, pinA)
        XCTAssertEqual(current.previousReference, pinB)
        XCTAssertEqual(current.releaseRevision, 3)
        XCTAssertTrue(readback.summary(current: scope, family: family).canManage)
    }
}
