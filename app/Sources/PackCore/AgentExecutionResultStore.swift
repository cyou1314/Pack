import Foundation
import CryptoKit
import Darwin

/// Local immutable result objects. Filenames derive only from execution IDs;
/// the journal binds the exact bytes with SHA-256. No paths come from the Hub.
struct AgentExecutionResultStore: Sendable {
    private let root: URL
    private var directory: URL { root.appendingPathComponent("ExecutionResults", isDirectory: true) }
    static let maximumFileBytes: Int64 = 16 * 1024 * 1024
    static let maximumTotalBytes: Int64 = 512 * 1024 * 1024
    static let maximumFiles = 4096

    init(directory: URL) { self.root = directory }

    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func file(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    private func validateDirectory() throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              let mode = attrs[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0,
              let owner = attrs[.ownerAccountID] as? NSNumber,
              owner.uint32Value == geteuid() else {
            throw AgentExecutionJournalError.unsafeStorage
        }
    }

    private func ensureDirectory() throws {
        // Existing directories must be validated, never recreated or replaced.
        do {
            try validateDirectory()
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try validateDirectory()
        }
        try Self.syncDirectory(root)
    }

    private func load(_ url: URL) throws -> Data {
        try validateDirectory()
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let permissions = attrs[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0,
              let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value == geteuid(),
              let size = attrs[.size] as? NSNumber,
              size.intValue > 0, size.int64Value <= Self.maximumFileBytes else {
            throw AgentExecutionJournalError.unsafeStorage
        }
        let bytes = try Data(contentsOf: url)
        guard bytes.count == size.intValue else { throw AgentExecutionJournalError.corruptJournal }
        return bytes
    }

    struct Inventory: Sendable {
        var bytes: Int64 = 0
        var fileCount = 0
        var resultIDs: Set<UUID> = []
    }

    /// Count all regular files, including orphaned objects and interrupted
    /// temporary writes. Never follow links, delete or adopt unknown files.
    func inventory() throws -> Inventory {
        do {
            try validateDirectory()
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return Inventory()
        }
        var value = Inventory()
        for url in try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil, options: []) {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let permissions = attrs[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o077 == 0,
                  let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value == geteuid(),
                  let size = attrs[.size] as? NSNumber, size.int64Value >= 0 else {
                throw AgentExecutionJournalError.unsafeStorage
            }
            let (sum, overflow) = value.bytes.addingReportingOverflow(size.int64Value)
            guard !overflow else { throw AgentExecutionJournalError.unsafeStorage }
            value.bytes = sum
            value.fileCount += 1
            if url.pathExtension == "json",
               let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
               url.lastPathComponent == file(id).lastPathComponent {
                value.resultIDs.insert(id)
            }
        }
        return value
    }

    func checkAdmission(inventory: Inventory, dispatching: Int) throws {
        // Each admitted dispatch reserves one maximum-size result. Serialized
        // journal transitions prevent competing calls overcommitting the cap.
        // No physical disk-space guarantee is implied.
        guard dispatching >= 0, dispatching < Self.maximumFiles,
              inventory.fileCount <= Self.maximumFiles - dispatching - 1,
              inventory.bytes <= Self.maximumTotalBytes,
              Int64(dispatching + 1) <= (Self.maximumTotalBytes - inventory.bytes) / Self.maximumFileBytes else {
            throw AgentExecutionJournalError.resultStorageFull
        }
    }

    /// A committed hash is absent, so this is inspection only, never replay.
    func inspectUncommitted(executionID: UUID) throws -> AgentExecutionStoredResponse {
        do {
            return try JSONDecoder().decode(AgentExecutionStoredResponse.self, from: load(file(executionID)))
        } catch let error as AgentExecutionJournalError {
            throw error
        } catch {
            throw AgentExecutionJournalError.corruptJournal
        }
    }

    func write(_ response: AgentExecutionStoredResponse, executionID: UUID) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(response)
        guard Int64(data.count) <= Self.maximumFileBytes else {
            throw AgentExecutionJournalError.responseTooLarge
        }
        try ensureDirectory()
        let destination = file(executionID)
        let hash = Self.digest(data)
        // Reuse only an exact immutable object (e.g. interrupted migration).
        // A different or unsafe pre-existing result is never overwritten.
        do {
            let previous = try load(destination)
            guard previous == data else { throw AgentExecutionJournalError.corruptJournal }
            try Self.syncDirectory(directory)
            return hash
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            // A new object may be created below.
        }
        let temporary = directory.appendingPathComponent(".result-" + UUID().uuidString + ".tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                              attributes: [.posixPermissions: 0o600]) else {
            throw AgentExecutionJournalError.unsafeStorage
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }
        try handle.synchronize()
        // Atomic, no-overwrite publication. The private temporary object is
        // removed only after the destination is linked and the directory synced.
        try FileManager.default.linkItem(at: temporary, to: destination)
        try Self.syncDirectory(directory)
        return hash
    }

    func read(executionID: UUID, digest: String) throws -> AgentExecutionStoredResponse {
        guard Self.validDigest(digest) else { throw AgentExecutionJournalError.corruptJournal }
        do {
            let bytes = try load(file(executionID))
            guard Self.digest(bytes) == digest else { throw AgentExecutionJournalError.corruptJournal }
            return try JSONDecoder().decode(AgentExecutionStoredResponse.self, from: bytes)
        } catch let error as AgentExecutionJournalError {
            throw error
        } catch {
            throw AgentExecutionJournalError.corruptJournal
        }
    }

    static func syncDirectory(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw AgentExecutionJournalError.unsafeStorage }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw AgentExecutionJournalError.unsafeStorage }
    }
}
