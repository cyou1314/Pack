import Foundation
import XCTest
@testable import PackCore

final class AgentExecutionRequestStoreTests: XCTestCase {
    private func privateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackExecutionRequests-" + UUID().uuidString,
                                   isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }

    func testPreparedRequestIsPrivateAndCanBeExplicitlyRehydrated() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentExecutionRequestStore(directory: directory)
        let request = AgentChatRequest(messages: [
            AgentChatMessage(role: .system, text: "local-only system text"),
            AgentChatMessage(role: .user, text: "local-only prompt")
        ], maxOutputTokens: 128)
        let executionID = UUID()
        let profileID = UUID()
        let providerID = "openai"
        let modelID = "test-model"
        let fingerprint = try AgentProviderClient.requestFingerprint(
            request, providerID: providerID, modelID: modelID)

        try store.save(request, executionID: executionID, profileID: profileID,
                       providerID: providerID, modelID: modelID,
                       fingerprint: fingerprint)
        XCTAssertEqual(try store.read(executionID: executionID, profileID: profileID), request)

        let payloadFile = directory.appendingPathComponent("ExecutionRequests", isDirectory: true)
            .appendingPathComponent(executionID.uuidString.lowercased() + ".json")
        let attributes = try FileManager.default.attributesOfItem(atPath: payloadFile.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let localPayload = String(decoding: try Data(contentsOf: payloadFile), as: UTF8.self)
        XCTAssertTrue(localPayload.contains("local-only prompt"))
        XCTAssertFalse(localPayload.contains("fixture-provider-api-key"))

        let journal = try AgentExecutionJournal(directory: directory)
        _ = try await journal.prepare(executionID: executionID, profileID: profileID,
            providerID: providerID, modelID: modelID, requestFingerprint: fingerprint)
        let journalData = try Data(contentsOf: directory.appendingPathComponent("agent-execution-journal.json"))
        let journalText = String(decoding: journalData, as: UTF8.self)
        XCTAssertFalse(journalText.contains("local-only prompt"))
        XCTAssertFalse(journalText.contains("local-only system text"))

        try store.retainOnly([executionID])
        XCTAssertNotNil(try store.read(executionID: executionID, profileID: profileID))
        try store.retainOnly([])
        XCTAssertNil(try store.read(executionID: executionID, profileID: profileID))
    }

    func testRecoveryRemovesInterruptedPrivateRequestTemporaryFile() throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentExecutionRequestStore(directory: directory)
        let requestDirectory = directory.appendingPathComponent("ExecutionRequests", isDirectory: true)
        let temporary = requestDirectory.appendingPathComponent(
            ".request-\(UUID().uuidString).tmp")
        try Data("synthetic local-only prompt".utf8).write(to: temporary)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: temporary.path)

        try store.retainOnly([])
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
    }
}
