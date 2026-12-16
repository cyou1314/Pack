import Darwin
import Foundation

/// Adapter contract. The native driver is compiled but impossible to activate
/// while the source-controlled Freefall release gate is closed.
protocol FreefallDeploymentIO {
    func checkDestinationIsAbsent() throws
    func makePrivateSameVolumeStage() throws -> FreefallDeploymentTransaction.Stage
    func readDownloadHeaders(for pin: FreefallDeploymentPin, in stage: FreefallDeploymentTransaction.Stage)
        throws -> FreefallDeploymentHTTPHead
    func nextDownloadBytes(atMost limit: Int, in stage: FreefallDeploymentTransaction.Stage) throws -> Data?
    func appendToStageArchive(_ data: Data, in stage: FreefallDeploymentTransaction.Stage) throws
    func closeAndRehashStageArchive(in stage: FreefallDeploymentTransaction.Stage) throws -> FreefallDeploymentDigest
    func attachVerifiedArchiveReadOnly(in stage: FreefallDeploymentTransaction.Stage) throws -> FreefallDeploymentTransaction.Mount
    func copyOnlyFreefallBundle(from mount: FreefallDeploymentTransaction.Mount, to stage: FreefallDeploymentTransaction.Stage)
        throws -> FreefallDeploymentTransaction.Bundle
    func detachOnlyOwnedVolume(_ mount: FreefallDeploymentTransaction.Mount) throws
    func commitOnlyIfAbsent(in stage: FreefallDeploymentTransaction.Stage) throws
    func verifyCommittedBundle() throws -> FreefallDeploymentTransaction.Bundle
    /// Idempotent. Only the transaction's owned staging data and mounts; never
    /// remove /Applications, an existing user app, or the final installed app.
    func cleanupOnlyOwnedStage(_ stage: FreefallDeploymentTransaction.Stage)
}

struct FreefallDeploymentTransaction {
    struct ExplicitConfirmation {
        let version: String
        let destination: String
        let appWillNotOpen: Bool
    }

    struct Stage {
        let id: UUID
        let privateAndOwned: Bool
        let sameVolumeAsUserApplications: Bool
        let hasNoLinkedComponents: Bool
    }

    struct Mount {
        let stageID: UUID
        let readOnly: Bool
        let isolatedMountpoint: Bool
        let ownedVolumeCount: Int
    }

    struct Bundle {
        let relativeName: String
        let identifier: String
        let version: String
        let build: String
        let executableName: String
        let architectures: Set<String>
        let containedPathsOnly: Bool
        let quarantinePreservedOrStrengthened: Bool
        let pristineSignatureFiles: Bool

        func verify(_ pin: FreefallDeploymentPin) throws {
            guard relativeName == FreefallDeploymentPin.bundleName, identifier == "ai.freefall.app",
                  version == pin.version, build == "1", executableName == "Freefall",
                  architectures.contains("arm64"), containedPathsOnly,
                  quarantinePreservedOrStrengthened, pristineSignatureFiles
            else { throw FreefallDeploymentError.invalidBundle }
        }
    }

    // Fixture tests inject their own I/O. The real service and driver each
    // enforce the independently held source-controlled release gate.
    static func run(confirmed: ExplicitConfirmation, pin: FreefallDeploymentPin,
                    io: any FreefallDeploymentIO, isCancelled: () -> Bool = { false }) throws {
        func checkCancellation() throws {
            if isCancelled() { throw FreefallDeploymentError.cancelled }
        }

        guard confirmed.version == pin.version, confirmed.destination == FreefallDeploymentPin.destinationLabel,
              confirmed.appWillNotOpen else { throw FreefallDeploymentError.invalidConsent }
        try checkCancellation()
        try io.checkDestinationIsAbsent() // Before any download.
        let stage = try io.makePrivateSameVolumeStage()
        defer { io.cleanupOnlyOwnedStage(stage) }
        guard stage.privateAndOwned, stage.sameVolumeAsUserApplications, stage.hasNoLinkedComponents
        else { throw FreefallDeploymentError.unsafeStage }

        try checkCancellation()
        let head = try io.readDownloadHeaders(for: pin, in: stage)
        try head.verify(pin)
        var meter = FreefallDeploymentMeter(maximum: pin.byteCount)
        while true {
            try checkCancellation()
            let limit = meter.maxNextReadWithSentinel
            guard let data = try io.nextDownloadBytes(atMost: limit, in: stage) else { break }
            guard !data.isEmpty, data.count <= limit else { throw FreefallDeploymentError.badTransport }
            try meter.add(data) // Refuse an excess byte before writing it.
            try io.appendToStageArchive(data, in: stage)
        }
        let expected = FreefallDeploymentDigest(bytes: pin.byteCount, hex: pin.sha256)
        guard meter.finish() == expected else { throw FreefallDeploymentError.assetMismatch }
        guard try io.closeAndRehashStageArchive(in: stage) == expected else { throw FreefallDeploymentError.assetMismatch }

        try checkCancellation()
        let mount = try io.attachVerifiedArchiveReadOnly(in: stage)
        guard mount.stageID == stage.id, mount.readOnly, mount.isolatedMountpoint, mount.ownedVolumeCount == 1
        else { throw FreefallDeploymentError.unsafeMount }
        try checkCancellation()
        let bundle = try io.copyOnlyFreefallBundle(from: mount, to: stage)
        try bundle.verify(pin)
        do {
            try io.detachOnlyOwnedVolume(mount)
        } catch {
            throw FreefallDeploymentError.cleanupBeforeCommit
        }

        try checkCancellation()
        // No cancellation point after promotion begins; report the observed
        // result, never roll back a final path that may now belong to the user.
        try io.commitOnlyIfAbsent(in: stage)
        do {
            try io.verifyCommittedBundle().verify(pin)
        } catch {
            throw FreefallDeploymentError.committedButUnverified
        }
    }
}

/// Pure argv plan for the dormant native adapter. No shell. Only the adapter's
/// owned stage URLs may be passed after descriptor/volume checks; its native
/// result must independently prove the expected mount.
enum FreefallDeploymentMacPrimitives {
    static let hdiutil = "/usr/bin/hdiutil"

    static func readOnlyAttachArguments(archive: URL, mountpoint: URL) -> [String] {
        ["attach", "-readonly", "-nobrowse", "-noautoopen", "-plist",
         "-mountpoint", mountpoint.path, archive.path]
    }

    /// POSIX no-replace promotion relative to already-open, same-volume
    /// directories. Never copy sequentially into the final bundle, or unlink
    /// an old app. The real adapter must check the directory handles and staged
    /// bundle identity before calling this.
    static func promoteFreefallBundleExclusively(stageFD: Int32, applicationsFD: Int32) throws {
        let name = FreefallDeploymentPin.bundleName
        let result = name.withCString { basename in
            renameatx_np(stageFD, basename, applicationsFD, basename, UInt32(RENAME_EXCL))
        }
        if result != 0 {
            if errno == EEXIST || errno == ENOTEMPTY { throw FreefallDeploymentError.targetExists }
            throw FreefallDeploymentError.unsafeStage
        }
    }
}

/// An attempted native command stays unresolved until the operation's positive
/// evidence is checked. A thrown process result or cancellation cannot clear
/// it; cleanup must leave the private on-disk marker alone in that case.
struct FreefallDeploymentStageSafety {
    enum Operation: Equatable { case attach, copy, detach, postCommitVerification }
    private(set) var pending: Operation?
    var mayCleanupKnownLeaves: Bool { pending == nil }

    func mayRemoveOnlyKnownLeaves(_ observedNames: Set<String>) -> Bool {
        mayCleanupKnownLeaves && observedNames.isSubset(of: ["release.dmg", "mounted"])
    }

    mutating func begin(_ operation: Operation) throws {
        guard pending == nil else { throw FreefallDeploymentError.cleanupBeforeCommit }
        pending = operation
    }

    mutating func resolveAfterPositiveEvidence(_ operation: Operation) throws {
        guard pending == operation else { throw FreefallDeploymentError.cleanupBeforeCommit }
        pending = nil
    }
}
