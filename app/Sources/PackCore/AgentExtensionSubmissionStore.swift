import Foundation

package struct AgentExtensionSubmissionScope: Codable, Hashable, Sendable {
    package let instanceID: String
    package let ownerID: Int
    package let roomID: Int

    package init(instanceID: String, ownerID: Int, roomID: Int) {
        self.instanceID = instanceID
        self.ownerID = ownerID
        self.roomID = roomID
    }

    package var isValid: Bool {
        instanceID.utf8.count == 32
            && instanceID.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            && ownerID > 0 && roomID > 0
    }
}

package struct AgentExtensionSubmissionIntent: Codable, Equatable, Sendable {
    package let id: UUID
    package let body: String

    package var operationID: String {
        id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

package enum AgentExtensionSubmissionStoreError: Error, Equatable {
    case invalidSubmission
    case unresolvedSubmission
    case unsafeStorage
}

/// The caller must hold the existing single-writer AgentWorkspaceLease.
/// Only explicitly confirmed but unacknowledged payloads are kept, in the
/// private Agent directory, never in a GitHub template or application log.
@MainActor
package final class AgentExtensionSubmissionStore {
    private struct Entry: Codable {
        let scope: AgentExtensionSubmissionScope
        let reference: String
        let intent: AgentExtensionSubmissionIntent
    }

    private struct Snapshot: Codable {
        let version: Int
        let pending: [Entry]
    }

    private let file: URL
    private var pending: [Entry]
    private var storageFailed = false
    private static let maximumEntries = 128
    private static let maximumFileBytes = 4 * 1024 * 1024

    package init(directory: URL) throws {
        guard directory.isFileURL,
              try Self.isPrivate(directory, expected: .typeDirectory, maximumSize: nil) else {
            throw AgentExtensionSubmissionStoreError.unsafeStorage
        }
        let path = directory.appendingPathComponent("agent-extension-pending-submissions.json")
        file = path
        if try Self.isPrivate(path, expected: .typeRegular, maximumSize: Self.maximumFileBytes) {
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: path))
            guard snapshot.version == 1 else { throw AgentExtensionSubmissionStoreError.unsafeStorage }
            try Self.validate(snapshot.pending)
            pending = snapshot.pending
        } else {
            pending = []
        }
    }

    package func intent(scope: AgentExtensionSubmissionScope, reference: String) throws -> AgentExtensionSubmissionIntent? {
        guard !storageFailed else { throw AgentExtensionSubmissionStoreError.unsafeStorage }
        guard scope.isValid, Self.valid(reference: reference) else {
            throw AgentExtensionSubmissionStoreError.invalidSubmission
        }
        return pending.first { $0.scope == scope && $0.reference == reference }?.intent
    }

    package struct Pending: Identifiable, Equatable {
        package let reference: String
        package let intent: AgentExtensionSubmissionIntent
        package var id: UUID { intent.id }
    }

    package func intents(scope: AgentExtensionSubmissionScope) throws -> [Pending] {
        guard !storageFailed else { throw AgentExtensionSubmissionStoreError.unsafeStorage }
        guard scope.isValid else { throw AgentExtensionSubmissionStoreError.invalidSubmission }
        return pending.filter { $0.scope == scope }.map { Pending(reference: $0.reference, intent: $0.intent) }
    }

    /// Save before any network dispatch. An ambiguous storage error must
    /// never be converted into a new operation or an unjournaled send.
    package func stage(scope: AgentExtensionSubmissionScope, reference: String,
                       body: String) throws -> AgentExtensionSubmissionIntent {
        if let existing = try intent(scope: scope, reference: reference) {
            guard existing.body == body else { throw AgentExtensionSubmissionStoreError.unresolvedSubmission }
            return existing
        }
        guard Self.valid(body: body) else { throw AgentExtensionSubmissionStoreError.invalidSubmission }
        let next = AgentExtensionSubmissionIntent(id: UUID(), body: body)
        try persist(pending + [.init(scope: scope, reference: reference, intent: next)])
        return next
    }

    /// Only a receipt for the original operation clears it. An older message
    /// with identical form text is not a receipt for the pending operation.
    package func complete(scope: AgentExtensionSubmissionScope, reference: String,
                          operationID: String) throws {
        guard let saved = try intent(scope: scope, reference: reference),
              saved.operationID == operationID else { return }
        try persist(pending.filter { !($0.scope == scope && $0.reference == reference) })
    }

    private static func valid(reference: String) -> Bool {
        reference.utf8.count <= 80 &&
            reference.range(of: #"^[a-f0-9]{32}:[1-9][0-9]{0,5}@[a-f0-9]{40}$"#,
                            options: .regularExpression) != nil
    }

    private static func valid(body: String) -> Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && body.utf8.count <= 16_384
    }

    private static func validate(_ entries: [Entry]) throws {
        guard entries.count <= maximumEntries,
              Set(entries.map(\.intent.id)).count == entries.count,
              entries.allSatisfy({ $0.scope.isValid && valid(reference: $0.reference) && valid(body: $0.intent.body) }),
              entries.allSatisfy({ entry in
                  entries.filter { $0.scope == entry.scope && $0.reference == entry.reference }.count == 1
              }) else { throw AgentExtensionSubmissionStoreError.unsafeStorage }
    }

    private static func isPrivate(_ url: URL, expected: FileAttributeType, maximumSize: Int?) throws -> Bool {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        }
        guard attributes[.type] as? FileAttributeType == expected,
              let mode = attributes[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0 else { throw AgentExtensionSubmissionStoreError.unsafeStorage }
        if let maximumSize {
            guard let size = attributes[.size] as? NSNumber, size.intValue <= maximumSize else {
                throw AgentExtensionSubmissionStoreError.unsafeStorage
            }
        }
        return true
    }

    private func persist(_ entries: [Entry]) throws {
        try Self.validate(entries)
        let data = try JSONEncoder().encode(Snapshot(version: 1, pending: entries))
        guard data.count <= Self.maximumFileBytes else { throw AgentExtensionSubmissionStoreError.unsafeStorage }
        do {
            _ = try Self.isPrivate(file, expected: .typeRegular, maximumSize: Self.maximumFileBytes)
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.synchronize()
            pending = entries
        } catch {
            storageFailed = true
            throw error
        }
    }
}
