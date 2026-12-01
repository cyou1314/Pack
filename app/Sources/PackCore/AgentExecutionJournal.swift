import Foundation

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

    public init(providerID: String, modelID: String, text: String,
                inputTokens: Int?, outputTokens: Int?, requestID: String?) {
        self.providerID = providerID
        self.modelID = modelID
        self.text = text
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.requestID = requestID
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
}

/// Local-only invocation journal. A record left in dispatching after process
/// restart is conservatively converted to outcomeUnknown, never resent.
public actor AgentExecutionJournal {
    private struct Snapshot: Codable {
        let schemaVersion: Int
        var records: [AgentExecutionRecord]
    }

    private static let maximumJournalBytes = 32 * 1024 * 1024
    private static let maximumResponseBytes = 2 * 1024 * 1024

    private let file: URL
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
        guard snapshot.schemaVersion == 1 else {
            throw AgentExecutionJournalError.unsupportedSchema
        }
        for record in snapshot.records {
            guard records[record.executionID] == nil, Self.valid(record) else {
                throw AgentExecutionJournalError.corruptJournal
            }
            records[record.executionID] = record
        }

        var recovered = false
        for id in Array(records.keys) {
            guard var record = records[id], record.state == .dispatching else { continue }
            record.state = .outcomeUnknown
            record.failureCode = "process_restarted_after_dispatch"
            record.updatedAt = Date()
            records[id] = record
            recovered = true
        }
        if recovered {
            try Self.persist(file: file, records: records)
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
            if existing.state == .completed, let response = existing.response {
                return .replay(response)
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
        record.response = response
        record.failureCode = nil
        record.state = .completed
        record.updatedAt = now
        records[executionID] = record
        do {
            try persist()
        } catch {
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

    public func record(_ executionID: UUID) -> AgentExecutionRecord? {
        records[executionID]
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
        do { try Self.persist(file: file, records: records) }
        catch {
            // Atomic replace or sync may have committed despite the error.
            // Block all further admissions until the workspace is reopened.
            storageFailed = true
            throw error
        }
    }

    private static func persist(file: URL,
                                records: [UUID: AgentExecutionRecord]) throws {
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
            schemaVersion: 1,
            records: records.values.sorted {
                $0.executionID.uuidString < $1.executionID.uuidString
            })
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
        } catch {
            throw AgentExecutionJournalError.unsafeStorage
        }
    }

    private static func valid(_ record: AgentExecutionRecord) -> Bool {
        guard validIdentifier(record.providerID), validIdentifier(record.modelID),
              record.requestFingerprint.count == 64,
              record.requestFingerprint.allSatisfy({ $0.isHexDigit }) else {
            return false
        }
        if record.state == .completed {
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
