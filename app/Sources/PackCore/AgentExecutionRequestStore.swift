import Foundation

public enum AgentExecutionRequestStoreError: Error, Equatable, Sendable {
    case unsafeStorage
    case corruptRequest
    case executionConflict
    case requestTooLarge
    case storageFull
}

/// Stores only the request payload needed to explicitly continue a `prepared`
/// API invocation. It is separate from the metadata-only journal and never
/// leaves the private local Agent workspace.
public struct AgentExecutionRequestStore: Sendable {
    private struct Entry: Codable, Equatable {
        let executionID: UUID
        let profileID: UUID
        let providerID: String
        let modelID: String
        let requestFingerprint: String
        let request: AgentChatRequest
    }

    private static let maximumFileBytes = 2_200_000
    private static let maximumTotalBytes: Int64 = 32 * 1024 * 1024
    private static let maximumFiles = 128
    private let directory: URL

    public init(directory parent: URL) throws {
        guard parent.isFileURL else { throw AgentExecutionRequestStoreError.unsafeStorage }
        let values = try parent.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: parent.path)
        guard values.isDirectory == true, values.isSymbolicLink != true,
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else {
            throw AgentExecutionRequestStoreError.unsafeStorage
        }

        let requestDirectory = parent.appendingPathComponent("ExecutionRequests", isDirectory: true)
        if !FileManager.default.fileExists(atPath: requestDirectory.path) {
            try FileManager.default.createDirectory(at: requestDirectory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        try Self.validateDirectory(requestDirectory)
        self.directory = requestDirectory
    }

    public func save(_ request: AgentChatRequest, executionID: UUID, profileID: UUID,
                     providerID: String, modelID: String, fingerprint: String) throws {
        let entry = Entry(executionID: executionID, profileID: profileID,
                          providerID: providerID, modelID: modelID,
                          requestFingerprint: fingerprint, request: request)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumFileBytes else {
            throw AgentExecutionRequestStoreError.requestTooLarge
        }
        let file = fileURL(executionID)
        if let existing = try readEntryIfPresent(file) {
            guard existing == entry else { throw AgentExecutionRequestStoreError.executionConflict }
            return
        }
        try checkCapacity(addingBytes: Int64(data.count))
        try writeAtomically(data, to: file)
        try Self.validateFile(file, maximumBytes: Self.maximumFileBytes)
    }

    public func read(executionID: UUID, profileID: UUID) throws -> AgentChatRequest? {
        guard let entry = try readEntryIfPresent(fileURL(executionID)) else { return nil }
        guard entry.executionID == executionID, entry.profileID == profileID,
              let fingerprint = try? AgentProviderClient.requestFingerprint(
                entry.request, providerID: entry.providerID, modelID: entry.modelID),
              fingerprint.caseInsensitiveCompare(entry.requestFingerprint) == .orderedSame else {
            throw AgentExecutionRequestStoreError.corruptRequest
        }
        return entry.request
    }

    public func remove(executionID: UUID) throws {
        let file = fileURL(executionID)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try Self.validateFile(file, maximumBytes: Self.maximumFileBytes)
        try FileManager.default.removeItem(at: file)
        try AgentExecutionResultStore.syncDirectory(directory)
    }

    /// Keep only request payloads whose journal records remain prepared.
    public func retainOnly(_ executionIDs: Set<UUID>) throws {
        try Self.validateDirectory(directory)
        try removeInterruptedTemporaryFiles()
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [])
        var removedAny = false
        for file in files {
            guard !file.lastPathComponent.hasPrefix(".") else {
                throw AgentExecutionRequestStoreError.unsafeStorage
            }
            try Self.validateFile(file, maximumBytes: Self.maximumFileBytes)
            let name = file.deletingPathExtension().lastPathComponent
            guard file.pathExtension == "json", let id = UUID(uuidString: name) else {
                throw AgentExecutionRequestStoreError.unsafeStorage
            }
            if !executionIDs.contains(id) {
                try FileManager.default.removeItem(at: file)
                removedAny = true
            }
        }
        if removedAny { try AgentExecutionResultStore.syncDirectory(directory) }
    }

    private func fileURL(_ executionID: UUID) -> URL {
        directory.appendingPathComponent(executionID.uuidString.lowercased() + ".json")
    }

    private func writeAtomically(_ data: Data, to destination: URL) throws {
        let temporary = directory.appendingPathComponent(
            ".request-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                              attributes: [.posixPermissions: 0o600]) else {
            throw AgentExecutionRequestStoreError.unsafeStorage
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            try FileManager.default.linkItem(at: temporary, to: destination)
            try AgentExecutionResultStore.syncDirectory(directory)
            try FileManager.default.removeItem(at: temporary)
            try AgentExecutionResultStore.syncDirectory(directory)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw AgentExecutionRequestStoreError.unsafeStorage
        }
    }

    private func removeInterruptedTemporaryFiles() throws {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [])
        var removedAny = false
        for file in files {
            let name = file.lastPathComponent
            guard name.hasPrefix(".request-"), file.pathExtension == "tmp" else { continue }
            try Self.validateFile(file, maximumBytes: Self.maximumFileBytes)
            let id = file.deletingPathExtension().lastPathComponent
                .dropFirst(".request-".count)
            guard UUID(uuidString: String(id)) != nil else {
                throw AgentExecutionRequestStoreError.unsafeStorage
            }
            try FileManager.default.removeItem(at: file)
            removedAny = true
        }
        if removedAny { try AgentExecutionResultStore.syncDirectory(directory) }
    }

    private func readEntryIfPresent(_ file: URL) throws -> Entry? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try Self.validateFile(file, maximumBytes: Self.maximumFileBytes)
        do {
            return try JSONDecoder().decode(Entry.self, from: Data(contentsOf: file))
        } catch {
            throw AgentExecutionRequestStoreError.corruptRequest
        }
    }

    private func checkCapacity(addingBytes: Int64) throws {
        try Self.validateDirectory(directory)
        try removeInterruptedTemporaryFiles()
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [])
        guard files.count < Self.maximumFiles else { throw AgentExecutionRequestStoreError.storageFull }
        var total: Int64 = 0
        for file in files {
            guard !file.lastPathComponent.hasPrefix(".") else {
                throw AgentExecutionRequestStoreError.unsafeStorage
            }
            try Self.validateFile(file, maximumBytes: Self.maximumFileBytes)
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let sum = total.addingReportingOverflow(Int64(size))
            guard !sum.overflow else { throw AgentExecutionRequestStoreError.storageFull }
            total = sum.partialValue
        }
        let next = total.addingReportingOverflow(addingBytes)
        guard !next.overflow, next.partialValue <= Self.maximumTotalBytes else {
            throw AgentExecutionRequestStoreError.storageFull
        }
    }

    private static func validateDirectory(_ directory: URL) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard values.isDirectory == true, values.isSymbolicLink != true,
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else {
            throw AgentExecutionRequestStoreError.unsafeStorage
        }
    }

    private static func validateFile(_ file: URL, maximumBytes: Int) throws {
        let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        guard values.isSymbolicLink != true,
              attributes[.type] as? FileAttributeType == .typeRegular,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0,
              let size = attributes[.size] as? NSNumber,
              size.intValue <= maximumBytes else {
            throw AgentExecutionRequestStoreError.unsafeStorage
        }
    }
}
