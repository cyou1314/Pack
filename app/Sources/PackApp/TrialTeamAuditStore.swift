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
    private var historyName: String { "team-audit-history-v1-\(room).json" }
    private static let limit = 262_144
    private static let historyLimit = 16_384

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

    private func readEnvelope<Value: Decodable>(_ type: Value.Type, file: String,
                                                limit: Int, dir: Int32) throws -> Value? {
        let fd = openat(dir, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Problem.unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var s = stat()
        guard fstat(fd, &s) == 0, s.st_uid == geteuid(), s.st_nlink == 1,
              s.st_mode & 0o170000 == 0o100000, s.st_mode & 0o077 == 0,
              s.st_size > 0, s.st_size <= limit,
              let data = try handle.read(upToCount: limit + 1), data.count == s.st_size
        else { throw Problem.invalid }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        guard Data(SHA256.hash(data: envelope.bytes)) == envelope.digest else { throw Problem.invalid }
        return try JSONDecoder().decode(type, from: envelope.bytes)
    }

    private func read(_ dir: Int32) throws -> TrialTeamAudit? {
        guard let run = try readEnvelope(TrialTeamAudit.self, file: name, limit: Self.limit, dir: dir)
        else { return nil }
        try run.validate(trial: session.id, room: room)
        return run
    }

    private func readHistory(_ dir: Int32) throws -> TrialTeamAuditHistory {
        let history = try readEnvelope(TrialTeamAuditHistory.self, file: historyName,
                                      limit: Self.historyLimit, dir: dir)
            ?? TrialTeamAuditHistory(trial: session.id, room: room)
        try history.validate(trial: session.id, room: room)
        return history
    }

    func load() throws -> TrialTeamAudit? {
        try privateFolder(session.workspace)
        if !FileManager.default.fileExists(atPath: directory.path) { return nil }
        return try locked(create: false) { try read($0) }
    }

    private func writeEnvelope<Value: Encodable>(_ value: Value, file: String,
                                                 limit: Int, dir: Int32) throws {
        let bytes = try JSONEncoder().encode(value)
        let data = try JSONEncoder().encode(Envelope(bytes: bytes, digest: Data(SHA256.hash(data: bytes))))
        guard data.count <= limit else { throw Problem.invalid }
        let temp = ".team-audit-\(UUID().uuidString).tmp"
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Problem.unavailable }
        defer { unlinkat(dir, temp, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard renameat(dir, temp, dir, file) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
    }

    private func write(_ run: TrialTeamAudit, dir: Int32) throws {
        try writeEnvelope(run, file: name, limit: Self.limit, dir: dir)
    }

    func begin(_ request: TrialTeamAudit.Request) throws -> TrialTeamAudit {
        let run = try TrialTeamAudit(trial: session.id, room: room, request: request)
        return try locked(create: true) { dir in
            guard try read(dir) == nil else { throw Problem.stale }
            try write(run, dir: dir)
            return run
        }
    }

    /// Call only for an explicit retain-and-start action. Do not use as a fallback
    /// for the existing Start or Clear controls. Unfinished work is never replaced.
    func beginAnother(_ request: TrialTeamAudit.Request, after expected: TrialTeamAudit) throws -> TrialTeamAudit {
        let next = try TrialTeamAudit(trial: session.id, room: room, request: request)
        return try locked(create: false) { dir in
            let previous = try current(expected, dir: dir)
            var history = try readHistory(dir)
            try history.retain(previous)
            // Ensure the receipt is on disk before replacing the active review.
            // Rewrite even if already present: a previous rename may have succeeded
            // without a confirmed directory sync. Retaining the same UUID is idempotent.
            try writeEnvelope(history, file: historyName, limit: Self.historyLimit, dir: dir)
            try write(next, dir: dir)
            return next
        }
    }

    func confirmedHistory() throws -> [TrialTeamAuditHistory.Receipt] {
        try privateFolder(session.workspace)
        if !FileManager.default.fileExists(atPath: directory.path) { return [] }
        return try locked(create: false) { try readHistory($0).entries }
    }

    /// Future explicit history deletion: never clears a current or unfinished review.
    func clearConfirmedHistory(_ expected: [TrialTeamAuditHistory.Receipt]) throws {
        guard !expected.isEmpty else { throw Problem.stale }
        try locked(create: false) { dir in
            guard try readHistory(dir).entries == expected else { throw Problem.stale }
            guard unlinkat(dir, historyName, 0) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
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
