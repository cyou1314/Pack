import Foundation
import Darwin

/// Private local-only archive of explicitly approved base requests. The
/// separate binding's exact fingerprints remain the authority for replay.
/// No API credentials, dependency outputs or Hub claim fences are stored here.
struct AgentApprovedRequestStore: Sendable {
    private struct Archive: Codable {
        let schemaVersion: Int
        let scopeID: UUID
        let requests: [String: AgentChatRequest]
    }

    private let root: URL
    private var directory: URL { root.appendingPathComponent("ApprovedRequests", isDirectory: true) }
    private static let fileLimit: Int64 = 16 * 1024 * 1024
    private static let totalLimit: Int64 = 128 * 1024 * 1024
    private static let countLimit = 1024

    init(directory: URL) { root = directory }

    private func attributes(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func validate(_ attrs: [FileAttributeKey: Any], type: FileAttributeType) throws {
        guard attrs[.type] as? FileAttributeType == type,
              let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0,
              let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value == geteuid() else {
            throw AgentCollaborationBindingError.unsafeStorage
        }
    }

    private func file(_ scopeID: UUID) -> URL {
        directory.appendingPathComponent(scopeID.uuidString.lowercased() + ".json")
    }

    private func validateRequests(_ requests: [String: AgentChatRequest],
                                  binding: AgentLocalCollaborationBinding) throws {
        guard Set(requests.keys) == Set(binding.steps.map(\.key)) else {
            throw AgentCollaborationWorkspaceError.bindingChanged
        }
        for step in binding.steps {
            guard let approval = step.requestApproval, let request = requests[step.key],
                  try approval.matches(request, profileID: step.profileID,
                                       providerID: approval.providerID, modelID: approval.modelID) else {
                throw AgentCollaborationWorkspaceError.bindingChanged
            }
        }
    }

    func read(binding: AgentLocalCollaborationBinding) throws -> [String: AgentChatRequest]? {
        guard let dirAttrs = try attributes(directory) else { return nil }
        try validate(dirAttrs, type: .typeDirectory)
        let url = file(binding.budgetScopeID)
        guard let attrs = try attributes(url) else { return nil }
        try validate(attrs, type: .typeRegular)
        guard let size = attrs[.size] as? NSNumber,
              size.int64Value > 0, size.int64Value <= Self.fileLimit else {
            throw AgentCollaborationBindingError.unsafeStorage
        }
        let data = try Data(contentsOf: url)
        guard Int64(data.count) == size.int64Value else {
            throw AgentCollaborationBindingError.unsafeStorage
        }
        let archive = try JSONDecoder().decode(Archive.self, from: data)
        guard archive.schemaVersion == 1, archive.scopeID == binding.budgetScopeID else {
            throw AgentCollaborationWorkspaceError.bindingChanged
        }
        try validateRequests(archive.requests, binding: binding)
        return archive.requests
    }

    func save(_ requests: [String: AgentChatRequest], binding: AgentLocalCollaborationBinding) throws {
        try validateRequests(requests, binding: binding)
        if let previous = try read(binding: binding) {
            guard previous == requests else { throw AgentCollaborationWorkspaceError.bindingChanged }
            try AgentExecutionResultStore.syncDirectory(directory)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(Archive(schemaVersion: 1, scopeID: binding.budgetScopeID,
                                              requests: requests))
        guard Int64(data.count) <= Self.fileLimit else {
            throw AgentCollaborationWorkspaceError.approvedRequestStorageFull
        }
        if let attrs = try attributes(directory) {
            try validate(attrs, type: .typeDirectory)
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            guard let attrs = try attributes(directory) else {
                throw AgentCollaborationBindingError.unsafeStorage
            }
            try validate(attrs, type: .typeDirectory)
        }
        try AgentExecutionResultStore.syncDirectory(root)
        let entries = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil, options: [])
        guard entries.count < Self.countLimit else {
            throw AgentCollaborationWorkspaceError.approvedRequestStorageFull
        }
        var remaining = Self.totalLimit - Int64(data.count)
        for entry in entries {
            guard let attrs = try attributes(entry), let size = attrs[.size] as? NSNumber,
                  size.int64Value >= 0 else { throw AgentCollaborationBindingError.unsafeStorage }
            try validate(attrs, type: .typeRegular)
            guard size.int64Value <= remaining else {
                throw AgentCollaborationWorkspaceError.approvedRequestStorageFull
            }
            remaining -= size.int64Value
        }
        let temporary = directory.appendingPathComponent(".request-" + UUID().uuidString + ".tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                              attributes: [.posixPermissions: 0o600]) else {
            throw AgentCollaborationBindingError.unsafeStorage
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.synchronize()
        try FileManager.default.linkItem(at: temporary, to: file(binding.budgetScopeID))
        try AgentExecutionResultStore.syncDirectory(directory)
    }
}
