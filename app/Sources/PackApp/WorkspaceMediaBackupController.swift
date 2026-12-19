import CryptoKit
import Darwin
import Foundation
import ImageIO
import AVFoundation
import UniformTypeIdentifiers
import PackCore

private typealias MediaArchive = WorkspaceLargeMediaArchive

@MainActor
final class WorkspaceMediaBackupController {
    fileprivate struct ReviewScope: Equatable {
        let subject: String
        let clientID: String
        let epoch: UUID
        let workspace: UUID
    }

    struct Choice: Identifiable {
        let id: UUID
        let url: URL
        let kind: WorkspaceLargeMediaArchive.Kind
        let length: Int
        let device: Int32
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        fileprivate let scope: ReviewScope
    }

    struct Item: Identifiable, Equatable {
        let id: String
        let archive: UUID
        let workspace: UUID
        let keyID: String
    }

    private struct Catalog: Codable, Equatable {
        let version: Int
        let archive: UUID
        let workspace: UUID
        let mapping: [String: String]
    }

    private struct Pending: Codable, Equatable {
        let rootID: String
        let keyID: String
        let subject: String
        let clientID: String
        let catalog: Catalog
        let plan: MediaArchive.Plan
    }

    private let files: any WorkspaceMediaCloudFiles
    private let origin: UUID
    private let epoch: UUID
    private let root: URL
    private let trial: URL
    private let checkContent: @Sendable (URL, WorkspaceLargeMediaArchive.Kind) async throws -> Void
    private static let recordMax = 400 * 1024

    init(files: any WorkspaceMediaCloudFiles, origin: UUID, root: URL, trial: URL,
         epoch: UUID = UUID(), checkContent: (@Sendable (URL, WorkspaceLargeMediaArchive.Kind) async throws -> Void)? = nil) {
        self.files = files
        self.origin = origin
        self.epoch = epoch
        self.root = root
        self.trial = trial
        self.checkContent = checkContent ?? { url, kind in
            try await WorkspaceMediaBackupController.checkMedia(url, kind: kind)
        }
    }

    private var reviewScope: ReviewScope {
        ReviewScope(subject: files.subject, clientID: files.clientID, epoch: epoch, workspace: origin)
    }

    static func trialID(_ value: String) -> UUID? {
        let compact = Array(value)
        guard compact.count == 32 else { return nil }
        let lengths = [8, 4, 4, 4, 12]
        var offset = 0
        let parts = lengths.map { length in
            defer { offset += length }
            return String(compact[offset..<(offset + length)])
        }
        return UUID(uuidString: parts.joined(separator: "-"))
    }

    /// Only explicit file-picker choices. Never enumerate a running trial's
    /// role cards, generated receipt store, room, drafts, or private references.
    func review(_ urls: [URL]) throws -> [Choice] {
        guard (1...16).contains(urls.count) else { throw WorkspaceIssue.size }
        var seen = Set<URL>(), bytes = 0
        return try urls.map { url in
            guard url.isFileURL, !url.hasDirectoryPath else { throw WorkspaceIssue.invalid }
            let source = url.standardizedFileURL
            let resolved = source.resolvingSymlinksInPath()
            let trial = self.trial.standardizedFileURL.resolvingSymlinksInPath()
            guard !resolved.path.hasPrefix(trial.path + "/"), resolved != trial,
                  seen.insert(resolved).inserted else { throw WorkspaceIssue.invalid }
            // Also reject a file inside another Pack trial, including paths
            // reached via a symlinked directory. Check only its ancestors.
            var parent = resolved.deletingLastPathComponent()
            while parent.path != "/" {
                if FileManager.default.fileExists(atPath: parent.appendingPathComponent(".pack-trial-id").path) {
                    throw WorkspaceIssue.invalid
                }
                let next = parent.deletingLastPathComponent()
                if next == parent { break }
                parent = next
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let flags = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard flags.isRegularFile == true, flags.isSymbolicLink == false, let length = flags.fileSize,
                  (1...MediaArchive.assetBytes).contains(length) else { throw WorkspaceIssue.invalid }
            let kind: MediaArchive.Kind
            switch source.pathExtension.lowercased() {
            case "jpg", "jpeg": kind = .jpeg
            case "png": kind = .png
            case "mp4": kind = .mp4
            default: throw WorkspaceIssue.invalid
            }
            var file = stat()
            guard lstat(source.path, &file) == 0, file.st_mode & 0o170000 == 0o100000, file.st_size == length
            else { throw WorkspaceIssue.invalid }
            bytes += length
            guard bytes <= MediaArchive.snapshotBytes else { throw WorkspaceIssue.size }
            return Choice(id: UUID(), url: url, kind: kind, length: length, device: file.st_dev, inode: file.st_ino,
                          modifiedSeconds: file.st_mtimespec.tv_sec, modifiedNanoseconds: file.st_mtimespec.tv_nsec,
                          changedSeconds: file.st_ctimespec.tv_sec, changedNanoseconds: file.st_ctimespec.tv_nsec,
                          scope: reviewScope)
        }
    }

    /// Caller invokes only after the user confirms names/sizes and account.
    /// The upload plan and Drive IDs are persisted before the first write.
    func prepare(_ chosen: [Choice]) async throws -> UUID {
        // These are local chooser tickets, not transferable approval. OAuth
        // renewal in the same epoch keeps them; a new login or appData client
        // needs a fresh selection before we even reopen the source file.
        guard !chosen.isEmpty, chosen.allSatisfy({ $0.scope == reviewScope })
        else { throw WorkspaceIssue.unavailable }
        try Self.requireNoRestoreRequest(in: trial)
        try requireNewPlan()
        let fresh = try review(chosen.map(\.url))
        guard chosen.count == fresh.count, zip(chosen, fresh).allSatisfy({ pair in
            pair.0.url == pair.1.url && pair.0.kind == pair.1.kind && pair.0.length == pair.1.length
                && pair.0.device == pair.1.device && pair.0.inode == pair.1.inode
                && pair.0.modifiedSeconds == pair.1.modifiedSeconds
                && pair.0.modifiedNanoseconds == pair.1.modifiedNanoseconds
                && pair.0.changedSeconds == pair.1.changedSeconds && pair.0.changedNanoseconds == pair.1.changedNanoseconds
        }), Set(chosen.map(\.id)).count == chosen.count else { throw WorkspaceIssue.invalid }
        let createdRoot = !FileManager.default.fileExists(atPath: root.path)
        try ensureRoot()
        let planID = UUID()
        let directory = root.appendingPathComponent(planID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        do {
            var entries = [MediaArchive.Asset]()
            for item in chosen {
                try Task.checkCancellation()
                try Self.requireNoRestoreRequest(in: trial)
                let file = Self.assetPath(directory, item.id, kind: item.kind)
                let task = Task.detached {
                    try Self.copy(item.url, to: file, length: item.length, device: item.device, inode: item.inode,
                                  seconds: item.modifiedSeconds, nanos: item.modifiedNanoseconds,
                                  changedSeconds: item.changedSeconds, changedNanos: item.changedNanoseconds)
                }
                let digest = try await withTaskCancellationHandler(operation: { try await task.value },
                                                                    onCancel: { task.cancel() })
                try await checkContent(file, item.kind)
                entries.append(.init(id: item.id, room: 0, message: 0, kind: item.kind, length: item.length,
                                     sha256: digest, approvedSelection: planID))
            }
            try Self.requireNoRestoreRequest(in: trial)
            let plan = try MediaArchive.Plan(id: planID, assets: entries)
            let scope = try MediaArchive.Scope(accountSubject: files.subject, workspace: origin)
            let key = SymmetricKey(size: .bits256)
            let skeleton = try MediaArchive(scope: scope, key: key, transport: WorkspaceMediaMappedTransport(mapping: [:], files: files))
            let logical = try skeleton.logicalObjectIDs(plan)
            try requireNewPlan(plan)
            let ids = try await files.reserve(logical.count + 2)
            guard ids.count == logical.count + 2, Set(ids).count == ids.count,
                  ids.allSatisfy(PackDrive.validDriveID) else { throw WorkspaceIssue.invalid }
            let catalog = Catalog(version: 3, archive: plan.id, workspace: origin,
                                  mapping: Dictionary(uniqueKeysWithValues: zip(logical, ids.prefix(logical.count))))
            let record = Pending(rootID: ids[logical.count], keyID: ids[logical.count + 1],
                                 subject: files.subject, clientID: files.clientID, catalog: catalog, plan: plan)
            try Self.requireNoRestoreRequest(in: trial)
            try requireNewPlan(plan)
            try Self.writePrivate(key.withUnsafeBytes { Data($0) }, at: directory.appendingPathComponent("key"))
            try Self.writePrivate(JSONEncoder().encode(record), at: directory.appendingPathComponent("pending"))
            try Self.syncDirectory(directory)
            try Self.syncDirectory(root)
            try Self.syncDirectory(root.deletingLastPathComponent())
            return plan.id
        } catch {
            // Only our freshly created scratch directory, never the originals
            // or any earlier approved plan, is discarded here.
            try? FileManager.default.removeItem(at: directory)
            if createdRoot { _ = rmdir(root.path) }
            throw error
        }
    }

    func pendingPlans() throws -> [UUID] {
        let work = pendingWork()
        guard work.allowsNewPlan else { throw WorkspaceIssue.unavailable }
        return work.actions.map(\.id)
    }

    func pendingWork() -> PendingWork {
        do { return try scanPending() }
        catch { return PendingWork(actions: [], uncertain: true) }
    }

    private func requireNewPlan(_ own: MediaArchive.Plan? = nil) throws {
        // Only disregard the directory created by this prepare call, and only
        // while the new plan has not been published locally. Never infer a
        // clean inventory from a damaged ticket or a failed directory read.
        let work = try scanPending(excluding: own?.id)
        guard work.allowsNewPlan else { throw WorkspaceIssue.unavailable }
        guard let own else { return }
        let selected = Set(own.assets.map(\.sha256))
        for action in work.actions where action.verifyOnly {
            let pending = try readPending(action.id)
            guard selected.isDisjoint(with: pending.plan.assets.map(\.sha256))
            else { throw WorkspaceIssue.unavailable }
        }
    }

    private nonisolated static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw WorkspaceIssue.unavailable }
        return false
    }

    private func scanPending(excluding own: UUID? = nil) throws -> PendingWork {
        try Self.privateDirectory(trial, create: false)
        // A genuine absence is normal in an untouched trial. Fail closed on
        // a non-directory parent, a dangling link or an inaccessible root.
        let parent = root.deletingLastPathComponent()
        guard parent.path == trial.path || parent.deletingLastPathComponent().path == trial.path
        else { throw WorkspaceIssue.invalid }
        guard try Self.exists(parent) else { return .init(actions: []) }
        try Self.privateDirectory(parent, create: false)
        guard try Self.exists(root) else { return .init(actions: []) }
        try Self.privateDirectory(root, create: false)
        let candidates = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        // Unrelated cache entries and previously confirmed plans must not
        // consume the bounded budget for opening pending records. If either
        // budget is reached, do not present a partial count as exhaustive.
        var work = PendingWork(actions: [])
        var checked = 0, opened = 0
        for item in candidates {
            guard let id = UUID(uuidString: item.lastPathComponent),
                  id.uuidString == item.lastPathComponent else { continue }
            guard checked < 5_000 else { work.limited = true; break }
            checked += 1
            if id == own { continue }
            do {
                try Self.privateDirectory(item, create: false)
                let completion = try Self.inspectCompletion(in: item)
                if completion.finished { continue }
                if completion.needsRepair {
                    // Expose narrowly recognized plans only for full read-back.
                    // Do not let other backups through before durable repair.
                    work.uncertain = true
                }
                guard opened < 500 else { work.limited = true; break }
                opened += 1
                let record = try decodePending(id)
                guard record.subject == files.subject, record.clientID == files.clientID,
                      record.catalog.workspace == origin else { continue }
                work.actions.append(PendingAction(id: id,
                    verifyOnly: completion.needsRepair || Self.possiblySubmitted(item)))
            } catch {
                // Other valid plans can still be inspected. Never expose a
                // damaged record's ID or count it as resumable.
                work.uncertain = true
            }
        }
        work.actions.sort { $0.id.uuidString < $1.id.uuidString }
        return work
    }

    private func ensureRoot() throws {
        let parent = root.deletingLastPathComponent()
        guard parent.path == trial.path || parent.deletingLastPathComponent().path == trial.path else { throw WorkspaceIssue.invalid }
        try Self.privateDirectory(trial, create: false)
        try Self.privateDirectory(parent, create: parent.path != trial.path)
        try Self.privateDirectory(root, create: true)
    }

    private func readPending(_ id: UUID) throws -> Pending {
        let pending = try decodePending(id)
        guard pending.subject == files.subject, pending.clientID == files.clientID,
              pending.catalog.workspace == origin else { throw WorkspaceIssue.invalid }
        return pending
    }

    private func decodePending(_ id: UUID) throws -> Pending {
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try Self.privateDirectory(folder, create: false)
        let content = try Self.readLocal(folder.appendingPathComponent("pending"), limit: Self.recordMax)
        let pending = try JSONDecoder().decode(Pending.self, from: content)
        let checked = try MediaArchive.Plan(id: id, assets: pending.plan.assets)
        guard !pending.subject.isEmpty, !pending.clientID.isEmpty,
              pending.plan == checked, pending.catalog.archive == id,
              PackDrive.validDriveID(pending.rootID), PackDrive.validDriveID(pending.keyID),
              pending.rootID != pending.keyID, checked.assets.allSatisfy({ $0.approvedSelection == id })
        else { throw WorkspaceIssue.invalid }
        try validate(pending.catalog, for: Item(id: pending.rootID, archive: id,
            workspace: pending.catalog.workspace, keyID: pending.keyID))
        return pending
    }

    // A local stop sign, never evidence of a successful write. Absence of
    // remote objects after this point cannot authorize another submission.
    private nonisolated static func possiblySubmitted(_ folder: URL) -> Bool {
        for name in ["catalog-attempt", "completed", "completion-commit"] {
            var info = stat()
            if lstat(folder.appendingPathComponent(name).path, &info) == 0 || errno != ENOENT { return true }
        }
        return false
    }

    struct PendingAction: Identifiable {
        let id: UUID
        let verifyOnly: Bool

        var title: String {
            (verifyOnly ? "只核对提交结果 " : "续传已批准备份 ") + String(id.uuidString.prefix(8))
        }
    }

    struct PendingWork {
        var actions: [PendingAction]
        var limited = false
        var uncertain = false
        var allowsNewPlan: Bool { !limited && !uncertain }
        var warning: String? {
            if uncertain {
                return "本机待处理记录未能完整核验。已暂停新备份；请保留原件，不要重复上传。检查磁盘和权限后，重新查看备份与待续传。"
            }
            if limited {
                return "本机待处理列表只显示部分记录。已暂停新备份；未列出不代表已确认，请保留原件，不要重复上传。"
            }
            return nil
        }
        var verificationCount: Int { actions.filter(\.verifyOnly).count }
        var resumableCount: Int { actions.count - verificationCount }
    }

    private nonisolated static func requireWritable(_ folder: URL, trial: URL, verifyOnly: Bool) throws {
        try Task.checkCancellation()
        try requireNoRestoreRequest(in: trial)
        guard !verifyOnly, !possiblySubmitted(folder) else { throw WorkspaceIssue.unavailable }
    }

    private func visibleCatalog(_ item: Item) async throws -> [Item] {
        let current = try await list()
        guard current.filter({ $0.archive == item.archive && $0.workspace == item.workspace }) == [item]
        else { throw WorkspaceIssue.unavailable }
        return current
    }

    func resume(_ id: UUID) async throws -> Item {
        let receipt = try await resumeAndList(id)
        return receipt.item
    }

    func resumeAndList(_ id: UUID, verifyOnly: Bool = false) async throws -> (item: Item, visible: [Item]) {
        try Task.checkCancellation()
        try Self.requireNoRestoreRequest(in: trial)
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        let trialDirectory = try Self.openPlanDirectory(trial)
        defer { close(trialDirectory) }
        let mediaDirectory = try Self.openPlanDirectory(root)
        defer { close(mediaDirectory) }
        let descriptor = try Self.openPlanDirectory(folder)
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw WorkspaceIssue.occupied }
        try Self.requirePlanDirectory(folder, descriptor)
        guard let pendingFile = try Self.completionFile("pending", at: descriptor, limit: Self.recordMax)
        else { throw WorkspaceIssue.invalid }
        let pending = try readPending(id)
        let original = try Self.inspectCompletion(at: descriptor)
        let readOnly = verifyOnly || original.needsRepair || Self.possiblySubmitted(folder)
        if !readOnly { try requireNewPlan(pending.plan) }
        let secret = try Self.readLocal(folder.appendingPathComponent("key"), limit: 32)
        guard secret.count == 32 else { throw WorkspaceIssue.invalid }
        let key = SymmetricKey(data: secret)
        let item = Item(id: pending.rootID, archive: id, workspace: origin, keyID: pending.keyID)
        try validate(pending.catalog, for: item)
        let scope = try MediaArchive.Scope(accountSubject: files.subject, workspace: origin)
        let archive = try MediaArchive(scope: scope, key: key,
            transport: WorkspaceMediaMappedTransport(mapping: pending.catalog.mapping, files: files,
                beforeCreate: { [trial] in
                    try Self.requireWritable(folder, trial: trial, verifyOnly: readOnly)
                }))
        let addresses = try archive.logicalObjectIDs(pending.plan)
        guard Set(addresses) == Set(pending.catalog.mapping.keys) else { throw WorkspaceIssue.invalid }
        let plan = pending.plan
        let scan = Task.detached(priority: .utility) {
            try ApprovedSource.capture(scope: scope, plan: plan, directory: folder)
        }
        let source = try await withTaskCancellationHandler(operation: { try await scan.value },
                                                            onCancel: { scan.cancel() })
        // The chunk writer must never see data outside the approved bytes.
        // A whole-file hash at the end of the V3 publisher is too late to
        // prevent off-device staging of a changed local source.
        try Self.requireNoRestoreRequest(in: trial)
        // If still unlisted, avoid fetching up to 512 MiB to discover
        // that fact. A listed result still has to prove its bytes and key.
        if readOnly { _ = try await visibleCatalog(item) }
        try await archive.publish(plan, source: source)
        if try await files.read(id: item.keyID, limit: 32) == nil {
            try Self.requireWritable(folder, trial: trial, verifyOnly: readOnly)
            try await files.create(id: item.keyID, data: secret, properties: [:])
        }
        guard try await files.read(id: item.keyID, limit: 32) == secret else { throw WorkspaceIssue.invalid }
        // The catalog record is the only discoverable item. It is written last.
        let catalogBytes = try JSONEncoder().encode(pending.catalog)
        let catalogKey = catalogEncryptionKey(key, item: item)
        if try await files.read(id: item.id, limit: Self.recordMax) == nil {
            try Self.requireWritable(folder, trial: trial, verifyOnly: readOnly)
            guard let sealed = try AES.GCM.seal(catalogBytes, using: catalogKey, authenticating: aad(item)).combined,
                  sealed.count <= Self.recordMax else { throw WorkspaceIssue.size }
            try (files as? WorkspaceMediaDriveFiles)?.requireCurrentSession()
            // Exclusive + durable before the last POST. Even a crash between
            // this fence and handing the request to Drive leaves a read-only
            // reconciliation, not a second submission or a success claim.
            try Self.writePrivate(Data("v1".utf8), at: folder.appendingPathComponent("catalog-attempt"))
            try Self.syncDirectory(folder)
            try Self.requireNoRestoreRequest(in: trial)
            try await files.create(id: item.id, data: sealed, properties: [
                "app": WorkspaceMediaDriveFiles.catalog, "kind": "media-root-v3",
                "archive": item.archive.uuidString, "workspace": item.workspace.uuidString, "mediaKey": item.keyID
            ])
        }
        guard try await readCatalog(item, key: key) == pending.catalog else { throw WorkspaceIssue.invalid }
        // Older pending plans can already have a readable catalog without
        // a local stop sign. Preserve that evidence across this next await.
        if !Self.possiblySubmitted(folder) {
            try Self.writePrivate(Data("v1".utf8), at: folder.appendingPathComponent("catalog-attempt"))
            try Self.syncDirectory(folder)
        }
        // A direct read by preallocated ID alone cannot establish that the
        // recovery picker can find this publication. Require its exact row.
        let visible = try await visibleCatalog(item)
        try Task.checkCancellation()
        try (files as? WorkspaceMediaDriveFiles)?.requireCurrentSession()
        try Self.requireNoRestoreRequest(in: trial)
        try Self.requirePlanDirectory(trial, trialDirectory)
        try Self.requirePlanDirectory(root, mediaDirectory)
        try Self.requirePlanDirectory(folder, descriptor)
        guard try Self.completionFile("pending", at: descriptor, limit: Self.recordMax) == pendingFile,
              try readPending(id) == pending else { throw WorkspaceIssue.invalid }
        try Self.commitCompletion(in: folder, descriptor, original: original)
        return (item, visible)
    }

    func list() async throws -> [Item] {
        let roots = try await files.roots()
        guard roots.count <= 5000, Set(roots.map(\.id)).count == roots.count else { throw WorkspaceIssue.invalid }
        return try roots.compactMap { row in
            let p = row.appProperties ?? [:]
            guard p["app"] == WorkspaceMediaDriveFiles.catalog, p["kind"] == "media-root-v3" else { return nil }
            guard let archive = p["archive"].flatMap(UUID.init(uuidString:)),
                  let workspace = p["workspace"].flatMap(UUID.init(uuidString:)),
                  let key = p["mediaKey"], PackDrive.validDriveID(key), PackDrive.validDriveID(row.id), row.id != key
            else { throw WorkspaceIssue.invalid }
            return Item(id: row.id, archive: archive, workspace: workspace, keyID: key)
        }
    }

    private struct Revision: Encodable {
        let catalog: Catalog
        let plan: MediaArchive.Plan
    }

    func inspect(_ item: Item) async throws -> WorkspaceMediaRecoveryPreview {
        let (_, preview, _) = try await authenticatedArchive(item)
        return preview
    }

    private func authenticatedArchive(_ item: Item) async throws
        -> (MediaArchive, WorkspaceMediaRecoveryPreview, [String: String]) {
        guard PackDrive.validDriveID(item.id), PackDrive.validDriveID(item.keyID), item.id != item.keyID,
              let bytes = try await files.read(id: item.keyID, limit: 32), bytes.count == 32
        else { throw WorkspaceIssue.invalid }
        let key = SymmetricKey(data: bytes)
        let catalog = try await readCatalog(item, key: key)
        try validate(catalog, for: item)
        let scope = try MediaArchive.Scope(accountSubject: files.subject, workspace: item.workspace)
        let archive = try MediaArchive(scope: scope, key: key,
            transport: WorkspaceMediaMappedTransport(mapping: catalog.mapping, files: files))
        guard let plan = try await archive.publishedPlan(item.archive),
              plan.assets.allSatisfy({ $0.approvedSelection == item.archive }),
              Set(try archive.logicalObjectIDs(plan)) == Set(catalog.mapping.keys)
        else { throw WorkspaceIssue.invalid }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytesToSeal = aad(item) + (try encoder.encode(Revision(catalog: catalog, plan: plan)))
        let revision = SHA256.hash(data: bytesToSeal).map { String(format: "%02x", $0) }.joined()
        return (archive, WorkspaceMediaRecoveryPreview(item: item, revision: revision,
                                                       sessionEpoch: epoch, destinationWorkspace: origin, plan: plan),
                catalog.mapping)
    }

    private func requireReview(_ previous: WorkspaceMediaRecoveryPreview) throws {
        try Task.checkCancellation()
        try (files as? WorkspaceMediaDriveFiles)?.requireCurrentSession()
        try Self.requireNoRestoreRequest(in: trial)
        guard previous.sessionEpoch == epoch, previous.destinationWorkspace == origin
        else { throw WorkspaceIssue.unavailable }
    }

    func recover(_ previous: WorkspaceMediaRecoveryPreview,
                 resumable: Bool = false,
                 progress: (@MainActor @Sendable (WorkspaceLargeMediaArchive.RestoreProgress) -> Void)? = nil)
        async throws -> WorkspaceMediaRecoveredCatalog {
        try Task.checkCancellation()
        try requireReview(previous)
        let (archive, current, mapping) = try await authenticatedArchive(previous.item)
        guard current == previous else { throw WorkspaceIssue.invalid }
        try requireReview(current)
        let createdRoot = !FileManager.default.fileExists(atPath: root.path)
        try ensureRoot()
        do {
            let retry: MediaRetryFile?
            let checkpoint: MediaDownloadCheckpoint?
            if resumable, let drive = files as? WorkspaceMediaDriveFiles {
                let file = try MediaRetryFile(root: root, preview: current)
                retry = file
                checkpoint = MediaDownloadCheckpoint(file: file, drive: drive, mapping: mapping, trial: trial)
            } else {
                retry = nil
                checkpoint = nil
            }
            defer { try? retry?.handle.close() }
            let localReview = WorkspaceMediaStageReview(workspace: origin, trial: trial, scratch: root)
            let stage = try await archive.restore(current.item.archive, stagingIn: root, approvedPlan: current.plan,
                                                  checkpoint: checkpoint, localReview: localReview, progress: progress)
            do {
                // A full restore, session change or catalog replacement can
                // race the final block and sync. No stale stage is delivered.
                try requireReview(current)
                let latest = try await inspect(current.item)
                try Task.checkCancellation()
                try requireReview(current)
                guard stage.plan == current.plan, current == latest else { throw WorkspaceIssue.invalid }
                // Bytes alone do not mark this attempt verified; wait through
                // the last authenticated catalog and identity check first.
                try stage.confirmLocalStage()
                retry?.discardIfOwned()
                return WorkspaceMediaRecoveredCatalog(preview: current, stage: stage)
            } catch {
                do {
                    try FileManager.default.removeItem(at: stage.directory)
                    try stage.confirmLocalStage()
                } catch {}
                throw error
            }
        } catch {
            if createdRoot { _ = rmdir(root.path) } // removes only our empty parent
            throw error
        }
    }

    // Compatible internal/testing entry point. The UI always uses a review
    // before staging so it can display verified metadata before large downloads.
    func recover(_ item: Item) async throws -> WorkspaceLargeMediaArchive.Stage {
        let preview = try await inspect(item)
        return try await recover(preview).stage
    }

    func saveCopy(_ asset: WorkspaceLargeMediaArchive.Asset, from recovered: WorkspaceMediaRecoveredCatalog,
                  in directory: URL) async throws -> URL {
        try requireReview(recovered.preview)
        guard recovered.preview.assets.contains(asset), recovered.stage.plan == recovered.preview.plan
        else { throw WorkspaceIssue.invalid }
        let target = try WorkspaceMediaRecoveredCatalog.reviewDestination(directory)
        let current = try await inspect(recovered.preview.item)
        guard current == recovered.preview else { throw WorkspaceIssue.invalid }
        try requireReview(current)
        // No suspension between the current scope/revision check and the
        // nondestructive local commit. AppData is read-only in this path.
        return try WorkspaceMediaRecoveredCatalog.saveVerified(asset, from: recovered.stage,
                                                               stagingParent: root, directory: target)
    }

    private func aad(_ item: Item) -> Data {
        // UUIDs and Drive IDs cannot contain delimiter. Prefix the one
        // variable textual field with its byte count.
        Data(("pack-media-catalog-v3|\(files.subject.utf8.count):\(files.subject)|"
            + "\(files.clientID.utf8.count):\(files.clientID)|\(item.workspace)|\(item.archive)|\(item.id)|\(item.keyID)").utf8)
    }

    private func catalogEncryptionKey(_ key: SymmetricKey, item: Item) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: aad(item),
                             info: Data("pack-media-v3/catalog".utf8), outputByteCount: 32)
    }

    private func readCatalog(_ item: Item, key: SymmetricKey) async throws -> Catalog {
        guard let raw = try await files.read(id: item.id, limit: Self.recordMax),
              raw.count <= Self.recordMax,
              let box = try? AES.GCM.SealedBox(combined: raw),
              let decrypted = try? AES.GCM.open(box, using: catalogEncryptionKey(key, item: item), authenticating: aad(item))
        else { throw WorkspaceIssue.invalid }
        return try JSONDecoder().decode(Catalog.self, from: decrypted)
    }

    private func validate(_ catalog: Catalog, for item: Item) throws {
        guard catalog.version == 3, catalog.archive == item.archive, catalog.workspace == item.workspace,
              (2...770).contains(catalog.mapping.count),
              Set(catalog.mapping.values).count == catalog.mapping.count,
              !catalog.mapping.values.contains(item.keyID), !catalog.mapping.values.contains(item.id),
              catalog.mapping.values.allSatisfy(PackDrive.validDriveID)
        else { throw WorkspaceIssue.invalid }
    }

    private struct ApprovedSource: WorkspacePublishedMediaSource {
        let scope: WorkspaceLargeMediaArchive.Scope
        let plan: WorkspaceLargeMediaArchive.Plan
        let directory: URL
        let chunks: [UUID: [Data]]

        /// Freeze only digests in memory (not the files). Confirm the entire
        /// approved revision before making any cloud read or write.
        static func capture(scope: WorkspaceLargeMediaArchive.Scope, plan: WorkspaceLargeMediaArchive.Plan,
                            directory: URL) throws -> Self {
            var frozen = [UUID: [Data]]()
            for asset in plan.assets {
                try Task.checkCancellation()
                let handle = try WorkspaceMediaBackupController.privateRead(
                    WorkspaceMediaBackupController.assetPath(directory, asset.id, kind: asset.kind))
                defer { try? handle.close() }
                var digest = SHA256()
                var expected = [Data]()
                for offset in stride(from: 0, to: asset.length, by: WorkspaceLargeMediaArchive.chunkBytes) {
                    try Task.checkCancellation()
                    let count = min(WorkspaceLargeMediaArchive.chunkBytes, asset.length - offset)
                    guard let value = try handle.read(upToCount: count), value.count == count
                    else { throw WorkspaceLargeMediaArchive.Issue.sourceChanged }
                    digest.update(data: value)
                    expected.append(Data(SHA256.hash(data: value)))
                }
                let whole = digest.finalize().map { String(format: "%02x", $0) }.joined()
                guard whole == asset.sha256, try handle.read(upToCount: 1)?.isEmpty ?? true
                else { throw WorkspaceLargeMediaArchive.Issue.sourceChanged }
                frozen[asset.id] = expected
            }
            return Self(scope: scope, plan: plan, directory: directory, chunks: frozen)
        }

        func readPublished(_ asset: WorkspaceLargeMediaArchive.Asset, scope: WorkspaceLargeMediaArchive.Scope,
                           offset: Int, count: Int) async throws -> Data {
            let size = WorkspaceLargeMediaArchive.chunkBytes
            guard scope == self.scope, plan.assets.contains(asset), asset.approvedSelection == plan.id,
                  offset >= 0, offset < asset.length, offset.isMultiple(of: size),
                  count == min(size, asset.length - offset),
                  let expected = chunks[asset.id], expected.indices.contains(offset / size)
            else { throw WorkspaceIssue.invalid }
            let handle = try WorkspaceMediaBackupController.privateRead(
                WorkspaceMediaBackupController.assetPath(directory, asset.id, kind: asset.kind))
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            guard let value = try handle.read(upToCount: count), value.count == count,
                  Data(SHA256.hash(data: value)) == expected[offset / size]
            else { throw WorkspaceLargeMediaArchive.Issue.sourceChanged }
            return value
        }
    }

    fileprivate nonisolated static func requireNoRestoreRequest(in trial: URL) throws {
        var info = stat()
        let path = trial.appendingPathComponent(".pack-restore-request").path
        guard lstat(path, &info) != 0 else { throw WorkspaceIssue.occupied }
        guard errno == ENOENT else { throw WorkspaceIssue.invalid }
    }

    private nonisolated static func assetPath(_ parent: URL, _ id: UUID,
                                              kind: WorkspaceLargeMediaArchive.Kind) -> URL {
        parent.appendingPathComponent("approved-" + id.uuidString + "." + kind.rawValue)
    }

    private nonisolated static func privateDirectory(_ url: URL, create: Bool) throws {
        let fm = FileManager.default
        if create, !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0
        else { throw WorkspaceIssue.invalid }
    }

    private nonisolated static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw WorkspaceIssue.invalid }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw WorkspaceIssue.invalid }
    }

    private nonisolated static func privateRead(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw WorkspaceIssue.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_nlink == 1,
              st.st_mode & 0o170000 == 0o100000, st.st_mode & 0o077 == 0
        else { try? handle.close(); throw WorkspaceIssue.invalid }
        return handle
    }

    private nonisolated static func readLocal(_ url: URL, limit: Int) throws -> Data {
        let handle = try privateRead(url)
        defer { try? handle.close() }
        let result = try handle.read(upToCount: limit + 1) ?? Data()
        guard result.count <= limit else { throw WorkspaceIssue.size }
        return result
    }

    private struct CompletionFile: Equatable {
        let data: Data
        let device: Int32
        let inode: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    private struct CompletionState: Equatable {
        let marker: CompletionFile?
        let intent: CompletionFile?
        // A valid attempt is necessary to classify a legacy partial marker
        // or an outstanding completion commit. It is not a remote receipt.
        let attempt: CompletionFile?
        var finished: Bool { marker?.data == Data("confirmed".utf8) && intent == nil }
        var needsRepair: Bool { intent != nil || (marker != nil && !finished) }
    }

    private nonisolated static func openPlanDirectory(_ folder: URL) throws -> Int32 {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw WorkspaceIssue.invalid }
        do { try requirePlanDirectory(folder, fd) }
        catch { close(fd); throw error }
        return fd
    }

    private nonisolated static func requirePlanDirectory(_ folder: URL, _ fd: Int32) throws {
        var pinned = stat(), current = stat()
        guard fstat(fd, &pinned) == 0, lstat(folder.path, &current) == 0,
              current.st_dev == pinned.st_dev, current.st_ino == pinned.st_ino,
              current.st_uid == geteuid(), current.st_mode & 0o170000 == 0o040000,
              current.st_mode & 0o077 == 0 else { throw WorkspaceIssue.invalid }
    }

    private nonisolated static func completionFile(_ name: String, at directory: Int32,
                                                   limit: Int, synchronize: Bool = false) throws -> CompletionFile? {
        let fd = openat(directory, name, (synchronize ? O_RDWR : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            guard errno == ENOENT else { throw WorkspaceIssue.invalid }
            return nil
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var start = stat(), after = stat()
        guard fstat(fd, &start) == 0, start.st_uid == geteuid(), start.st_nlink == 1,
              start.st_mode & 0o170000 == 0o100000, start.st_mode & 0o077 == 0,
              start.st_size <= limit else { throw WorkspaceIssue.invalid }
        if synchronize, fsync(fd) != 0 { throw WorkspaceIssue.invalid }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit, data.count == start.st_size, fstat(fd, &after) == 0,
              after.st_nlink == start.st_nlink, after.st_uid == start.st_uid, after.st_mode == start.st_mode,
              after.st_size == start.st_size,
              after.st_mtimespec.tv_sec == start.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == start.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == start.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == start.st_ctimespec.tv_nsec else { throw WorkspaceIssue.invalid }
        return CompletionFile(data: data, device: start.st_dev, inode: start.st_ino,
            modifiedSeconds: start.st_mtimespec.tv_sec, modifiedNanoseconds: start.st_mtimespec.tv_nsec,
            changedSeconds: start.st_ctimespec.tv_sec, changedNanoseconds: start.st_ctimespec.tv_nsec)
    }

    private nonisolated static func inspectCompletion(in folder: URL) throws -> CompletionState {
        let fd = try openPlanDirectory(folder)
        defer { close(fd) }
        return try inspectCompletion(at: fd)
    }

    private nonisolated static func inspectCompletion(at fd: Int32) throws -> CompletionState {
        let expected = Data("confirmed".utf8)
        let marker = try completionFile("completed", at: fd, limit: expected.count)
        let intent = try completionFile("completion-commit", at: fd, limit: 0)
        guard marker.map({ expected.starts(with: $0.data) }) != false else { throw WorkspaceIssue.invalid }
        if intent != nil || (marker != nil && marker?.data != expected) {
            guard let attempt = try completionFile("catalog-attempt", at: fd, limit: 2),
                  attempt.data == Data("v1".utf8) else { throw WorkspaceIssue.invalid }
            return CompletionState(marker: marker, intent: intent, attempt: attempt)
        }
        return CompletionState(marker: marker, intent: nil, attempt: nil)
    }

    private nonisolated static func writeCompletionFile(_ data: Data, _ name: String,
                                                        at fd: Int32, removeOnFailure: Bool = false) throws {
        let file = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw WorkspaceIssue.occupied }
        let output = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? output.close() }
        do {
            try output.write(contentsOf: data)
            try output.synchronize()
        } catch {
            if removeOnFailure { _ = unlinkat(fd, name, 0) }
            throw error
        }
    }

    // Caller holds the plan-directory writer lock through full remote proof.
    // Where the terminal name is absent, RENAME_EXCL never clobbers it. A
    // legacy name may only be replaced after exact identity and prefix checks.
    // The lock serializes Pack writers; it is not a CAS against arbitrary
    // same-user modifications of a private directory.
    // Preserve the durable commit guard if the terminal rename or sync fails.
    private nonisolated static func commitCompletion(in folder: URL, _ fd: Int32,
                                                       original: CompletionState) throws {
        try requirePlanDirectory(folder, fd)
        guard try inspectCompletion(at: fd) == original else { throw WorkspaceIssue.invalid }
        if original.finished { return }
        let attempt = try completionFile("catalog-attempt", at: fd, limit: 2)
        guard attempt?.data == Data("v1".utf8),
              original.attempt == nil || original.attempt == attempt else { throw WorkspaceIssue.invalid }
        if original.intent == nil {
            // Empty is the entire valid guard, even if interrupted at open.
            // Never reach the terminal rename before its parent sync succeeds.
            try writeCompletionFile(Data(), "completion-commit", at: fd)
        }
        guard let intent = try completionFile("completion-commit", at: fd, limit: 0, synchronize: true),
              original.intent == nil || original.intent == intent,
              fsync(fd) == 0 else { throw WorkspaceIssue.invalid }
        let expected = Data("confirmed".utf8)
        if original.marker?.data != expected {
            let temporary = ".completion-\(UUID().uuidString).tmp"
            try writeCompletionFile(expected, temporary, at: fd, removeOnFailure: true)
            defer { _ = unlinkat(fd, temporary, 0) }
            try requirePlanDirectory(folder, fd)
            guard try completionFile("completed", at: fd, limit: expected.count) == original.marker,
                  try completionFile("completion-commit", at: fd, limit: 0) == intent,
                  try completionFile("catalog-attempt", at: fd, limit: 2) == attempt else {
                throw WorkspaceIssue.invalid
            }
            let status = original.marker == nil
                ? renameatx_np(fd, temporary, fd, "completed", UInt32(RENAME_EXCL))
                : renameat(fd, temporary, fd, "completed")
            guard status == 0 else { throw WorkspaceIssue.occupied }
        }
        guard fsync(fd) == 0 else { throw WorkspaceIssue.invalid }
        try requirePlanDirectory(folder, fd)
        guard try completionFile("completed", at: fd, limit: expected.count)?.data == expected,
              try completionFile("completion-commit", at: fd, limit: 0) == intent,
              unlinkat(fd, "completion-commit", 0) == 0, fsync(fd) == 0 else { throw WorkspaceIssue.invalid }
    }

    private nonisolated static func writePrivate(_ data: Data, at url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw WorkspaceIssue.occupied }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private nonisolated static func copy(_ url: URL, to destination: URL, length: Int,
                                          device: Int32, inode: UInt64, seconds: Int, nanos: Int,
                                          changedSeconds: Int, changedNanos: Int) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw WorkspaceIssue.invalid }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & 0o170000 == 0o100000, before.st_size == length,
              before.st_dev == device, before.st_ino == inode,
              before.st_mtimespec.tv_sec == seconds, before.st_mtimespec.tv_nsec == nanos,
              before.st_ctimespec.tv_sec == changedSeconds, before.st_ctimespec.tv_nsec == changedNanos else {
            throw WorkspaceIssue.invalid
        }
        try writePrivate(Data(), at: destination)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var digest = SHA256(), remaining = length
        while remaining > 0 {
            try Task.checkCancellation()
            let count = min(remaining, WorkspaceLargeMediaArchive.chunkBytes)
            guard let chunk = try input.read(upToCount: count), chunk.count == count else { throw WorkspaceIssue.invalid }
            try output.write(contentsOf: chunk)
            digest.update(data: chunk)
            remaining -= chunk.count
        }
        guard try input.read(upToCount: 1)?.isEmpty ?? true else { throw WorkspaceIssue.invalid }
        var after = stat()
        guard fstat(fd, &after) == 0, after.st_size == before.st_size,
              after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else { throw WorkspaceIssue.invalid }
        try output.synchronize()
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func checkMedia(_ url: URL, kind: WorkspaceLargeMediaArchive.Kind) async throws {
        if kind == .mp4 {
            let handle = try privateRead(url)
            defer { try? handle.close() }
            guard let header = try handle.read(upToCount: 16), header.count == 16,
                  String(decoding: header[4..<8], as: UTF8.self) == "ftyp" else { throw WorkspaceIssue.invalid }
            let movie = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            let video = try await movie.loadTracks(withMediaType: .video)
            let duration = try await movie.load(.duration).seconds
            guard !video.isEmpty, duration.isFinite, duration > 0, try await movie.load(.isPlayable)
            else { throw WorkspaceIssue.invalid }
        } else {
            guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetCount(image) == 1, let type = CGImageSourceGetType(image) as String?,
                  type == (kind == .jpeg ? UTType.jpeg.identifier : UTType.png.identifier)
            else { throw WorkspaceIssue.invalid }
        }
    }
}

/// Only encrypted chunks, in the deterministic order of the authenticated plan.
/// A new login can resume after a fresh review; the previous approval itself
/// never crosses login epochs. One nonblocking writer per destination/revision.
private struct MediaRetryFile: Sendable {
    let url: URL
    let handle: FileHandle
    let headerSize: UInt64

    init(root: URL, preview: WorkspaceMediaRecoveryPreview) throws {
        let binding = Data(("pack-media-retry-v1|" + preview.revision + "|"
            + preview.destinationWorkspace.uuidString).utf8)
        let name = SHA256.hash(data: binding).map { String(format: "%02x", $0) }.joined()
        let header = Data(("pack-media-retry-v1|" + name + "\n").utf8)
        url = root.appendingPathComponent(".pack-media-retry-" + name)
        headerSize = UInt64(header.count)
        let flags = O_RDWR | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC
        // A killed header write must never poison the stable retry name.
        // Publish a complete header without replacing a concurrent writer.
        var fd = open(url.path, flags)
        let created = fd < 0 && errno == ENOENT
        let scratch = root.appendingPathComponent(".pack-media-header-" + UUID().uuidString)
        if created { fd = open(scratch.path, flags | O_CREAT | O_EXCL, 0o600) }
        guard fd >= 0 else { throw WorkspaceIssue.occupied }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            var info = stat()
            let chunk = MediaArchive.chunkBytes
            let maximum = preview.assets.reduce(header.count) { total, asset in
                total + asset.length + 28 * ((asset.length + chunk - 1) / chunk)
            }
            guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & 0o170000 == 0o100000, info.st_mode & 0o077 == 0,
                  info.st_size <= Int64(maximum) else { throw WorkspaceIssue.invalid }
            if created {
                try file.write(contentsOf: header)
                try file.synchronize()
                guard renamex_np(scratch.path, url.path, UInt32(RENAME_EXCL)) == 0
                else { throw WorkspaceIssue.occupied }
            } else {
                guard try file.read(upToCount: header.count) == header else { throw WorkspaceIssue.invalid }
            }
            handle = file
        } catch {
            if created { _ = unlink(scratch.path) }
            try? file.close()
            throw error
        }
    }

    func discardIfOwned() {
        var opened = stat(), path = stat()
        guard fstat(handle.fileDescriptor, &opened) == 0, lstat(url.path, &path) == 0,
              opened.st_dev == path.st_dev, opened.st_ino == path.st_ino, opened.st_nlink == 1 else { return }
        _ = unlink(url.path)
    }
}

private actor MediaDownloadCheckpoint: WorkspaceMediaRestoreCheckpoint {
    private let file: MediaRetryFile
    private let drive: WorkspaceMediaDriveFiles
    private let mapping: [String: String]
    private let trial: URL
    private var offset: UInt64

    init(file: MediaRetryFile, drive: WorkspaceMediaDriveFiles, mapping: [String: String], trial: URL) {
        self.file = file
        self.drive = drive
        self.mapping = mapping
        self.trial = trial
        self.offset = file.headerSize
    }

    func candidate(_ id: String, count: Int) async throws -> Data? {
        try Task.checkCancellation()
        try WorkspaceMediaBackupController.requireNoRestoreRequest(in: trial)
        guard let remote = mapping[id] else { throw WorkspaceIssue.invalid }
        try file.handle.seek(toOffset: offset)
        guard let sealed = try file.handle.read(upToCount: count), sealed.count == count else { return nil }
        let digest = SHA256.hash(data: sealed).map { String(format: "%02x", $0) }.joined()
        guard try await drive.confirmsChunk(id: remote, size: count, sha256: digest) else { return nil }
        try WorkspaceMediaBackupController.requireNoRestoreRequest(in: trial)
        offset += UInt64(count)
        return sealed
    }

    func appendAuthenticated(_ sealed: Data) async throws {
        try Task.checkCancellation()
        try WorkspaceMediaBackupController.requireNoRestoreRequest(in: trial)
        try file.handle.seek(toOffset: offset)
        try file.handle.write(contentsOf: sealed)
        try file.handle.synchronize()
        offset += UInt64(sealed.count)
    }
}
