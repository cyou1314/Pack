import Foundation
import Darwin

/// The App holds the existing AgentWorkspaceLease for the root's entire lifetime.
struct AgentLongTaskStore: Sendable {
    private static let jobLimit = 64
    private static let fileLimit = 4 * 1024 * 1024
    private let directory: URL

    init(root: URL) throws {
        directory = root.appendingPathComponent("LongTasks", isDirectory: true)
        if try Self.attributes(directory) == nil {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try AgentExecutionResultStore.syncDirectory(root)
        }
        _ = try Self.privateItem(directory, type: .typeDirectory)
    }

    func load() throws -> [UUID: AgentLongTaskJob] {
        _ = try Self.privateItem(directory, type: .typeDirectory)
        let entries = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: nil)
        var jobs: [UUID: AgentLongTaskJob] = [:]
        var invocations = Set<UUID>()
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix(".write-"), name.hasSuffix(".tmp"),
               UUID(uuidString: String(name.dropFirst(7).dropLast(4))) != nil {
                _ = try Self.privateItem(entry, type: .typeRegular)
                try FileManager.default.removeItem(at: entry)
                continue
            }
            guard entry.pathExtension == "json", jobs.count < Self.jobLimit,
                  let id = UUID(uuidString: entry.deletingPathExtension().lastPathComponent),
                  entry.lastPathComponent == file(id).lastPathComponent else {
                throw AgentLongTaskError.storage
            }
            let attributes = try Self.privateItem(entry, type: .typeRegular)
            guard let size = attributes[.size] as? NSNumber,
                  (1...Self.fileLimit).contains(size.intValue) else {
                throw AgentLongTaskError.storage
            }
            let bytes = try Data(contentsOf: entry)
            let job = try JSONDecoder().decode(AgentLongTaskJob.self, from: bytes)
            guard bytes.count == size.intValue, job.id == id, jobs[id] == nil,
                  try job.isValid(),
                  job.steps.allSatisfy({ invocations.insert($0.id).inserted }) else {
                throw AgentLongTaskError.storage
            }
            jobs[id] = job
        }
        return jobs
    }

    func save(_ job: AgentLongTaskJob, existingCount: Int, replacing: Bool) throws {
        guard existingCount < Self.jobLimit || replacing else { throw AgentLongTaskError.capacity }
        _ = try Self.privateItem(directory, type: .typeDirectory)
        let destination = file(job.id)
        if replacing {
            _ = try Self.privateItem(destination, type: .typeRegular)
        } else if try Self.attributes(destination) != nil {
            throw AgentLongTaskError.storage
        }
        let data = try JSONEncoder().encode(job)
        // Reserve room for retry metadata and longer terminal state names.
        let writeLimit = replacing ? Self.fileLimit : Self.fileLimit - 4096
        guard data.count <= writeLimit else { throw AgentLongTaskError.capacity }
        let temporary = directory.appendingPathComponent(".write-" + UUID().uuidString + ".tmp")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                             mode_t(0o600))
        guard fd >= 0 else { throw AgentLongTaskError.storage }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(temporary.path, destination.path) == 0 else {
            throw AgentLongTaskError.storage
        }
        try AgentExecutionResultStore.syncDirectory(directory)
    }

    private func file(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString.lowercased() + ".json")
    }

    private static func attributes(_ file: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: file.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func privateItem(_ file: URL, type: FileAttributeType) throws -> [FileAttributeKey: Any] {
        guard let attributes = try attributes(file), attributes[.type] as? FileAttributeType == type,
              let permissions = attributes[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0,
              let owner = attributes[.ownerAccountID] as? NSNumber, owner.uint32Value == geteuid() else {
            throw AgentLongTaskError.storage
        }
        if type == .typeRegular {
            guard (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else {
                throw AgentLongTaskError.storage
            }
        }
        return attributes
    }
}
