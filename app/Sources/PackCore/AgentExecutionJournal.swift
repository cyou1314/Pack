import Foundation
import CryptoKit

public enum AgentExecutionState: String, Codable, Sendable {
    case prepared
    case dispatching
    case completed
    case rejected
    case outcomeUnknown
    case cancelledBeforeDispatch
}

public struct AgentExecutionStoredResponse: Codable, Equatable, Sendable {
    public let providerID: String
    public let modelID: String
    public let text: String
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let requestID: String?
    /// Historical results without explicit provenance decode as nil.
    public let reportedModelID: String?

    public init(providerID: String, modelID: String, text: String,
                inputTokens: Int?, outputTokens: Int?, requestID: String?,
                reportedModelID: String? = nil) {
        self.providerID = providerID
        self.modelID = modelID
        self.text = text
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.requestID = requestID
        self.reportedModelID = reportedModelID
    }
}

public struct AgentExecutionRecord: Codable, Equatable, Sendable {
    public let executionID: UUID
    public let profileID: UUID
    /// Nil for standalone and legacy invocations. Scoped results cannot be replayed into another run.
    public let budgetScopeID: UUID?
    public let providerID: String
    public let modelID: String
    public let requestFingerprint: String
    public let createdAt: Date
    public var updatedAt: Date
    public var state: AgentExecutionState
    public var response: AgentExecutionStoredResponse?
    public var failureCode: String?
}

public enum AgentExecutionAdmission: Equatable, Sendable {
    case dispatch
    case replay(AgentExecutionStoredResponse)
    case blocked(AgentExecutionState)
}

public enum AgentExecutionJournalError: Error, Equatable, Sendable {
    case unsafeStorage
    case unsupportedSchema
    case corruptJournal
    case invalidRecord
    case executionConflict
    case invalidTransition
    case responseTooLarge
    case recordNotFound
    case resultStorageFull
}

package struct AgentResultStorageStatus: Sendable {
    package let bytes: Int64
    package let byteLimit: Int64
    package let fileCount: Int
    package let fileLimit: Int
    package let uncommittedCount: Int
    package let missingCommittedCount: Int
}

/// Local-only invocation journal. A record left in dispatching after process
/// restart is conservatively converted to outcomeUnknown, never resent.
public actor AgentExecutionJournal {
    private struct Snapshot: Codable {
        let schemaVersion: Int
        var records: [AgentExecutionRecord]
        // Optional to decode the original inline-response schema.
        var resultDigests: [UUID: String]?
    }

    private static let maximumJournalBytes = 32 * 1024 * 1024
    private static let maximumResponseBytes = 2 * 1024 * 1024

    private let file: URL
    private let resultStore: AgentExecutionResultStore
    private var resultDigests: [UUID: String] = [:]
    private var records: [UUID: AgentExecutionRecord] = [:]
    private var activeInvocations: Set<UUID> = []
    private var storageFailed = false

    private static func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    public init(directory: URL) throws {
        guard directory.isFileURL else {
            throw AgentExecutionJournalError.unsafeStorage
        }
        let directoryValues = try directory.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard directoryValues.isDirectory == true,
              directoryValues.isSymbolicLink != true,
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else {
            throw AgentExecutionJournalError.unsafeStorage
        }

        let file = directory.appendingPathComponent("agent-execution-journal.json")
        self.file = file
        self.resultStore = AgentExecutionResultStore(directory: directory)
        guard let fileAttributes = try Self.attributesIfPresent(file) else {
            return
        }
        let fileValues = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard fileValues.isSymbolicLink != true,
              fileAttributes[.type] as? FileAttributeType == .typeRegular,
              let filePermissions = fileAttributes[.posixPermissions] as? NSNumber,
              filePermissions.intValue & 0o077 == 0,
              let size = fileAttributes[.size] as? NSNumber,
              size.intValue <= Self.maximumJournalBytes else {
            throw AgentExecutionJournalError.unsafeStorage
        }

        let snapshot: Snapshot
        do {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        } catch {
            throw AgentExecutionJournalError.corruptJournal
        }
        guard [1, 2].contains(snapshot.schemaVersion) else {
            throw AgentExecutionJournalError.unsupportedSchema
        }
        let legacy = snapshot.schemaVersion == 1
        guard legacy ? (snapshot.resultDigests == nil) : (snapshot.resultDigests != nil) else {
            throw AgentExecutionJournalError.corruptJournal
        }
        resultDigests = snapshot.resultDigests ?? [:]
        var completedIDs = Set<UUID>()
        for record in snapshot.records {
            guard records[record.executionID] == nil,
                  Self.valid(record, inlineResponse: legacy) else {
                throw AgentExecutionJournalError.corruptJournal
            }
            records[record.executionID] = record
            if record.state == .completed { completedIDs.insert(record.executionID) }
        }
        if !legacy {
            guard Set(resultDigests.keys) == completedIDs,
                  resultDigests.values.allSatisfy(AgentExecutionResultStore.validDigest) else {
                throw AgentExecutionJournalError.corruptJournal
            }
        }

        // Migration writes immutable files first. If interrupted, the original
        // v1 journal still contains every result and the next open reuses
        // already verified files; it never reissues a provider request.
        if legacy {
            for id in completedIDs {
                guard var record = records[id], let response = record.response else {
                    throw AgentExecutionJournalError.corruptJournal
                }
                resultDigests[id] = try resultStore.write(response, executionID: id)
                record.response = nil
                records[id] = record
            }
        }
        var recovered = legacy
        for id in Array(records.keys) {
            guard var record = records[id], record.state == .dispatching else { continue }
            record.state = .outcomeUnknown
            record.failureCode = "process_restarted_after_dispatch"
            record.updatedAt = Date()
            records[id] = record
            recovered = true
        }
        if recovered {
            try Self.persist(file: file, records: records, resultDigests: resultDigests)
        }
    }

    /// Single owner across all clients sharing this journal actor. The claim
    /// spans credential lookup, reservation, dispatch and settlement.
    func claimInvocation(_ executionID: UUID) throws {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        guard activeInvocations.insert(executionID).inserted else {
            throw AgentExecutionJournalError.invalidTransition
        }
    }

    func releaseInvocation(_ executionID: UUID) {
        activeInvocations.remove(executionID)
    }

    public func prepare(executionID: UUID, profileID: UUID,
                        providerID: String, modelID: String,
                        requestFingerprint: String,
                        budgetScopeID: UUID? = nil,
                        now: Date = Date()) throws -> AgentExecutionAdmission {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        guard Self.validIdentifier(providerID), Self.validIdentifier(modelID),
              requestFingerprint.count == 64,
              requestFingerprint.allSatisfy({ $0.isHexDigit }) else {
            throw AgentExecutionJournalError.invalidRecord
        }

        if let existing = records[executionID] {
            guard existing.profileID == profileID,
                  existing.budgetScopeID == budgetScopeID,
                  existing.providerID == providerID,
                  existing.modelID == modelID,
                  existing.requestFingerprint.caseInsensitiveCompare(requestFingerprint) == .orderedSame else {
                throw AgentExecutionJournalError.executionConflict
            }
            if existing.state == .completed {
                return .replay(try completedResponse(existing))
            }
            if existing.state == .prepared {
                return .dispatch
            }
            return .blocked(existing.state)
        }

        let record = AgentExecutionRecord(
            executionID: executionID,
            profileID: profileID,
            budgetScopeID: budgetScopeID,
            providerID: providerID,
            modelID: modelID,
            requestFingerprint: requestFingerprint.lowercased(),
            createdAt: now,
            updatedAt: now,
            state: .prepared,
            response: nil,
            failureCode: nil)
        records[executionID] = record
        do {
            try persist()
        } catch {
            records.removeValue(forKey: executionID)
            throw error
        }
        return .dispatch
    }

    public func markDispatching(_ executionID: UUID, now: Date = Date()) throws {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        guard records[executionID]?.state == .prepared else {
            throw AgentExecutionJournalError.invalidTransition
        }
        let inventory = try resultStore.inventory()
        // A prepared ID must not already have an uncommitted result.
        guard !inventory.resultIDs.contains(executionID) else {
            throw AgentExecutionJournalError.invalidTransition
        }
        let dispatching = records.values.filter { $0.state == .dispatching }.count
        try resultStore.checkAdmission(inventory: inventory, dispatching: dispatching)
        try transition(executionID, from: .prepared, to: .dispatching, now: now)
    }

    public func markCompleted(_ executionID: UUID,
                              response: AgentExecutionStoredResponse,
                              now: Date = Date()) throws {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        guard response.text.utf8.count <= Self.maximumResponseBytes else {
            throw AgentExecutionJournalError.responseTooLarge
        }
        guard var record = records[executionID], record.state == .dispatching else {
            throw AgentExecutionJournalError.invalidTransition
        }
        guard response.providerID == record.providerID, !response.modelID.isEmpty else {
            throw AgentExecutionJournalError.invalidRecord
        }
        do {
            let digest = try resultStore.write(response, executionID: executionID)
            resultDigests[executionID] = digest
            record.response = nil
            record.failureCode = nil
            record.state = .completed
            record.updatedAt = now
            records[executionID] = record
            try persist()
        } catch {
            storageFailed = true
            resultDigests.removeValue(forKey: executionID)
            record.response = nil
            record.state = .outcomeUnknown
            record.failureCode = "local_result_persistence_failed"
            record.updatedAt = Date()
            records[executionID] = record
            throw error
        }
    }

    public func markRejected(_ executionID: UUID, code: String,
                             now: Date = Date()) throws {
        try finishWithoutResponse(executionID, state: .rejected, code: code, now: now)
    }

    public func markOutcomeUnknown(_ executionID: UUID, code: String,
                                   now: Date = Date()) throws {
        try finishWithoutResponse(executionID, state: .outcomeUnknown, code: code, now: now)
    }

    public func cancelBeforeDispatch(_ executionID: UUID,
                                     now: Date = Date()) throws {
        try transition(executionID, from: .prepared, to: .cancelledBeforeDispatch, now: now)
    }

    func canReviewExtensionLabExecution(_ id: UUID) -> Bool {
        guard !activeInvocations.contains(id), let record = records[id] else { return false }
        return record.state != .dispatching
    }

    public func record(_ executionID: UUID) -> AgentExecutionRecord? {
        guard var record = records[executionID] else { return nil }
        if record.state == .completed {
            // Retain the terminal state even when a result is unreadable.
            // No caller may interpret a missing response as permission to retry.
            record.response = try? completedResponse(record)
        }
        return record
    }

    /// Read just one job's dispatch evidence in one actor turn. Refreshing a
    /// delivery card must not open dozens of potentially multi-MiB result files.
    func deliveryMetadata(_ ids: [UUID]) -> [UUID: AgentExecutionRecord] {
        var subset: [UUID: AgentExecutionRecord] = [:]
        for id in ids {
            guard var record = records[id] else { continue }
            record.response = nil
            subset[id] = record
        }
        return subset
    }

    /// Local-only, bounded metadata listing. Never loads every result into memory.
    public func completedRecords(limit: Int = 100) -> [AgentExecutionRecord] {
        Array(records.values.filter { $0.state == .completed }.sorted {
            if $0.updatedAt == $1.updatedAt {
                return $0.executionID.uuidString < $1.executionID.uuidString
            }
            return $0.updatedAt > $1.updatedAt
        }.prefix(max(0, min(limit, 200))))
    }

    package func resultStorageStatus() throws -> AgentResultStorageStatus {
        let inventory = try resultStore.inventory()
        let committed = Set(resultDigests.keys)
        return AgentResultStorageStatus(bytes: inventory.bytes,
            byteLimit: AgentExecutionResultStore.maximumTotalBytes,
            fileCount: inventory.fileCount, fileLimit: AgentExecutionResultStore.maximumFiles,
            uncommittedCount: inventory.resultIDs.subtracting(committed).count,
            missingCommittedCount: committed.subtracting(inventory.resultIDs).count)
    }

    /// Only show results associated with a known unknown-outcome invocation.
    /// Files with no known journal record are counted but not trusted.
    package func uncommittedResultRecords(limit: Int = 100) throws -> [AgentExecutionRecord] {
        let inventory = try resultStore.inventory()
        return Array(unresolvedRecords().filter {
            $0.state == .outcomeUnknown && inventory.resultIDs.contains($0.executionID)
                && resultDigests[$0.executionID] == nil
        }.prefix(max(0, min(limit, 200))))
    }

    /// A crash between writing the object and committing its hash may leave
    /// readable bytes. They are explicitly unverified, never a replay source.
    package func inspectUncommittedResult(_ id: UUID) throws -> AgentExecutionStoredResponse {
        guard let record = records[id], record.state == .outcomeUnknown,
              resultDigests[id] == nil else {
            throw AgentExecutionJournalError.recordNotFound
        }
        let response = try resultStore.inspectUncommitted(executionID: id)
        guard response.providerID == record.providerID, !response.modelID.isEmpty,
              response.text.utf8.count <= Self.maximumResponseBytes else {
            throw AgentExecutionJournalError.corruptJournal
        }
        return response
    }

    /// Explicit local read with integrity validation, no provider or Hub access.
    public func readCompletedResult(_ executionID: UUID) throws -> AgentExecutionStoredResponse {
        guard let record = records[executionID], record.state == .completed else {
            throw AgentExecutionJournalError.recordNotFound
        }
        return try completedResponse(record)
    }

    private func completedResponse(_ record: AgentExecutionRecord) throws -> AgentExecutionStoredResponse {
        guard let digest = resultDigests[record.executionID] else {
            throw AgentExecutionJournalError.corruptJournal
        }
        let response = try resultStore.read(executionID: record.executionID, digest: digest)
        guard response.providerID == record.providerID, !response.modelID.isEmpty,
              response.text.utf8.count <= Self.maximumResponseBytes else {
            throw AgentExecutionJournalError.corruptJournal
        }
        return response
    }

    /// Metadata-only view for local recovery UI. Prompt and response content
    /// are deliberately not exposed through this listing.
    public func unresolvedRecords() -> [AgentExecutionRecord] {
        records.values.filter {
            $0.state == .prepared ||
            $0.state == .dispatching ||
            $0.state == .outcomeUnknown
        }.sorted {
            if $0.updatedAt == $1.updatedAt {
                return $0.executionID.uuidString < $1.executionID.uuidString
            }
            return $0.updatedAt > $1.updatedAt
        }
    }

    private func finishWithoutResponse(_ executionID: UUID,
                                       state: AgentExecutionState,
                                       code: String, now: Date) throws {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        guard Self.validIdentifier(code),
              var record = records[executionID],
              record.state == .dispatching else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.state = state
        record.failureCode = String(code.prefix(96))
        record.updatedAt = now
        records[executionID] = record
        try persist()
    }

    private func transition(_ executionID: UUID,
                            from expected: AgentExecutionState,
                            to next: AgentExecutionState,
                            now: Date) throws {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        guard var record = records[executionID], record.state == expected else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.state = next
        record.updatedAt = now
        records[executionID] = record
        try persist()
    }

    private func persist() throws {
        guard !storageFailed else { throw AgentExecutionJournalError.unsafeStorage }
        do { try Self.persist(file: file, records: records, resultDigests: resultDigests) }
        catch {
            // Atomic replace or sync may have committed despite the error.
            // Block all further admissions until the workspace is reopened.
            storageFailed = true
            throw error
        }
    }

    private static func persist(file: URL,
                                records: [UUID: AgentExecutionRecord],
                                resultDigests: [UUID: String]) throws {
        if let attributes = try attributesIfPresent(file) {
            let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true,
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let permissions = attributes[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o077 == 0 else {
                throw AgentExecutionJournalError.unsafeStorage
            }
        }
        let snapshot = Snapshot(
            schemaVersion: 2,
            records: records.values.sorted {
                $0.executionID.uuidString < $1.executionID.uuidString
            },
            resultDigests: resultDigests)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        guard data.count <= maximumJournalBytes else {
            throw AgentExecutionJournalError.responseTooLarge
        }
        do {
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            try handle.synchronize()
            try handle.close()
            try AgentExecutionResultStore.syncDirectory(file.deletingLastPathComponent())
        } catch {
            throw AgentExecutionJournalError.unsafeStorage
        }
    }

    /// Decode a portable trial snapshot without opening the live registry or contacting a provider.
    package static func validateWorkspace(_ files: [String: String]) throws {
        var jobIDs = Set<UUID>()
        var steps = Set<UUID>()
        var results = [UUID: Data]()
        var journal: Snapshot?
        for (name, value) in files {
            guard let bytes = Data(base64Encoded: value) else { throw AgentExecutionJournalError.corruptJournal }
            switch name {
            case "agent-registry.json":
                _ = try AgentRegistry.decode(bytes)
            case "agent-execution-journal.json":
                guard bytes.count <= maximumJournalBytes else { throw AgentExecutionJournalError.corruptJournal }
                journal = try JSONDecoder().decode(Snapshot.self, from: bytes)
            case "agent-cost-ledger.json":
                struct Ledger: Decodable { let schemaVersion: Int; let reservations: [AgentCostReservation] }
                let ledger = try JSONDecoder().decode(Ledger.self, from: bytes)
                guard ledger.schemaVersion == 1, Set(ledger.reservations.map(\.executionID)).count == ledger.reservations.count,
                      ledger.reservations.allSatisfy({ $0.reservedMicrosUSD > 0 &&
                          ($0.actualMicrosUSD ?? 0) >= 0 && ($0.scopeLimitMicrosUSD ?? 1) > 0 &&
                          ($0.state == .settled) == ($0.actualMicrosUSD != nil) }) else {
                    throw AgentCostLedgerError.corruptLedger
                }
            default:
                let parts = name.components(separatedBy: "/")
                guard parts.count == 2, let id = UUID(uuidString: String(parts[1].dropLast(5))),
                      parts[1] == id.uuidString.lowercased() + ".json" else { throw AgentExecutionJournalError.unsafeStorage }
                if parts[0] == "LongTasks" {
                    let job = try JSONDecoder().decode(AgentLongTaskJob.self, from: bytes)
                    guard job.id == id, jobIDs.insert(id).inserted, jobIDs.count <= 64,
                          bytes.count <= 4 * 1024 * 1024, job.state != .queued, try job.isValid(),
                          job.steps.allSatisfy({ steps.insert($0.id).inserted }) else { throw AgentLongTaskError.storage }
                } else {
                    guard parts[0] == "ExecutionResults", bytes.count <= AgentExecutionResultStore.maximumFileBytes,
                          results.count < AgentExecutionResultStore.maximumFiles else { throw AgentExecutionJournalError.unsafeStorage }
                    results[id] = bytes
                }
            }
        }
        guard let journal else { return }
        let inline = journal.schemaVersion == 1
        guard [1, 2].contains(journal.schemaVersion), inline == (journal.resultDigests == nil),
              Set(journal.records.map(\.executionID)).count == journal.records.count else {
            throw AgentExecutionJournalError.corruptJournal
        }
        var verified = 0
        for record in journal.records {
            guard valid(record, inlineResponse: inline) else { throw AgentExecutionJournalError.invalidRecord }
            if !inline && record.state == .completed {
                guard let digest = journal.resultDigests?[record.executionID], let bytes = results[record.executionID],
                      SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest,
                      try JSONDecoder().decode(AgentExecutionStoredResponse.self, from: bytes).providerID == record.providerID
                else { throw AgentExecutionJournalError.corruptJournal }
                verified += 1
            }
        }
        guard verified == (journal.resultDigests?.count ?? 0) else { throw AgentExecutionJournalError.corruptJournal }
    }

    private static func valid(_ record: AgentExecutionRecord, inlineResponse: Bool) -> Bool {
        guard validIdentifier(record.providerID), validIdentifier(record.modelID),
              record.requestFingerprint.count == 64,
              record.requestFingerprint.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        if record.state == .completed && inlineResponse {
            guard let response = record.response,
                  response.text.utf8.count <= maximumResponseBytes,
                  response.providerID == record.providerID,
                  !response.modelID.isEmpty else { return false }
        } else if record.response != nil {
            return false
        }
        return true
    }

    private static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128
            && value.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
    }
}
