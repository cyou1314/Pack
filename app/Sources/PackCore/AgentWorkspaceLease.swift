import Foundation
import Darwin

package enum AgentWorkspaceLeaseError: Error, Equatable {
    case unsafeStorage
    case alreadyOpen
    case systemFailure(Int32)
}

/// A process-lifetime lease over the entire Agent workspace. Acquire before
/// loading *any* mutable snapshots (including recovery on journal startup).
/// Do not unlink the lock file: competing processes must lock the same inode.
/// This protects cooperating Pack installations, not arbitrary local writers.
package final class AgentWorkspaceLease: @unchecked Sendable {
    private let descriptor: Int32

    package init(directory: URL) throws {
        guard directory.isFileURL else { throw AgentWorkspaceLeaseError.unsafeStorage }
        let dir = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw AgentWorkspaceLeaseError.systemFailure(errno) }
        defer { Darwin.close(dir) }
        var directoryStat = stat()
        guard fstat(dir, &directoryStat) == 0,
              directoryStat.st_uid == geteuid(),
              directoryStat.st_mode & 0o077 == 0 else {
            throw AgentWorkspaceLeaseError.unsafeStorage
        }

        let name = ".agent-workspace.lock"
        // Darwin.open has a nonvariadic Swift overlay. Verify the opened
        // inode against the already-open directory below before admitting it.
        let fd = Darwin.open(directory.appendingPathComponent(name).path,
                             O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC,
                             mode_t(0o600))
        guard fd >= 0 else { throw AgentWorkspaceLeaseError.systemFailure(errno) }
        var acquired = false
        defer { if !acquired { Darwin.close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o077 == 0 else {
            throw AgentWorkspaceLeaseError.unsafeStorage
        }
        guard Darwin.flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            if code == EWOULDBLOCK || code == EAGAIN {
                throw AgentWorkspaceLeaseError.alreadyOpen
            }
            throw AgentWorkspaceLeaseError.systemFailure(code)
        }
        var named = stat()
        guard fstatat(dir, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == info.st_dev, named.st_ino == info.st_ino,
              named.st_nlink == 1 else {
            throw AgentWorkspaceLeaseError.unsafeStorage
        }
        descriptor = fd
        acquired = true
    }

    deinit { Darwin.close(descriptor) }
}
