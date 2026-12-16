import Foundation
import CryptoKit
import Darwin

/// One explicit, local checkpoint per trial room. Flat file intentionally outside
/// the portable agent allowlist. It counts as nonempty for restore until cleared.
/// A digest catches torn/corrupt records; it is not an authorization credential.
struct TrialTeamAuditStore {
    typealias Problem = TrialTeamAudit.Problem
    let session: PackTrialLaunch.Session
    let room: Int
    private var directory: URL { session.workspace.appendingPathComponent("Agents", isDirectory: true) }
    private var name: String { "team-audit-v1-\(room).json" }
    private static let limit = 262_144

    private struct Envelope: Codable {
        let bytes: Data
        let digest: Data
    }

    private func privateFolder(_ path: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: path.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid()
        else { throw Problem.unavailable }
    }

    private func locked<Result>(create: Bool, _ operation: (Int32) throws -> Result) throws -> Result {
        guard room > 0, !session.id.isEmpty else { throw Problem.invalid }
        try privateFolder(session.workspace)
        let fm = FileManager.default
        if create && !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        }
        try privateFolder(directory)
        let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Problem.unavailable }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem.stale }
        defer { flock(fd, LOCK_UN) }
        return try operation(fd)
    }

    private func read(_ dir: Int32) throws -> TrialTeamAudit? {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Problem.unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
              s.st_mode & 0o170000 == 0o100000, s.st_mode & 0o077 == 0,
              s.st_size > 0, s.st_size <= Self.limit,
              let data = try handle.read(upToCount: Self.limit + 1), data.count == s.st_size
        else { throw Problem.invalid }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard Data(SHA256.hash(data: envelope.bytes)) == envelope.digest else { throw Problem.invalid }
        let run = try JSONDecoder().decode(TrialTeamAudit.self, from: envelope.bytes)
        try run.validate(trial: session.id, room: room)
        return run
    }

    func load() throws -> TrialTeamAudit? {
        try privateFolder(session.workspace)
        if !FileManager.default.fileExists(atPath: directory.path) { return nil }
        return try locked(create: false) { try read($0) }
    }

    private func write(_ run: TrialTeamAudit, dir: Int32) throws {
        let bytes = try JSONEncoder().encode(run)
        let data = try JSONEncoder().encode(Envelope(bytes: bytes, digest: Data(SHA256.hash(data: bytes))))
        guard data.count <= Self.limit else { throw Problem.invalid }
        let temp = ".team-audit-\(UUID().uuidString).tmp"
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Problem.unavailable }
        defer { unlinkat(dir, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard renameat(dir, temp, dir, name) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
    }

    func begin(_ request: TrialTeamAudit.Request) throws -> TrialTeamAudit {
        let run = try TrialTeamAudit(trial: session.id, room: room, request: request)
        return try locked(create: true) { dir in
            guard try read(dir) == nil else { throw Problem.stale }
            try write(run, dir: dir)
            return run
        }
    }

    private func current(_ expected: TrialTeamAudit, dir: Int32) throws -> TrialTeamAudit {
        guard let run = try read(dir), expected == run,
              expected.request.original.utf8.elementsEqual(run.request.original.utf8),
              expected.request.candidate.utf8.elementsEqual(run.request.candidate.utf8)
        else { throw Problem.stale }
        return run
    }

    func apply(_ action: TrialTeamAudit.Action, to expected: TrialTeamAudit) throws -> TrialTeamAudit {
        try locked(create: false) { dir in
            var run = try current(expected, dir: dir)
            try run.apply(action)
            try write(run, dir: dir)
            return run
        }
    }

    func clear(_ expected: TrialTeamAudit) throws {
        try locked(create: false) { dir in
            _ = try current(expected, dir: dir)
            guard unlinkat(dir, name, 0) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
        }
    }
}
