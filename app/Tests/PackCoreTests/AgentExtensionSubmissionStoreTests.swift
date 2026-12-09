import Foundation
import XCTest
@testable import PackCore

final class AgentExtensionSubmissionStoreTests: XCTestCase {
    @MainActor
    func testPendingSurvivesReopenAndOnlyExactReceiptClearsIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let instance = String(repeating: "a", count: 32)
        let ref = String(repeating: "b", count: 32) + ":1@" + String(repeating: "c", count: 40)
        let scope = AgentExtensionSubmissionScope(instanceID: instance, ownerID: 1, roomID: 10)
        let store = try AgentExtensionSubmissionStore(directory: directory)
        let staged = try store.stage(scope: scope, reference: ref, body: "示例表单")
        let reopened = try AgentExtensionSubmissionStore(directory: directory)
        XCTAssertEqual(try reopened.stage(scope: scope, reference: ref, body: "示例表单"), staged)
        XCTAssertThrowsError(try reopened.stage(scope: scope, reference: ref, body: "another body")) {
            XCTAssertEqual($0 as? AgentExtensionSubmissionStoreError, .unresolvedSubmission)
        }
        for other in [
            AgentExtensionSubmissionScope(instanceID: instance, ownerID: 2, roomID: 10),
            AgentExtensionSubmissionScope(instanceID: instance, ownerID: 1, roomID: 11),
            AgentExtensionSubmissionScope(instanceID: String(repeating: "d", count: 32), ownerID: 1, roomID: 10)
        ] {
            XCTAssertNil(try reopened.intent(scope: other, reference: ref))
            try reopened.complete(scope: other, reference: ref, operationID: staged.operationID)
        }
        let newerRef = String(repeating: "b", count: 32) + ":2@" + String(repeating: "c", count: 40)
        XCTAssertNil(try reopened.intent(scope: scope, reference: newerRef))
        try reopened.complete(scope: scope, reference: ref, operationID: String(repeating: "e", count: 32))
        XCTAssertEqual(try reopened.intent(scope: scope, reference: ref), staged)
        try reopened.complete(scope: scope, reference: ref, operationID: staged.operationID)
        let afterReceipt = try AgentExtensionSubmissionStore(directory: directory)
        XCTAssertNil(try afterReceipt.intent(scope: scope, reference: ref))
        XCTAssertNotEqual(try afterReceipt.stage(scope: scope, reference: ref, body: "示例表单").id, staged.id)
    }

    @MainActor
    func testUnsafePendingStoreFailsClosed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("agent-extension-pending-submissions.json")
        try Data("unexpected".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try AgentExtensionSubmissionStore(directory: directory))
    }
}
