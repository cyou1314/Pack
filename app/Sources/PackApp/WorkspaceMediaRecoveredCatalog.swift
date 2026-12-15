import CryptoKit
import Darwin
import Foundation
import PackCore

/// Read-only metadata for a reviewed collection; names are generated from
/// approved asset ids. The original local filenames and paths never arrive here.
struct WorkspaceMediaRecoveryPreview: Equatable {
    let item: WorkspaceMediaBackupController.Item
    let revision: String
    let sessionEpoch: UUID
    let destinationWorkspace: UUID
    let plan: WorkspaceLargeMediaArchive.Plan

    var assets: [WorkspaceLargeMediaArchive.Asset] { plan.assets }

    static func copiedName(_ asset: WorkspaceLargeMediaArchive.Asset) -> String {
        "Pack-" + asset.id.uuidString.lowercased() + "." + asset.kind.rawValue
    }

    static func description(_ asset: WorkspaceLargeMediaArchive.Asset) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(asset.length), countStyle: .file)
        return asset.kind.rawValue.uppercased() + " · " + bytes + " · SHA-256 " + String(asset.sha256.prefix(12))
    }
}

struct WorkspaceMediaRecoveredCatalog {
    let preview: WorkspaceMediaRecoveryPreview
    let stage: WorkspaceLargeMediaArchive.Stage

    struct ChosenDirectory {
        let url: URL
        let resolved: URL
        let device: Int32
        let inode: UInt64
    }

    /// Hold the exact user-chosen directory identity across the asynchronous
    /// account/revision check. No destination bytes are written during review.
    static func reviewDestination(_ url: URL) throws -> ChosenDirectory {
        guard url.isFileURL else { throw WorkspaceIssue.invalid }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let flags = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink == false else { throw WorkspaceIssue.invalid }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var info = stat()
        guard lstat(resolved.path, &info) == 0, info.st_mode & 0o170000 == 0o040000
        else { throw WorkspaceIssue.invalid }
        return ChosenDirectory(url: url, resolved: resolved, device: info.st_dev, inode: info.st_ino)
    }

    /// A chosen directory, never a silently replaced file. Write privately
    /// beside the destination, verify every byte, then link one new entry
    /// without a replace option. Unsupported destinations fail closed.
    static func saveVerified(_ asset: WorkspaceLargeMediaArchive.Asset, from stage: WorkspaceLargeMediaArchive.Stage,
                             stagingParent: URL, directory: ChosenDirectory) throws -> URL {
        guard let file = stage.file(for: asset), stage.plan.assets.count <= WorkspaceLargeMediaArchive.assetLimit,
              (1...WorkspaceLargeMediaArchive.assetBytes).contains(asset.length),
              stage.directory.deletingLastPathComponent().path == stagingParent.path,
              stage.directory.lastPathComponent.hasPrefix(".pack-media-stage-"),
              stage.directory.resolvingSymlinksInPath().path ==
                stagingParent.resolvingSymlinksInPath().appendingPathComponent(stage.directory.lastPathComponent).path
        else { throw WorkspaceIssue.invalid }

        let access = directory.url.startAccessingSecurityScopedResource()
        defer { if access { directory.url.stopAccessingSecurityScopedResource() } }
        let target = directory.url.standardizedFileURL.resolvingSymlinksInPath()
        guard target.path == directory.resolved.path else { throw WorkspaceIssue.invalid }
        let base = stagingParent.standardizedFileURL.resolvingSymlinksInPath().path
        guard target.path != base, !target.path.hasPrefix(base + "/") else { throw WorkspaceIssue.invalid }
        // Never place copies back into any Pack trial or its internal journals.
        var parent = target
        while parent.path != "/" {
            var marker = stat()
            let path = parent.appendingPathComponent(".pack-trial-id").path
            guard lstat(path, &marker) != 0, errno == ENOENT else { throw WorkspaceIssue.invalid }
            let next = parent.deletingLastPathComponent()
            if next.path == parent.path { break }
            parent = next
        }
        let dirFD = open(target.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFD >= 0 else { throw WorkspaceIssue.invalid }
        defer { close(dirFD) }
        var identity = stat()
        guard fstat(dirFD, &identity) == 0, identity.st_dev == directory.device,
              identity.st_ino == directory.inode else { throw WorkspaceIssue.invalid }
        let sourceFD = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard sourceFD >= 0 else { throw WorkspaceIssue.invalid }
        let input = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: true)
        defer { try? input.close() }
        var source = stat()
        guard fstat(sourceFD, &source) == 0, source.st_mode & 0o170000 == 0o100000,
              source.st_uid == geteuid(), source.st_nlink == 1, source.st_mode & 0o077 == 0,
              source.st_size == asset.length else { throw WorkspaceIssue.invalid }

        let name = WorkspaceMediaRecoveryPreview.copiedName(asset)
        var occupied = stat()
        guard fstatat(dirFD, name, &occupied, AT_SYMLINK_NOFOLLOW) != 0 else { throw WorkspaceIssue.occupied }
        guard errno == ENOENT else { throw WorkspaceIssue.invalid }
        let temporary = ".pack-copy-" + UUID().uuidString
        let fd = openat(dirFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WorkspaceIssue.unavailable }
        defer { _ = unlinkat(dirFD, temporary, 0) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        var hash = SHA256(), remaining = asset.length
        while remaining > 0 {
            try Task.checkCancellation()
            let count = min(remaining, WorkspaceLargeMediaArchive.chunkBytes)
            guard let data = try input.read(upToCount: count), data.count == count else { throw WorkspaceIssue.invalid }
            hash.update(data: data)
            try output.write(contentsOf: data)
            remaining -= count
        }
        guard try input.read(upToCount: 1)?.isEmpty ?? true else { throw WorkspaceIssue.invalid }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == asset.sha256 else { throw WorkspaceIssue.invalid }
        try output.synchronize()
        try Task.checkCancellation()
        // linkat cannot clobber a name created after the preflight.
        if linkat(dirFD, temporary, dirFD, name, 0) != 0 {
            if errno == EEXIST { throw WorkspaceIssue.occupied }
            throw WorkspaceIssue.unavailable
        }
        return target.appendingPathComponent(name)
    }
}
