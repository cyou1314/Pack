import Darwin
import Foundation

/// Native operations are capability-scoped. Only this file can mint a scope.
/// Pack's only caller constructs it behind the production gate. The frozen
/// installer proof compiles a separate XCTest with an appended, test-only
/// file companion; that companion is never included in Pack.app.
struct FreefallNativeInstallScope {
    fileprivate let home: URL
    fileprivate let inspectStandardInstall: Bool
    fileprivate let report: (FreefallNativeInstallEvent) -> Void

    fileprivate init(home: URL, inspectStandardInstall: Bool, report: @escaping (FreefallNativeInstallEvent) -> Void) {
        self.home = home
        self.inspectStandardInstall = inspectStandardInstall
        self.report = report
    }

    func allowsPinnedHTTPS(_ requested: FreefallDeploymentPin) -> Bool {
        requested == .auditedRelease && FreefallDeploymentPin.ReleaseGate.supportsThisHost
    }
}

enum FreefallNativeInstallEvent {
    case pinnedDownloadBegan
    case attachReadOnly
    case copyBundleBytes
    case detachOwnedVolume
    case stagedQuarantine(sourceAbsent: Bool, stageInitiallyAbsent: Bool, bytes: Data)
    case readyForUserFirstOpen
}

/// Native driver under review, never constructed from a test or from the
/// current disabled UI. The local-app footprint is only
/// this owner's Applications folder; no global install, helper, or account.
final class FreefallNativeDeployment: FreefallDeploymentIO {
    private static let stagingLeaf = ".Pack-Freefall-Installer-Stage"
    private let pin = FreefallDeploymentPin.auditedRelease
    private let isCancelled: () -> Bool
    private let scope: FreefallNativeInstallScope
    private var home: URL { scope.home }
    private var homeFD: Int32 = -1
    private var appsFD: Int32 = -1
    private var stageFD: Int32 = -1
    private var stage: FreefallDeploymentTransaction.Stage?
    private var stageFolder: URL?
    private var createdApplications = false
    private var promoted = false
    private var downloader: FreefallPinnedDownload?
    private var archive: FileHandle?
    private var archiveIdentity: stat?
    private var mountpointIdentity: stat?
    private var operationState = FreefallDeploymentStageSafety()
    private var attached: String?
    private var copiedSnapshot: FreefallNativeBundleAudit.Snapshot?
    private(set) var cleanupNeedsAttention = false

    convenience init(cancelled: @escaping () -> Bool) throws {
        guard FreefallDeploymentPin.ReleaseGate.isEnabled, FreefallDeploymentPin.ReleaseGate.supportsThisHost
        else { throw FreefallDeploymentError.invalidConsent }
        self.init(scope: .init(home: FileManager.default.homeDirectoryForCurrentUser,
                               inspectStandardInstall: true, report: { _ in }), cancelled: cancelled)
    }

    fileprivate init(scope: FreefallNativeInstallScope, cancelled: @escaping () -> Bool) {
        self.scope = scope
        isCancelled = cancelled
    }

    deinit {
        downloader?.close()
        for fd in [stageFD, appsFD, homeFD] where fd >= 0 { _ = Darwin.close(fd) }
    }

    private var applications: URL { home.appendingPathComponent("Applications", isDirectory: true) }

    func checkDestinationIsAbsent() throws {
        if scope.inspectStandardInstall {
            var system = stat()
            if lstat("/Applications/Freefall.app", &system) == 0 { throw FreefallDeploymentError.targetExists }
            guard errno == ENOENT else { throw FreefallDeploymentError.unsafeStage }
        }
        if homeFD < 0 { homeFD = Darwin.open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
        try requireOwnedDirectory(homeFD, at: home)
        appsFD = openat(homeFD, "Applications", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if appsFD < 0 {
            guard errno == ENOENT else { throw FreefallDeploymentError.unsafeStage }
        } else {
            try requireOwnedDirectory(appsFD, at: applications)
            try requireEmptyDestination()
            try requireNoPendingStage()
        }
    }

    func makePrivateSameVolumeStage() throws -> FreefallDeploymentTransaction.Stage {
        try requireOwnedDirectory(homeFD, at: home)
        if appsFD < 0 {
            guard mkdirat(homeFD, "Applications", 0o700) == 0 else { throw FreefallDeploymentError.unsafeStage }
            createdApplications = true
            appsFD = openat(homeFD, "Applications", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        try requireOwnedDirectory(appsFD, at: applications)
        try requireEmptyDestination()
        let key = UUID()
        let name = Self.stagingLeaf
        let url = applications.appendingPathComponent(name, isDirectory: true)
        // One atomic marker across Pack windows, processes and later launches.
        // An existing leaf (including a symlink) is never adopted or removed.
        guard mkdirat(appsFD, name, 0o700) == 0 else {
            if errno == EEXIST { throw FreefallDeploymentError.previousStageNeedsAttention }
            throw FreefallDeploymentError.unsafeStage
        }
        let descriptor = openat(appsFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            cleanupNeedsAttention = true
            throw FreefallDeploymentError.unsafeStage
        }
        stageFD = descriptor
        stageFolder = url
        let value = FreefallDeploymentTransaction.Stage(
            id: key, privateAndOwned: true, sameVolumeAsUserApplications: true, hasNoLinkedComponents: true
        )
        stage = value
        do {
            _ = try stageURL(value)
            var folder = stat()
            var apps = stat()
            guard fstat(stageFD, &folder) == 0, fstat(appsFD, &apps) == 0,
                  folder.st_dev == apps.st_dev, folder.st_mode & 0o077 == 0
            else { throw FreefallDeploymentError.unsafeStage }
        } catch {
            cleanupOnlyOwnedStage(value)
            throw error
        }
        return value
    }

    func readDownloadHeaders(for requestedPin: FreefallDeploymentPin, in value: FreefallDeploymentTransaction.Stage)
        throws -> FreefallDeploymentHTTPHead {
        _ = try stageURL(value)
        guard requestedPin == pin, downloader == nil, archive == nil else { throw FreefallDeploymentError.badTransport }
        let file = openat(stageFD, "release.dmg", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw FreefallDeploymentError.unsafeStage }
        archive = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var identity = stat()
        guard fstat(file, &identity) == 0, FreefallNativeBundleAudit.kind(identity) == mode_t(S_IFREG) else {
            throw FreefallDeploymentError.unsafeStage
        }
        archiveIdentity = identity
        let download = FreefallPinnedDownload(pin: pin, scope: scope, cancelled: isCancelled)
        downloader = download
        scope.report(.pinnedDownloadBegan)
        return try download.start()
    }

    func nextDownloadBytes(atMost limit: Int, in value: FreefallDeploymentTransaction.Stage) throws -> Data? {
        guard value.id == stage?.id, let downloader else { throw FreefallDeploymentError.badTransport }
        return try downloader.take(atMost: limit)
    }

    func appendToStageArchive(_ data: Data, in value: FreefallDeploymentTransaction.Stage) throws {
        guard value.id == stage?.id, let archive else { throw FreefallDeploymentError.unsafeStage }
        try archive.write(contentsOf: data)
    }

    func closeAndRehashStageArchive(in value: FreefallDeploymentTransaction.Stage) throws -> FreefallDeploymentDigest {
        guard let archive else { throw FreefallDeploymentError.unsafeStage }
        try archive.synchronize()
        try archive.close()
        self.archive = nil
        downloader?.close()
        downloader = nil
        let url = try stageURL(value).appendingPathComponent("release.dmg")
        try FreefallNativeBundleAudit.ensureQuarantineIfAbsent(at: url, source: pin.url)
        return try FreefallNativeBundleAudit.hash(from: url, limit: pin.byteCount, cancelled: isCancelled)
    }

    func attachVerifiedArchiveReadOnly(in value: FreefallDeploymentTransaction.Stage) throws -> FreefallDeploymentTransaction.Mount {
        let root = try stageURL(value)
        guard attached == nil, mkdirat(stageFD, "mounted", 0o700) == 0 else { throw FreefallDeploymentError.unsafeMount }
        var bareMountpoint = stat()
        guard fstatat(stageFD, "mounted", &bareMountpoint, AT_SYMLINK_NOFOLLOW) == 0,
              FreefallNativeBundleAudit.kind(bareMountpoint) == mode_t(S_IFDIR) else {
            throw FreefallDeploymentError.unsafeStage
        }
        mountpointIdentity = bareMountpoint
        let image = root.appendingPathComponent("release.dmg")
        let mountpoint = root.appendingPathComponent("mounted", isDirectory: true)
        // Reopen/rehash the exact staged file once more immediately before the
        // native handoff. Never mount a temp URL supplied by the downloader.
        guard try FreefallNativeBundleAudit.hash(from: image, limit: pin.byteCount, cancelled: isCancelled)
            == FreefallDeploymentDigest(bytes: pin.byteCount, hex: pin.sha256) else { throw FreefallDeploymentError.assetMismatch }
        try operationState.begin(.attach)
        let bytes = try runTool(FreefallDeploymentMacPrimitives.hdiutil,
                                FreefallDeploymentMacPrimitives.readOnlyAttachArguments(archive: image, mountpoint: mountpoint),
                                timeout: 60, checkCancellation: true)
        guard let plist = try PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else { throw FreefallDeploymentError.unsafeMount }
        let mounted = entities.filter { $0["mount-point"] != nil }
        guard mounted.count == 1, mounted[0]["mount-point"] as? String == mountpoint.path,
              let device = mounted[0]["dev-entry"] as? String, Self.isDiskDevice(device),
              let activeDisk = diskMountedExactly(at: mountpoint), activeDisk.device == device,
              activeDisk.flags & UInt32(MNT_RDONLY) != 0, activeDisk.flags & UInt32(MNT_LOCAL) != 0
        else { throw FreefallDeploymentError.unsafeMount }
        attached = device
        try operationState.resolveAfterPositiveEvidence(.attach)
        return .init(stageID: value.id, readOnly: true, isolatedMountpoint: true, ownedVolumeCount: 1)
    }

    func copyOnlyFreefallBundle(from mount: FreefallDeploymentTransaction.Mount,
                                to value: FreefallDeploymentTransaction.Stage) throws -> FreefallDeploymentTransaction.Bundle {
        let root = try stageURL(value)
        let mountpoint = root.appendingPathComponent("mounted", isDirectory: true)
        guard mount.stageID == value.id, let attached,
              let active = diskMountedExactly(at: mountpoint), active.device == attached,
              active.flags & UInt32(MNT_RDONLY) != 0 else { throw FreefallDeploymentError.unsafeMount }
        let source = mountpoint.appendingPathComponent(FreefallDeploymentPin.bundleName, isDirectory: true)
        let destination = root.appendingPathComponent(FreefallDeploymentPin.bundleName, isDirectory: true)
        try verifyMetadata(root: mountpoint, app: source)
        let original = try FreefallNativeBundleAudit.snapshot(at: source, cancelled: isCancelled)
        try ensureSignatureFiles(in: original)
        var occupied = stat()
        guard lstat(destination.path, &occupied) != 0, errno == ENOENT,
              diskMountedExactly(at: mountpoint)?.device == attached else { throw FreefallDeploymentError.unsafeStage }
        try operationState.begin(.copy)
        _ = try runTool("/usr/bin/ditto", ["--rsrc", "--extattr", "--qtn", source.path, destination.path],
                        timeout: 75, checkCancellation: true)
        try verifyMetadata(root: root, app: destination)
        let previouslyUnmarked = try FreefallNativeBundleAudit.quarantineMark(at: destination) == nil
        try FreefallNativeBundleAudit.ensureQuarantineIfAbsent(at: destination, source: pin.url)
        let staged = try FreefallNativeBundleAudit.snapshot(at: destination, cancelled: isCancelled)
        guard staged.entries == original.entries, let quarantineBytes = staged.quarantine[""],
              original.quarantine.allSatisfy({ staged.quarantine[$0.key] == $0.value }),
              let stillMounted = diskMountedExactly(at: mountpoint), stillMounted.device == attached,
              stillMounted.flags & UInt32(MNT_RDONLY) != 0
        else { throw FreefallDeploymentError.invalidBundle }
        copiedSnapshot = staged
        try operationState.resolveAfterPositiveEvidence(.copy)
        scope.report(.stagedQuarantine(sourceAbsent: original.quarantine[""] == nil,
                                       stageInitiallyAbsent: previouslyUnmarked, bytes: quarantineBytes))
        return evidence()
    }

    func detachOnlyOwnedVolume(_ mount: FreefallDeploymentTransaction.Mount) throws {
        guard let stage, mount.stageID == stage.id, let device = attached else {
            throw FreefallDeploymentError.unsafeMount
        }
        let point = try stageURL(stage).appendingPathComponent("mounted", isDirectory: true)
        try detach(device, at: point)
    }

    func commitOnlyIfAbsent(in value: FreefallDeploymentTransaction.Stage) throws {
        let root = try stageURL(value)
        guard attached == nil, let copiedSnapshot,
              try FreefallNativeBundleAudit.snapshot(
                at: root.appendingPathComponent(FreefallDeploymentPin.bundleName, isDirectory: true),
                cancelled: isCancelled
              ) == copiedSnapshot else { throw FreefallDeploymentError.unsafeStage }
        if isCancelled() { throw FreefallDeploymentError.cancelled }
        try requireEmptyDestination()
        // Matching file descriptors exclude directory/symlink replacement
        // and the kernel rename will not replace a concurrent final entry.
        try operationState.begin(.postCommitVerification)
        do {
            try FreefallDeploymentMacPrimitives.promoteFreefallBundleExclusively(stageFD: stageFD, applicationsFD: appsFD)
        } catch FreefallDeploymentError.targetExists {
            // A kernel no-replace refusal is positive evidence that this
            // promotion did not touch the existing destination.
            try operationState.resolveAfterPositiveEvidence(.postCommitVerification)
            throw FreefallDeploymentError.targetExists
        }
        // No cleanup permission yet, even across a successful rename. The
        // fixed stage remains the durable gate until full postcheck succeeds.
        promoted = true
    }

    func verifyCommittedBundle() throws -> FreefallDeploymentTransaction.Bundle {
        try requireOwnedDirectory(appsFD, at: applications)
        let app = applications.appendingPathComponent(FreefallDeploymentPin.bundleName, isDirectory: true)
        try verifyMetadata(root: applications, app: app)
        guard let copiedSnapshot,
              try FreefallNativeBundleAudit.snapshot(at: app, cancelled: { false }) == copiedSnapshot
        else { throw FreefallDeploymentError.invalidBundle }
        try operationState.resolveAfterPositiveEvidence(.postCommitVerification)
        return evidence()
    }

    func cleanupOnlyOwnedStage(_ value: FreefallDeploymentTransaction.Stage) {
        downloader?.close()
        downloader = nil
        try? archive?.close()
        archive = nil
        do {
            let root = try stageURL(value)
            let point = root.appendingPathComponent("mounted", isDirectory: true)
            // A cancelled/failed native invocation can still have outstanding
            // work in DiskImages. Absence in one mount-table read is not proof.
            guard operationState.mayCleanupKnownLeaves else { throw FreefallDeploymentError.cleanupBeforeCommit }
            if let device = attached {
                try detach(device, at: point)
            }
            guard !hasMount(atOrBelow: root) else { throw FreefallDeploymentError.unsafeMount }
            // No recursive deletion at all in this installer. If a staged app
            // or any unforeseen entry remains, preserve the whole private
            // directory so retries remain blocked until separately reviewed.
            let observed = Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
            guard operationState.mayRemoveOnlyKnownLeaves(observed) else {
                throw FreefallDeploymentError.previousStageNeedsAttention
            }
            if observed.contains("release.dmg") {
                try requireOwnedStageEntry("release.dmg", expected: archiveIdentity, kind: mode_t(S_IFREG))
            }
            if observed.contains("mounted") {
                try requireOwnedStageEntry("mounted", expected: mountpointIdentity, kind: mode_t(S_IFDIR))
            }
            if observed.contains("release.dmg"), unlinkat(stageFD, "release.dmg", 0) != 0 {
                throw FreefallDeploymentError.cleanupBeforeCommit
            }
            if observed.contains("mounted"), unlinkat(stageFD, "mounted", AT_REMOVEDIR) != 0 {
                throw FreefallDeploymentError.cleanupBeforeCommit
            }
            _ = try stageURL(value)
            guard unlinkat(appsFD, Self.stagingLeaf, AT_REMOVEDIR) == 0 else {
                throw FreefallDeploymentError.cleanupBeforeCommit
            }
            self.stage = nil
            stageFolder = nil
            if stageFD >= 0 { _ = Darwin.close(stageFD); stageFD = -1 }
            try removeNewEmptyApplicationsIfSafe()
            if promoted { scope.report(.readyForUserFirstOpen) }
        } catch {
            cleanupNeedsAttention = true
        }
    }

    func tidyAfterEarlyFailure() {
        guard stage == nil else { return }
        do { try removeNewEmptyApplicationsIfSafe() }
        catch { cleanupNeedsAttention = true }
    }

    private func removeNewEmptyApplicationsIfSafe() throws {
        guard createdApplications, !promoted else { return }
        try requireOwnedDirectory(appsFD, at: applications)
        // Rmdir semantics preserve a folder containing anyone else's
        // now-added file instead of recursively deleting it.
        if unlinkat(homeFD, "Applications", AT_REMOVEDIR) != 0, errno != ENOTEMPTY {
            throw FreefallDeploymentError.unsafeStage
        }
        createdApplications = false
    }

    private func evidence() -> FreefallDeploymentTransaction.Bundle {
        .init(relativeName: FreefallDeploymentPin.bundleName, identifier: "ai.freefall.app",
              version: pin.version, build: "1", executableName: "Freefall", architectures: ["arm64"],
              containedPathsOnly: true, quarantinePreservedOrStrengthened: true, pristineSignatureFiles: true)
    }

    private func verifyMetadata(root: URL, app: URL) throws {
        guard OfficialFreefallInstallation.inspect(applicationRoots: [root]) == .matchesReviewedMetadata,
              FreefallNativeBundleAudit.isThinARM64Executable(at: app.appendingPathComponent("Contents/MacOS/Freefall"))
        else { throw FreefallDeploymentError.invalidBundle }
    }

    private func ensureSignatureFiles(in snapshot: FreefallNativeBundleAudit.Snapshot) throws {
        guard let entry = snapshot.entries["Contents/_CodeSignature/CodeResources"], case .regular = entry
        else { throw FreefallDeploymentError.invalidBundle }
    }

    private func requireNoPendingStage() throws {
        var info = stat()
        if fstatat(appsFD, Self.stagingLeaf, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            throw FreefallDeploymentError.previousStageNeedsAttention
        }
        guard errno == ENOENT else { throw FreefallDeploymentError.unsafeStage }
    }

    private func requireOwnedStageEntry(_ name: String, expected: stat?, kind: mode_t) throws {
        var info = stat()
        guard let expected, fstatat(stageFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              FreefallNativeBundleAudit.kind(info) == kind, FreefallNativeBundleAudit.sameInode(info, expected),
              info.st_uid == getuid() else { throw FreefallDeploymentError.cleanupBeforeCommit }
    }

    private func requireEmptyDestination() throws {
        var info = stat()
        if fstatat(appsFD, FreefallDeploymentPin.bundleName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            throw FreefallDeploymentError.targetExists
        }
        guard errno == ENOENT else { throw FreefallDeploymentError.unsafeStage }
    }

    private func stageURL(_ expected: FreefallDeploymentTransaction.Stage) throws -> URL {
        guard expected.id == stage?.id, let stageFolder else { throw FreefallDeploymentError.unsafeStage }
        try requireOwnedDirectory(appsFD, at: applications)
        try requireOwnedDirectory(stageFD, at: stageFolder)
        return stageFolder
    }

    private func requireOwnedDirectory(_ descriptor: Int32, at path: URL) throws {
        var openInfo = stat(), pathInfo = stat(), volume = statfs()
        guard descriptor >= 0, fstat(descriptor, &openInfo) == 0, lstat(path.path, &pathInfo) == 0,
              FreefallNativeBundleAudit.kind(openInfo) == mode_t(S_IFDIR),
              FreefallNativeBundleAudit.kind(pathInfo) == mode_t(S_IFDIR),
              FreefallNativeBundleAudit.sameInode(openInfo, pathInfo), openInfo.st_uid == getuid(),
              openInfo.st_mode & 0o022 == 0, openInfo.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0
        else { throw FreefallDeploymentError.unsafeStage }
    }

    private static func isDiskDevice(_ value: String) -> Bool {
        value.range(of: #"^/dev/disk[0-9]{1,5}(s[0-9]{1,5})?$"#, options: .regularExpression) != nil
    }

    private func diskMountedExactly(at point: URL) -> (device: String, flags: UInt32)? {
        var info = statfs()
        guard statfs(point.path, &info) == 0 else { return nil }
        let mountPath = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let device = withUnsafeBytes(of: info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard mountPath == point.path, Self.isDiskDevice(device) else { return nil }
        return (device, info.f_flags)
    }

    private func hasMount(atOrBelow root: URL) -> Bool {
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&entries, Int32(MNT_NOWAIT))
        guard count > 0, let entries else { return true }
        let rootPath = root.path
        for i in 0..<Int(count) {
            let name = withUnsafeBytes(of: entries[i].f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            if name == rootPath || name.hasPrefix(rootPath + "/") { return true }
        }
        return false
    }

    private func detach(_ device: String, at point: URL) throws {
        guard Self.isDiskDevice(device), diskMountedExactly(at: point)?.device == device else {
            throw FreefallDeploymentError.unsafeMount
        }
        // No force flag. A busy volume is reported, not forcibly detached.
        try operationState.begin(.detach)
        _ = try runTool(FreefallDeploymentMacPrimitives.hdiutil, ["detach", point.path],
                        timeout: 25, checkCancellation: false)
        guard let stageFolder, !hasMount(atOrBelow: stageFolder) else { throw FreefallDeploymentError.unsafeMount }
        attached = nil
        try operationState.resolveAfterPositiveEvidence(.detach)
    }

    private func runTool(_ executable: String, _ args: [String], timeout: Double, checkCancellation: Bool) throws -> Data {
        guard !checkCancellation || !isCancelled() else { throw FreefallDeploymentError.cancelled }
        guard let stage, checkCancellation || operationState.pending == .detach else { throw FreefallDeploymentError.unsafeStage }
        let root = try stageURL(stage)
        let point = root.appendingPathComponent("mounted", isDirectory: true)
        let image = root.appendingPathComponent("release.dmg")
        let source = point.appendingPathComponent(FreefallDeploymentPin.bundleName, isDirectory: true)
        let target = root.appendingPathComponent(FreefallDeploymentPin.bundleName, isDirectory: true)
        let event: FreefallNativeInstallEvent
        switch operationState.pending {
        case .attach:
            guard executable == FreefallDeploymentMacPrimitives.hdiutil,
                  args == FreefallDeploymentMacPrimitives.readOnlyAttachArguments(archive: image, mountpoint: point)
            else { throw FreefallDeploymentError.unsafeMount }
            event = .attachReadOnly
        case .copy:
            guard executable == "/usr/bin/ditto", args == ["--rsrc", "--extattr", "--qtn", source.path, target.path] else {
                throw FreefallDeploymentError.unsafeMount
            }
            event = .copyBundleBytes
        case .detach:
            guard executable == FreefallDeploymentMacPrimitives.hdiutil, args == ["detach", point.path], attached != nil else {
                throw FreefallDeploymentError.unsafeMount
            }
            event = .detachOwnedVolume
        case .none, .postCommitVerification:
            throw FreefallDeploymentError.unsafeMount
        }
        scope.report(event)
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "HOME": "/var/empty"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        try? output.fileHandleForWriting.close()
        func stopOwnedSubprocess() {
            guard process.isRunning else { return }
            process.terminate()
            let softLimit = DispatchTime.now() + 0.25
            while process.isRunning && DispatchTime.now() < softLimit { Thread.sleep(forTimeInterval: 0.025) }
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            let hardLimit = DispatchTime.now() + 0.25
            while process.isRunning && DispatchTime.now() < hardLimit { Thread.sleep(forTimeInterval: 0.025) }
            if !process.isRunning { process.waitUntilExit() }
            // Direct process exit does not establish what a native service
            // completed; this call must not resolve the operation state.
        }
        let fd = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            stopOwnedSubprocess()
            throw FreefallDeploymentError.unsafeMount
        }
        let deadline = DispatchTime.now() + timeout
        let maximum = 256 * 1024
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var eof = false
        while !eof || process.isRunning {
            if checkCancellation && isCancelled() {
                stopOwnedSubprocess()
                throw FreefallDeploymentError.cancelled
            }
            if DispatchTime.now() >= deadline {
                stopOwnedSubprocess()
                throw FreefallDeploymentError.unsafeMount
            }
            if !eof {
                let limit = min(16_384, maximum + 1 - bytes.count)
                let n = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, limit) }
                if n > 0 {
                    guard n <= maximum - bytes.count else {
                        stopOwnedSubprocess()
                        throw FreefallDeploymentError.unsafeMount
                    }
                    bytes.append(contentsOf: buffer.prefix(n))
                    continue
                }
                if n == 0 { eof = true }
                if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                    stopOwnedSubprocess()
                    throw FreefallDeploymentError.unsafeMount
                }
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw FreefallDeploymentError.unsafeMount }
        return bytes
    }
}
