import CryptoKit
import Foundation

public enum AgentExecutionStatus: String, Codable, CaseIterable, Sendable {
    case prepared
    case dispatching
    case outcomeUnknown
    case succeeded
    case failed
    case cancelled
}

public enum AgentExecutionEventKind: String, Codable, Sendable {
    case prepared
    case dispatching
    case outcomeUnknown
    case succeeded
    case failed
    case cancelled
}

public struct AgentExecutionEvent: Codable, Equatable, Sendable {
    public let kind: AgentExecutionEventKind
    public let occurredAt: Date
    public let code: String

    public init(kind: AgentExecutionEventKind, occurredAt: Date = Date(), code: String) {
        self.kind = kind
        self.occurredAt = occurredAt
        self.code = String(code.prefix(64))
    }
}

/// A local-only execution record. Request and response text never enter Hub messages
/// unless a separate owner-reviewed publication action explicitly sends a reply.
public struct AgentExecutionRecord: Codable, Equatable, Identifiable, Sendable {
    public let schemaVersion: Int
    public let id: UUID
    public let profileID: UUID
    public let providerID: String
    public let modelID: String
    public let requestFingerprint: String
    public let request: AgentChatRequest
    public var status: AgentExecutionStatus
    public var response: AgentChatResponse?
    public var failureCode: String?
    public let createdAt: Date
    public var updatedAt: Date
    public var events: [AgentExecutionEvent]
}

public enum AgentExecutionPreparation: Equatable, Sendable {
    case dispatch
    case recovered(AgentChatResponse)
}

public enum AgentExecutionJournalError: Error, Equatable, Sendable {
    case unsafeStorage
    case unsupportedSchema
    case corruptedRecord
    case idempotencyConflict
    case outcomeUncertain(UUID)
    case previouslyFailed(UUID)
    case previouslyCancelled(UUID)
    case missingExecution
    case invalidTransition
    case invalidLimit
}

extension AgentExecutionJournalError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsafeStorage:
            return "本机 Agent 执行记录目录或文件权限不安全，已拒绝读写。"
        case .unsupportedSchema:
            return "本机 Agent 执行记录版本不受支持。"
        case .corruptedRecord:
            return "本机 Agent 执行记录损坏或身份不匹配，已停止调用。"
        case .idempotencyConflict:
            return "同一执行编号对应了不同请求，已阻止重复或串单调用。"
        case .outcomeUncertain(let id):
            return "模型请求结果尚未确认（本机记录 \(id.uuidString.lowercased())）。Pack 未自动重发；请先核对服务商侧会话或账单。"
        case .previouslyFailed(let id):
            return "该执行编号已有明确失败记录（\(id.uuidString.lowercased())）。如需再次调用，请创建新的执行编号。"
        case .previouslyCancelled(let id):
            return "该执行编号已取消（\(id.uuidString.lowercased())）。如需再次调用，请创建新的执行编号。"
        case .missingExecution:
            return "找不到对应的本机执行记录。"
        case .invalidTransition:
            return "本机执行状态已变化，当前操作已停止。"
        case .invalidLimit:
            return "本机执行记录查询数量超出限制。"
        }
    }
}

/// Durable, device-local journal for API and native-account calls. Each execution is an
/// independently atomically-replaced file inside a private directory. The actor
/// serializes state transitions; the dispatching state is persisted before the
/// network request begins. A dispatching record found after restart is converted
/// to outcomeUnknown and is never automatically submitted again.
public actor AgentExecutionJournal {
    private static let schemaVersion = 1
    private static let maximumRecordBytes = 12 * 1024 * 1024
    private let directory: URL

    public init(directory parent: URL) throws {
        guard parent.isFileURL else { throw AgentExecutionJournalError.unsafeStorage }
        let parentValues = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let parentAttributes = try FileManager.default.attributesOfItem(atPath: parent.path)
        guard parentValues.isDirectory == true,
              parentValues.isSymbolicLink != true,
              parentAttributes[.type] as? FileAttributeType == .typeDirectory,
              let parentMode = parentAttributes[.posixPermissions] as? NSNumber,
              parentMode.intValue & 0o077 == 0 else {
            throw AgentExecutionJournalError.unsafeStorage
        }

        let target = parent.appendingPathComponent("Executions", isDirectory: true)
        if let attributes = try Self.attributesIfPresent(target) {
            let values = try target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true,
                  values.isSymbolicLink != true,
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0 else {
                throw AgentExecutionJournalError.unsafeStorage
            }
        } else {
            try FileManager.default.createDirectory(
                at: target,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }

        self.directory = target
        try Self.recoverInterruptedExecutions(in: target)
    }

    private static func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func recordURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".json", isDirectory: false)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static func readRecord(at url: URL, expectedID: UUID) throws -> AgentExecutionRecord {
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true,
              let attributes = try attributesIfPresent(url),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber,
              size.intValue <= maximumRecordBytes,
              let mode = attributes[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0 else {
            throw AgentExecutionJournalError.unsafeStorage
        }
        let record: AgentExecutionRecord
        do {
            record = try JSONDecoder().decode(
                AgentExecutionRecord.self,
                from: Data(contentsOf: url))
        } catch {
            throw AgentExecutionJournalError.corruptedRecord
        }
        guard record.schemaVersion == schemaVersion else {
            throw AgentExecutionJournalError.unsupportedSchema
        }
        guard record.id == expectedID else {
            throw AgentExecutionJournalError.corruptedRecord
        }
        return record
    }

    private static func writeRecord(_ record: AgentExecutionRecord, to url: URL) throws {
        let data = try encoder().encode(record)
        guard data.count <= maximumRecordBytes else {
            throw AgentExecutionJournalError.corruptedRecord
        }
        if let attributes = try attributesIfPresent(url) {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true,
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0 else {
                throw AgentExecutionJournalError.unsafeStorage
            }
        }
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path)
    }

    private static func recoverInterruptedExecutions(in directory: URL) throws {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        for url in urls where url.pathExtension == "json" {
            let name = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: name),
                  id.uuidString.lowercased() == name else {
                throw AgentExecutionJournalError.corruptedRecord
            }
            var record = try readRecord(at: url, expectedID: id)
            guard record.status == .dispatching else { continue }
            record.status = .outcomeUnknown
            record.failureCode = "process_restarted_during_dispatch"
            record.updatedAt = Date()
            record.events.append(AgentExecutionEvent(
                kind: .outcomeUnknown,
                code: "process_restarted_during_dispatch"))
            try writeRecord(record, to: url)
        }
    }

    private func read(_ id: UUID) throws -> AgentExecutionRecord? {
        let url = Self.recordURL(id, in: directory)
        guard try Self.attributesIfPresent(url) != nil else { return nil }
        return try Self.readRecord(at: url, expectedID: id)
    }

    private func persist(_ record: AgentExecutionRecord) throws {
        try Self.writeRecord(record, to: Self.recordURL(record.id, in: directory))
    }

    private static func fingerprint(_ request: AgentChatRequest) throws -> String {
        let data = try encoder().encode(request)
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func append(_ kind: AgentExecutionEventKind,
                        code: String,
                        to record: inout AgentExecutionRecord) {
        switch kind {
        case .prepared: record.status = .prepared
        case .dispatching: record.status = .dispatching
        case .outcomeUnknown: record.status = .outcomeUnknown
        case .succeeded: record.status = .succeeded
        case .failed: record.status = .failed
        case .cancelled: record.status = .cancelled
        }
        record.updatedAt = Date()
        record.events.append(AgentExecutionEvent(kind: kind, code: code))
    }

    public func prepare(operationID: UUID,
                        profileID: UUID,
                        providerID: String,
                        modelID: String,
                        request: AgentChatRequest,
                        allowUncertainRetry: Bool = false) throws -> AgentExecutionPreparation {
        let fingerprint = try Self.fingerprint(request)
        if let existing = try read(operationID) {
            guard existing.profileID == profileID,
                  existing.providerID == providerID,
                  existing.modelID == modelID,
                  existing.requestFingerprint == fingerprint else {
                throw AgentExecutionJournalError.idempotencyConflict
            }
            switch existing.status {
            case .prepared:
                if !allowUncertainRetry,
                   let uncertainID = try firstUncertainExecutionID(
                    profileID: profileID, excluding: operationID) {
                    throw AgentExecutionJournalError.outcomeUncertain(uncertainID)
                }
                return .dispatch
            case .dispatching, .outcomeUnknown:
                // Another in-process caller may still own the active request.
                // Never mutate its state or start a second Provider call.
                throw AgentExecutionJournalError.outcomeUncertain(operationID)
            case .succeeded:
                guard let response = existing.response else {
                    throw AgentExecutionJournalError.corruptedRecord
                }
                return .recovered(response)
            case .failed:
                throw AgentExecutionJournalError.previouslyFailed(operationID)
            case .cancelled:
                throw AgentExecutionJournalError.previouslyCancelled(operationID)
            }
        }

        if !allowUncertainRetry,
           let uncertainID = try firstUncertainExecutionID(profileID: profileID) {
            throw AgentExecutionJournalError.outcomeUncertain(uncertainID)
        }

        let now = Date()
        let record = AgentExecutionRecord(
            schemaVersion: Self.schemaVersion,
            id: operationID,
            profileID: profileID,
            providerID: providerID,
            modelID: modelID,
            requestFingerprint: fingerprint,
            request: request,
            status: .prepared,
            response: nil,
            failureCode: nil,
            createdAt: now,
            updatedAt: now,
            events: [AgentExecutionEvent(kind: .prepared, occurredAt: now, code: "request_saved_locally")])
        try persist(record)
        return .dispatch
    }

    public func markFailedBeforeDispatch(_ operationID: UUID, code: String) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        guard record.status == .prepared else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.failureCode = String(code.prefix(64))
        append(.failed, code: code, to: &record)
        try persist(record)
    }

    public func markCancelledBeforeDispatch(_ operationID: UUID) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        guard record.status == .prepared else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.failureCode = "cancelled_before_dispatch"
        append(.cancelled, code: "cancelled_before_dispatch", to: &record)
        try persist(record)
    }

    public func markDispatching(_ operationID: UUID) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        guard record.status == .prepared else {
            throw AgentExecutionJournalError.invalidTransition
        }
        append(.dispatching, code: "provider_request_about_to_start", to: &record)
        try persist(record)
    }

    /// Used only when cancellation is observed after the dispatch marker but
    /// immediately before transport.send is entered.
    public func markCancelledBeforeTransport(_ operationID: UUID) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        guard record.status == .dispatching else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.failureCode = "cancelled_before_transport"
        append(.cancelled, code: "cancelled_before_transport", to: &record)
        try persist(record)
    }

    public func markSucceeded(_ operationID: UUID, response: AgentChatResponse) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        guard record.status == .dispatching else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.response = response
        record.failureCode = nil
        append(.succeeded, code: "provider_response_saved_locally", to: &record)
        try persist(record)
    }

    public func markFailed(_ operationID: UUID, code: String) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        guard record.status == .dispatching else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.failureCode = String(code.prefix(64))
        append(.failed, code: code, to: &record)
        try persist(record)
    }

    public func markOutcomeUnknown(_ operationID: UUID, code: String) throws {
        guard var record = try read(operationID) else {
            throw AgentExecutionJournalError.missingExecution
        }
        if record.status == .outcomeUnknown { return }
        guard record.status == .dispatching else {
            throw AgentExecutionJournalError.invalidTransition
        }
        record.failureCode = String(code.prefix(64))
        append(.outcomeUnknown, code: code, to: &record)
        try persist(record)
    }

    public func record(_ operationID: UUID) throws -> AgentExecutionRecord? {
        try read(operationID)
    }

    private func firstUncertainExecutionID(profileID: UUID,
                                           excluding excludedID: UUID? = nil) throws -> UUID? {
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        for url in urls where url.pathExtension == "json" {
            let name = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: name),
                  id.uuidString.lowercased() == name else {
                throw AgentExecutionJournalError.corruptedRecord
            }
            if id == excludedID { continue }
            let record = try Self.readRecord(at: url, expectedID: id)
            if record.profileID == profileID &&
                (record.status == .outcomeUnknown || record.status == .dispatching) {
                return id
            }
        }
        return nil
    }

    public func hasUncertainExecution(profileID: UUID) throws -> Bool {
        try firstUncertainExecutionID(profileID: profileID) != nil
    }

    public func list(profileID: UUID? = nil, limit: Int = 50) throws -> [AgentExecutionRecord] {
        guard (1...200).contains(limit) else {
            throw AgentExecutionJournalError.invalidLimit
        }
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        var records: [AgentExecutionRecord] = []
        for url in urls where url.pathExtension == "json" {
            let name = url.deletingPathExtension().lastPathComponent
            guard let id = UUID(uuidString: name),
                  id.uuidString.lowercased() == name else {
                throw AgentExecutionJournalError.corruptedRecord
            }
            let record = try Self.readRecord(at: url, expectedID: id)
            if profileID == nil || record.profileID == profileID {
                records.append(record)
            }
        }
        return records.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit).map { $0 }
    }
}
