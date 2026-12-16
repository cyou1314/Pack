import Darwin
import Foundation

/// Only an installation *hint*. A matching unsigned bundle can be copied or
/// forged; no status authenticates a publisher or authorizes starting a process.
enum OfficialFreefallInstallation {
    static let releasePage = URL(string: "https://github.com/walidboulanouar/freefall/releases/latest")!
    static let permissionsGuide = URL(string: "https://github.com/walidboulanouar/freefall/blob/e92774592e0f7502c630040acdf3fe2df6da1872/README.md#what-leaves-your-computer")!

    private static let bundleName = "Freefall.app"
    private static let identifier = "ai.freefall.app"
    private static let executableName = "Freefall"
    static let reviewedVersion = "0.2.0"
    private static let reviewedBuild = "1"
    static let maxPlistBytes = 64 * 1024

    enum Status: Equatable, Sendable {
        case notFoundInStandardFolders
        case matchesReviewedMetadata
        case versionNotVerified
        case unableToInspect
        case ambiguous
    }

    private enum Lookup: Error { case notFound, invalid }

    static func detect() -> Status {
        inspect(applicationRoots: [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ])
    }

    // Synchronous: the no-materialization policy only applies to this thread.
    // Inspecting does not use Launch Services, app code, or a shell.
    static func inspect(applicationRoots: [URL]) -> Status {
        let policy = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let scope = IOPOL_SCOPE_THREAD
        let oldPolicy = getiopolicy_np(policy, scope)
        guard oldPolicy >= 0, setiopolicy_np(policy, scope, IOPOL_MATERIALIZE_DATALESS_FILES_OFF) == 0 else {
            return .unableToInspect
        }
        defer { _ = setiopolicy_np(policy, scope, oldPolicy) }
        var result: Status?
        for root in applicationRoots {
            let candidate: Status
            do {
                candidate = try inspectCandidate(in: root)
            } catch Lookup.notFound {
                continue
            } catch {
                candidate = .unableToInspect
            }
            guard result == nil else { return .ambiguous }
            result = candidate
        }
        return result ?? .notFoundInStandardFolders
    }

    private static func inspectCandidate(in root: URL) throws -> Status {
        let applications = try openRoot(root)
        defer { _ = Darwin.close(applications) }
        let bundle = try openDirectory(bundleName, relativeTo: applications, missingIsAbsent: true)
        defer { _ = Darwin.close(bundle) }
        let contents = try openDirectory("Contents", relativeTo: bundle, missingIsAbsent: false)
        defer { _ = Darwin.close(contents) }
        let plist = try readPlist(under: contents)

        guard plist["CFBundleIdentifier"] as? String == identifier,
              plist["CFBundlePackageType"] as? String == "APPL",
              plist["CFBundleExecutable"] as? String == executableName,
              plist["CFBundleShortVersionString"] as? String == reviewedVersion,
              plist["CFBundleVersion"] as? String == reviewedBuild else {
            return .versionNotVerified
        }
        // Inspect stat metadata only. Do not read the executable or run it.
        let binaries = try openDirectory("MacOS", relativeTo: contents, missingIsAbsent: false)
        defer { _ = Darwin.close(binaries) }
        let executable = try regularFile(executableName, under: binaries)
        guard executable.st_size > 0, executable.st_mode & 0o111 != 0 else { throw Lookup.invalid }
        return .matchesReviewedMetadata
    }

    private static func openRoot(_ url: URL) throws -> Int32 {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), !url.path.utf8.contains(0) else { throw Lookup.invalid }
        // Foundation sometimes spells these two Darwin-owned aliases without
        // /private. Do not resolve any user or app link.
        let literal = url.path
        let scoped = literal.hasPrefix("/var/") || literal.hasPrefix("/tmp/") ? "/private" + literal : literal
        let parts = scoped.split(separator: "/").map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ $0 != "." && $0 != ".." }) else { throw Lookup.invalid }
        var directory = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard directory >= 0 else { throw Lookup.invalid }
        do {
            for part in parts {
                let next = try openDirectory(part, relativeTo: directory, missingIsAbsent: true)
                _ = Darwin.close(directory)
                directory = next
            }
            return directory
        } catch {
            _ = Darwin.close(directory)
            throw error
        }
    }

    private static func openDirectory(_ name: String, relativeTo parent: Int32, missingIsAbsent: Bool) throws -> Int32 {
        let fd = name.withCString {
            Darwin.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        if fd < 0 {
            if missingIsAbsent && errno == ENOENT { throw Lookup.notFound }
            throw Lookup.invalid
        }
        var info = stat()
        var filesystem = statfs()
        guard fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(fd, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else {
            _ = Darwin.close(fd)
            throw Lookup.invalid
        }
        return fd
    }

    private static func regularFile(_ name: String, under directory: Int32) throws -> stat {
        var info = stat()
        guard name.withCString({ fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_flags & UInt32(SF_DATALESS) == 0 else { throw Lookup.invalid }
        return info
    }

    private static func readPlist(under directory: Int32) throws -> [String: Any] {
        let name = "Info.plist"
        let initial = try regularFile(name, under: directory)
        guard initial.st_size > 0, initial.st_size <= Int64(maxPlistBytes) else { throw Lookup.invalid }
        let fd = name.withCString { Darwin.openat(directory, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
        guard fd >= 0 else { throw Lookup.invalid }
        defer { _ = Darwin.close(fd) }

        func sameRegularSnapshot(_ info: stat) -> Bool {
            info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) &&
            info.st_flags & UInt32(SF_DATALESS) == 0 &&
            info.st_dev == initial.st_dev && info.st_ino == initial.st_ino &&
            info.st_size == initial.st_size &&
            info.st_mtimespec.tv_sec == initial.st_mtimespec.tv_sec &&
            info.st_mtimespec.tv_nsec == initial.st_mtimespec.tv_nsec &&
            info.st_ctimespec.tv_sec == initial.st_ctimespec.tv_sec &&
            info.st_ctimespec.tv_nsec == initial.st_ctimespec.tv_nsec
        }
        var opened = stat()
        var filesystem = statfs()
        guard fstat(fd, &opened) == 0, sameRegularSnapshot(opened),
              fstatfs(fd, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else {
            throw Lookup.invalid
        }
        let expected = Int(initial.st_size)
        var bytes = [UInt8](repeating: 0, count: expected + 1)
        var count = 0
        while count <= expected {
            let remaining = expected + 1 - count
            let n = bytes.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: count), remaining)
            }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw Lookup.invalid }
            if n == 0 { break }
            count += n
        }
        guard count == expected, fstat(fd, &opened) == 0, sameRegularSnapshot(opened),
              let dictionary = try PropertyListSerialization.propertyList(
                from: Data(bytes.prefix(count)), options: [], format: nil
              ) as? [String: Any] else { throw Lookup.invalid }
        return dictionary
    }
}
