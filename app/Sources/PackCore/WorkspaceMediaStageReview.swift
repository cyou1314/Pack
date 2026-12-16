import CryptoKit
import Darwin
import Foundation

/// Identifies only scratch folders created by a current media restore. This is
/// a local hint, never a verified asset, backup receipt or deletion permit.
package struct WorkspaceMediaStageReview: Sendable {
    private static let stagePrefix = ".pack-media-stage-"
    private static let ticketPrefix = ".pack-media-inflight-"
    private static let ticketSuffix = ".ticket"
    private static let recordLimit = 4096
    private static let scanLimit = 512

    package struct Report: Equatable, Sendable {
        package let waiting: Int
        package let uncertain: Bool
    }

    fileprivate struct Identity: Codable, Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let born: Int
        let nanos: Int

        init(_ st: stat) {
            device = st.st_dev
            inode = st.st_ino
            born = st.st_birthtimespec.tv_sec
            nanos = st.st_birthtimespec.tv_nsec
        }
    }

    private struct Stamp: Codable, Equatable {
        let version: Int
        let scope: String
        let root: Identity
        let stage: Identity
        let operation: UUID
    }

    package final class Ticket: @unchecked Sendable {
        private let owner: Int32
        private let parent: Int32
        private let name: String
        private let identity: Identity

        fileprivate init(owner: Int32, parent: Int32, name: String, identity: Identity) {
            self.owner = owner; self.parent = parent; self.name = name; self.identity = identity
        }

        deinit { close(owner); close(parent) }

        // No deletion of media here. Only retire the specific receipt opened
        // and owned by this live attempt, not a replacement at the same name.
        package func retire() throws {
            var current = stat()
            guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  Identity(current) == identity, WorkspaceMediaStageReview.privateItem(current, kind: 0o100000),
                  current.st_nlink == 1, unlinkat(parent, name, 0) == 0, fsync(parent) == 0
            else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        }
    }

    private let trial: URL
    private let scratch: URL
    private let scope: String

    package init(workspace: UUID, trial: URL, scratch: URL) {
        self.trial = trial.standardizedFileURL
        self.scratch = scratch.standardizedFileURL
        // No path, filenames, material identifiers, or account details are
        // persisted in clear. Unlike a capability, this hash grants nothing.
        var hash = SHA256()
        for field in ["pack-local-media-stage-review-v1", workspace.uuidString,
                      self.trial.path, self.scratch.path] {
            var length = UInt32(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(data: Data($0)) }
            hash.update(data: Data(field.utf8))
        }
        scope = Data(hash.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    private static func privateItem(_ st: stat, kind: mode_t) -> Bool {
        st.st_uid == geteuid() && st.st_mode & 0o170000 == kind && st.st_mode & 0o077 == 0
    }

    private func checkedDirectory(_ fd: Int32) throws -> Identity {
        var st = stat()
        guard fstat(fd, &st) == 0, Self.privateItem(st, kind: 0o040000)
        else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        return Identity(st)
    }

    // Resolve only immediate private descendants of the stamped trial. An
    // absent scratch is normal; aliases and unsafe/unreadable paths are not.
    private func scratchDescriptor() throws -> Int32? {
        let relative = Array(scratch.pathComponents.dropFirst(trial.pathComponents.count))
        guard scratch.isFileURL, trial.isFileURL, scratch.pathComponents.starts(with: trial.pathComponents),
              (1...2).contains(relative.count), !relative.contains("."), !relative.contains("..")
        else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var fd = open(trial.path, flags)
        guard fd >= 0 else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        do {
            _ = try checkedDirectory(fd)
            for name in relative {
                let nested = openat(fd, name, flags)
                if nested < 0 {
                    if errno == ENOENT { close(fd); return nil }
                    throw WorkspaceLargeMediaArchive.Issue.invalid
                }
                close(fd)
                fd = nested
                _ = try checkedDirectory(fd)
            }
            return fd
        } catch { close(fd); throw error }
    }

    package func start(_ folder: URL) throws -> Ticket {
        let path = folder.standardizedFileURL
        let leaf = path.lastPathComponent
        guard path.deletingLastPathComponent().path == scratch.path,
              leaf.hasPrefix(Self.stagePrefix),
              let id = UUID(uuidString: String(leaf.dropFirst(Self.stagePrefix.count))),
              leaf == Self.stagePrefix + id.uuidString, let parent = try scratchDescriptor()
        else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        var transferred = false
        defer { if !transferred { close(parent) } }
        let inside = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard inside >= 0 else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        defer { close(inside) }
        let payload = try JSONEncoder().encode(Stamp(version: 1, scope: scope,
            root: checkedDirectory(parent), stage: checkedDirectory(inside), operation: id))
        let name = Self.ticketPrefix + id.uuidString + Self.ticketSuffix
        let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW |
                        O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        var recorded = false
        defer { if !recorded { close(fd) } } // failed/partly-written ticket is unknown, never accepted
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_nlink == 1, Self.privateItem(st, kind: 0o100000)
        else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try output.write(contentsOf: payload)
        guard fsync(fd) == 0, fsync(parent) == 0 else { throw WorkspaceLargeMediaArchive.Issue.invalid }
        recorded = true
        transferred = true
        return Ticket(owner: fd, parent: parent, name: name, identity: Identity(st))
    }

    /// Does not create directories, consume tickets, read media or contact any
    /// service. Old stages without a ticket are not considered or enumerated.
    package func scan() -> Report {
        do {
            guard let fd = try scratchDescriptor() else { return Report(waiting: 0, uncertain: false) }
            defer { close(fd) }
            let root = try checkedDirectory(fd)
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw WorkspaceLargeMediaArchive.Issue.invalid }
            guard let entries = fdopendir(copy) else {
                close(copy)
                throw WorkspaceLargeMediaArchive.Issue.invalid
            }
            defer { closedir(entries) }
            var waiting = 0, uncertain = false
            for _ in 0..<Self.scanLimit {
                errno = 0
                guard let entry = readdir(entries) else {
                    return Report(waiting: waiting, uncertain: uncertain || errno != 0)
                }
                let capacity = Int(entry.pointee.d_namlen) + 1
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
                }
                guard name.hasPrefix(Self.ticketPrefix) else { continue }
                let id = String(name.dropFirst(Self.ticketPrefix.count).dropLast(Self.ticketSuffix.count))
                guard let uuid = UUID(uuidString: id), name == Self.ticketPrefix + uuid.uuidString + Self.ticketSuffix
                else { uncertain = true; continue }
                switch classify(fd, name: name, id: uuid, root: root) {
                case .pending: waiting += 1
                case .active: break
                case .unknown: uncertain = true
                }
            }
            return Report(waiting: waiting, uncertain: true)
        } catch { return Report(waiting: 0, uncertain: true) }
    }

    private enum Finding { case pending, active, unknown }

    private func classify(_ parent: Int32, name: String, id: UUID, root: Identity) -> Finding {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return .unknown }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_nlink == 1, Self.privateItem(st, kind: 0o100000),
              (0...Int64(Self.recordLimit)).contains(st.st_size) else { return .unknown }
        guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK ? .active : .unknown }
        guard let bytes = try? input.read(upToCount: Self.recordLimit + 1), bytes.count == Int(st.st_size),
              let data = try? JSONDecoder().decode(Stamp.self, from: bytes),
              data.version == 1, data.scope == scope, data.root == root, data.operation == id
        else { return .unknown }
        let stage = openat(parent, Self.stagePrefix + id.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stage >= 0 else { return .unknown }
        defer { close(stage) }
        guard (try? checkedDirectory(stage)) == data.stage,
              fstatat(parent, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              Self.privateItem(st, kind: 0o100000), st.st_nlink == 1 else { return .unknown }
        var actual = stat()
        guard fstat(fd, &actual) == 0, Identity(actual) == Identity(st),
              fstatat(parent, Self.stagePrefix + id.uuidString, &actual, AT_SYMLINK_NOFOLLOW) == 0,
              Self.privateItem(actual, kind: 0o040000), Identity(actual) == data.stage else { return .unknown }
        return .pending
    }
}
