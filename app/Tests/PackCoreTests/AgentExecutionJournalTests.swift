import Foundation
import XCTest
@testable import PackCore

final class AgentExecutionJournalTests: XCTestCase {
    private func privateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackExecutionJournal-" + UUID().uuidString,
                                   isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }

    private let fingerprint = String(repeating: "a", count: 64)

    func testAmbiguousPersistenceFailureStopsFurtherAdmissionsUntilReopen() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let id = UUID(), profile = UUID()
        _ = try await journal.prepare(executionID: id, profileID: profile,
            providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint)
        let file = directory.appendingPathComponent("agent-execution-journal.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        do {
            try await journal.markDispatching(id)
            XCTFail("unsafe journal write must fail")
        } catch { XCTAssertEqual(error as? AgentExecutionJournalError, .unsafeStorage) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        do {
            _ = try await journal.prepare(executionID: UUID(), profileID: profile,
                providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint)
            XCTFail("the current journal must remain blocked")
        } catch { XCTAssertEqual(error as? AgentExecutionJournalError, .unsafeStorage) }
        let reopened = try AgentExecutionJournal(directory: directory)
        let record = await reopened.record(id)
        XCTAssertEqual(record?.state, .prepared)
    }

    func testStorageCapBlocksDispatchAndPreservesExistingResults() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let id = UUID()
        let profile = UUID()
        _ = try await journal.prepare(executionID: id, profileID: profile,
            providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint)
        let results = directory.appendingPathComponent("ExecutionResults")
        try FileManager.default.createDirectory(at: results, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let existing = results.appendingPathComponent("existing.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: existing.path, contents: Data(),
            attributes: [.posixPermissions: 0o600]))
        let handle = try FileHandle(forWritingTo: existing)
        // Sparse file: exercise logical-byte limits without allocating 512 MiB.
        try handle.truncate(atOffset: UInt64(AgentExecutionResultStore.maximumTotalBytes))
        try handle.close()
        do {
            try await journal.markDispatching(id)
            XCTFail("capacity must block before dispatch")
        } catch { XCTAssertEqual(error as? AgentExecutionJournalError, .resultStorageFull) }
        let record = await journal.record(id)
        XCTAssertEqual(record?.state, .prepared)
        let status = try await journal.resultStorageStatus()
        XCTAssertEqual(status.bytes, AgentExecutionResultStore.maximumTotalBytes)
        XCTAssertEqual(status.fileCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: existing.path))
    }

    func testCapacityAccountsForConcurrentDispatchReservations() throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AgentExecutionResultStore(directory: directory)
        let inventory = AgentExecutionResultStore.Inventory()
        let slots = Int(AgentExecutionResultStore.maximumTotalBytes / AgentExecutionResultStore.maximumFileBytes)
        XCTAssertNoThrow(try store.checkAdmission(inventory: inventory, dispatching: slots - 1))
        XCTAssertThrowsError(try store.checkAdmission(inventory: inventory, dispatching: slots)) {
            XCTAssertEqual($0 as? AgentExecutionJournalError, .resultStorageFull)
        }
    }

    func testInterruptedResultIsInspectableButNeverReplayable() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), profile = UUID()
        let journal = try AgentExecutionJournal(directory: directory)
        _ = try await journal.prepare(executionID: id, profileID: profile,
            providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint)
        try await journal.markDispatching(id)
        let response = AgentExecutionStoredResponse(providerID: "openai", modelID: "test-model",
            text: "local response", inputTokens: nil, outputTokens: nil, requestID: nil)
        let store = AgentExecutionResultStore(directory: directory)
        // Simulate a crash after writing the object, before its hash is committed.
        _ = try store.write(response, executionID: id)
        let reopened = try AgentExecutionJournal(directory: directory)
        let candidates = try await reopened.uncommittedResultRecords()
        XCTAssertEqual(candidates.map(\.executionID), [id])
        let inspected = try await reopened.inspectUncommittedResult(id)
        XCTAssertEqual(inspected, response)
        let status = try await reopened.resultStorageStatus()
        XCTAssertEqual(status.uncommittedCount, 1)
        let admission = try await reopened.prepare(executionID: id, profileID: profile,
            providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(admission, .blocked(.outcomeUnknown))
        let record = await reopened.record(id)
        XCTAssertEqual(record?.state, .outcomeUnknown)
        XCTAssertNil(record?.response)
    }

    func testJournalFileIsPrivateAndDoesNotPersistPromptText() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let executionID = UUID()
        let prompt = "private prompt that must not be stored in the journal"

        _ = try await journal.prepare(
            executionID: executionID,
            profileID: UUID(),
            providerID: "openai",
            modelID: "test-model",
            requestFingerprint: fingerprint)

        let file = directory.appendingPathComponent("agent-execution-journal.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o077, 0)

        let stored = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(stored.contains(prompt))
        XCTAssertTrue(stored.contains(fingerprint))
        let unresolved = await journal.unresolvedRecords()
        XCTAssertEqual(unresolved.map(\.executionID), [executionID])
    }

    func testPreparedInvocationSurvivesRestartAndCanBeDispatched() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let profileID = UUID()

        let first = try AgentExecutionJournal(directory: directory)
        let admission = try await first.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(admission, .dispatch)

        let reopened = try AgentExecutionJournal(directory: directory)
        let recovered = try await reopened.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(recovered, .dispatch)
    }

    func testDispatchingInvocationBecomesUnknownAfterRestartAndIsNotReplayed() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let profileID = UUID()

        let first = try AgentExecutionJournal(directory: directory)
        _ = try await first.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        try await first.markDispatching(id)

        let reopened = try AgentExecutionJournal(directory: directory)
        let record = await reopened.record(id)
        XCTAssertEqual(record?.state, .outcomeUnknown)
        XCTAssertEqual(record?.failureCode, "process_restarted_after_dispatch")

        let admission = try await reopened.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(admission, .blocked(.outcomeUnknown))
    }

    func testCompletedInvocationReturnsPersistedResponseWithoutDispatch() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let profileID = UUID()
        let response = AgentExecutionStoredResponse(
            providerID: "openai", modelID: "test-model", text: "local answer",
            inputTokens: 12, outputTokens: 8, requestID: "resp_test")

        let first = try AgentExecutionJournal(directory: directory)
        _ = try await first.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        try await first.markDispatching(id)
        try await first.markCompleted(id, response: response)

        let reopened = try AgentExecutionJournal(directory: directory)
        let admission = try await reopened.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(admission, .replay(response))
    }

    func testIndependentResultFilesArePrivateAndOfflineReadable() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), profile = UUID()
        let response = AgentExecutionStoredResponse(providerID: "openai", modelID: "test-model",
            text: "private independent result", inputTokens: 2, outputTokens: 3, requestID: nil)
        let journal = try AgentExecutionJournal(directory: directory)
        _ = try await journal.prepare(executionID: id, profileID: profile, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        try await journal.markDispatching(id)
        try await journal.markCompleted(id, response: response)
        let metadata = try Data(contentsOf: directory.appendingPathComponent("agent-execution-journal.json"))
        XCTAssertFalse(String(decoding: metadata, as: UTF8.self).contains(response.text))
        let file = directory.appendingPathComponent("ExecutionResults").appendingPathComponent(id.uuidString.lowercased() + ".json")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let reopened = try AgentExecutionJournal(directory: directory)
        let history = await reopened.completedRecords()
        XCTAssertEqual(history.map(\.executionID), [id])
        XCTAssertNil(history.first?.response)
        let saved = try await reopened.readCompletedResult(id)
        XCTAssertEqual(saved, response)
        // A second result must reuse the same private directory.
        let other = UUID()
        _ = try await reopened.prepare(executionID: other, profileID: profile, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        try await reopened.markDispatching(other)
        try await reopened.markCompleted(other, response: response)
        let otherSaved = try await reopened.readCompletedResult(other)
        XCTAssertEqual(otherSaved, response)
        let originalSaved = try await reopened.readCompletedResult(id)
        XCTAssertEqual(originalSaved, response)
        // Changing a result is not permission to dispatch the model again.
        try Data("tampered".utf8).write(to: file)
        do {
            _ = try await reopened.prepare(executionID: id, profileID: profile,
                providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint)
            XCTFail("damaged result must not be replayed or dispatched")
        } catch { XCTAssertEqual(error as? AgentExecutionJournalError, .corruptJournal) }
        let record = await reopened.record(id)
        XCTAssertEqual(record?.state, .completed)
        XCTAssertNil(record?.response)
    }

    func testLegacyInlineResultMigrationPreservesExactResponse() async throws {
        struct LegacySnapshot: Codable {
            let schemaVersion: Int
            let records: [AgentExecutionRecord]
        }
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), profile = UUID()
        let response = AgentExecutionStoredResponse(providerID: "openai", modelID: "test-model",
            text: "legacy local answer", inputTokens: 1, outputTokens: 2, requestID: "legacy")
        let record = AgentExecutionRecord(executionID: id, profileID: profile, budgetScopeID: nil,
            providerID: "openai", modelID: "test-model", requestFingerprint: fingerprint,
            createdAt: Date(), updatedAt: Date(), state: .completed, response: response, failureCode: nil)
        let file = directory.appendingPathComponent("agent-execution-journal.json")
        let original = try JSONEncoder().encode(LegacySnapshot(schemaVersion: 1, records: [record]))
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: original,
                                                       attributes: [.posixPermissions: 0o600]))
        let reopened = try AgentExecutionJournal(directory: directory)
        let restored = try await reopened.readCompletedResult(id)
        XCTAssertEqual(restored, response)
        let migrated = try Data(contentsOf: file)
        XCTAssertFalse(String(decoding: migrated, as: UTF8.self).contains(response.text))
        let next = try AgentExecutionJournal(directory: directory)
        let admission = try await next.prepare(executionID: id, profileID: profile, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(admission, .replay(response))
    }

    func testExecutionIDCannotBeReusedForDifferentRequest() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let id = UUID()
        let profileID = UUID()
        _ = try await journal.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint)

        do {
            _ = try await journal.prepare(
                executionID: id, profileID: profileID, providerID: "openai",
                modelID: "test-model", requestFingerprint: String(repeating: "b", count: 64))
            XCTFail("a changed request must not reuse the same execution ID")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .executionConflict)
        }
    }

    func testScopedExecutionCannotReplayIntoAnotherRunAfterRestart() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID(), profileID = UUID(), scopeID = UUID()
        let first = try AgentExecutionJournal(directory: directory)
        _ = try await first.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint,
            budgetScopeID: scopeID)
        try await first.markDispatching(id)
        let response = AgentExecutionStoredResponse(
            providerID: "openai", modelID: "test-model", text: "local answer",
            inputTokens: 2, outputTokens: 3, requestID: nil)
        try await first.markCompleted(id, response: response)
        let reopened = try AgentExecutionJournal(directory: directory)
        do {
            _ = try await reopened.prepare(
                executionID: id, profileID: profileID, providerID: "openai",
                modelID: "test-model", requestFingerprint: fingerprint,
                budgetScopeID: UUID())
            XCTFail("another run must not replay the execution")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .executionConflict)
        }
        let admission = try await reopened.prepare(
            executionID: id, profileID: profileID, providerID: "openai",
            modelID: "test-model", requestFingerprint: fingerprint,
            budgetScopeID: scopeID)
        XCTAssertEqual(admission, .replay(response))
    }

    func testInvocationOwnershipHasSingleWinnerUntilReleased() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let id = UUID()
        try await journal.claimInvocation(id)
        do {
            try await journal.claimInvocation(id)
            XCTFail("a second caller must not acquire the active execution")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .invalidTransition)
        }
        await journal.releaseInvocation(id)
        try await journal.claimInvocation(id)
        await journal.releaseInvocation(id)
    }

    func testCancellationBeforeDispatchIsTerminal() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let id = UUID()
        _ = try await journal.prepare(
            executionID: id, profileID: UUID(), providerID: "gemini-api",
            modelID: "test-model", requestFingerprint: fingerprint)
        try await journal.cancelBeforeDispatch(id)

        let record = await journal.record(id)
        XCTAssertEqual(record?.state, .cancelledBeforeDispatch)
        let admission = try await journal.prepare(
            executionID: id, profileID: record!.profileID, providerID: "gemini-api",
            modelID: "test-model", requestFingerprint: fingerprint)
        XCTAssertEqual(admission, .blocked(.cancelledBeforeDispatch))
    }
}
