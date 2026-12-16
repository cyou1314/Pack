import Darwin
import Dispatch
import Foundation
import XCTest
@testable import PackApp

final class OfficialFreefallDeploymentTests: XCTestCase {
    private typealias Tx = FreefallDeploymentTransaction
    private typealias Err = FreefallDeploymentError
    private let real = FreefallDeploymentPin.auditedRelease

    private static let bytes = Data("abc".utf8)
    private static let pin = FreefallDeploymentPin(
        version: "0.2.0", url: FreefallDeploymentPin.auditedRelease.url, byteCount: 3,
        sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )
    private let confirmation = Tx.ExplicitConfirmation(
        version: "0.2.0", destination: FreefallDeploymentPin.destinationLabel, appWillNotOpen: true
    )
    private static let safeCDN = URL(
        string: "https://release-assets.githubusercontent.com/github-production-release-asset-2e65be/1497050842/91f7cf17-af20-4fe8-b485-2d59d2c610ab?fixture=1"
    )!

    private static func headers(final: URL = safeCDN, via: Int = 302, size: Int? = 3,
                                status: Int = 200, encoding: String? = nil, partial: Bool = false,
                                mime: String? = "application/x-apple-diskimage") -> FreefallDeploymentHTTPHead {
        .init(requested: pin.url, finalURL: final, redirects: [.init(from: pin.url, to: final, status: via)],
              status: status, length: size, mime: mime, encoding: encoding, bodyIsPartial: partial)
    }

    private final class FixtureIO: FreefallDeploymentIO {
        var calls: [String] = []
        var chunks = [Data("ab".utf8), Data("c".utf8)]
        var staged = Data()
        let key = UUID()
        var head = OfficialFreefallDeploymentTests.headers()
        var preexisting = false
        var suitableStage = true
        var suitableMount = true
        var scopedPaths = true
        var quarantined = true
        var signatureContentUnchanged = true
        var arch = "arm64"
        var detachFails = false
        var raceAtPromotion = false
        var postCheckFails = false
        var rehashMismatch = false

        func checkDestinationIsAbsent() throws {
            calls.append("preflight")
            if preexisting { throw Err.targetExists }
        }
        func makePrivateSameVolumeStage() throws -> Tx.Stage {
            calls.append("create stage")
            return .init(id: key, privateAndOwned: suitableStage, sameVolumeAsUserApplications: true,
                         hasNoLinkedComponents: true)
        }
        func readDownloadHeaders(for pin: FreefallDeploymentPin, in stage: Tx.Stage) throws -> FreefallDeploymentHTTPHead {
            calls.append("headers")
            return head
        }
        func nextDownloadBytes(atMost limit: Int, in stage: Tx.Stage) throws -> Data? {
            calls.append("read")
            guard !chunks.isEmpty else { return nil }
            return chunks.removeFirst()
        }
        func appendToStageArchive(_ chunk: Data, in stage: Tx.Stage) throws {
            calls.append("write stage")
            staged.append(chunk)
        }
        func closeAndRehashStageArchive(in stage: Tx.Stage) throws -> FreefallDeploymentDigest {
            calls.append("rehash")
            return .init(bytes: staged.count, hex: rehashMismatch ? "bogus" : OfficialFreefallDeploymentTests.pin.sha256)
        }
        func attachVerifiedArchiveReadOnly(in stage: Tx.Stage) throws -> Tx.Mount {
            calls.append("mount read only")
            return .init(stageID: key, readOnly: suitableMount, isolatedMountpoint: true, ownedVolumeCount: 1)
        }
        func copyOnlyFreefallBundle(from mount: Tx.Mount, to stage: Tx.Stage) throws -> Tx.Bundle {
            calls.append("copy one")
            return bundle()
        }
        func detachOnlyOwnedVolume(_ mount: Tx.Mount) throws {
            calls.append("detach")
            if detachFails { throw Err.unsafeMount }
        }
        func commitOnlyIfAbsent(in stage: Tx.Stage) throws {
            calls.append("commit exclusively")
            if raceAtPromotion { throw Err.targetExists }
        }
        func verifyCommittedBundle() throws -> Tx.Bundle {
            calls.append("postcheck")
            if postCheckFails { throw Err.invalidBundle }
            return bundle()
        }
        func cleanupOnlyOwnedStage(_ stage: Tx.Stage) { calls.append("cleanup stage only") }

        private func bundle() -> Tx.Bundle {
            .init(relativeName: "Freefall.app", identifier: "ai.freefall.app", version: "0.2.0", build: "1",
                  executableName: "Freefall", architectures: [arch], containedPathsOnly: scopedPaths,
                  quarantinePreservedOrStrengthened: quarantined, pristineSignatureFiles: signatureContentUnchanged)
        }
    }

    private func run(_ io: FixtureIO, isCancelled: () -> Bool = { false }) throws {
        try Tx.run(confirmed: confirmation, pin: Self.pin, io: io, isCancelled: isCancelled)
    }

    func testProductionGateIsClosedAndRealServiceCannotStart() {
        XCTAssertFalse(FreefallDeploymentPin.ReleaseGate.isEnabled)
        XCTAssertEqual(real.byteCount, 151_004_886)
        XCTAssertEqual(real.sha256, "f0b67141e14a2848ac3d886cc4d5a43937eef42269bdf50be07e1dd6ce6d0eb2")
        guard case .waitingForNativeAcceptance = FreefallDeploymentService.afterExplicitClick(
            cancellation: FreefallDeploymentCancellation()
        ) else { return XCTFail("A real driver must not be created without native acceptance") }
    }

    func testSyntheticFullInstallOrderAndOnlyChosenPath() throws {
        let io = FixtureIO()
        try run(io)
        XCTAssertEqual(io.staged, Self.bytes)
        XCTAssertEqual(io.calls, ["preflight", "create stage", "headers", "read", "write stage", "read", "write stage", "read",
                                  "rehash", "mount read only", "copy one", "detach", "commit exclusively", "postcheck", "cleanup stage only"])
        let archive = URL(fileURLWithPath: "/synthetic/stage/release.dmg")
        let mounted = URL(fileURLWithPath: "/synthetic/stage/mounted")
        XCTAssertEqual(FreefallDeploymentMacPrimitives.readOnlyAttachArguments(archive: archive, mountpoint: mounted),
                       ["attach", "-readonly", "-nobrowse", "-noautoopen", "-plist", "-mountpoint",
                        "/synthetic/stage/mounted", "/synthetic/stage/release.dmg"])
    }

    func testConsentCancellationAndExistingDestinationDoNotBeginDownload() {
        let io = FixtureIO()
        XCTAssertThrowsError(try Tx.run(confirmed: .init(version: "0.2.0", destination: "/Applications/Freefall.app",
                                                        appWillNotOpen: false), pin: Self.pin, io: io))
        XCTAssertEqual(io.calls, [])
        XCTAssertThrowsError(try run(io, isCancelled: { true })) { XCTAssertEqual($0 as? Err, .cancelled) }
        XCTAssertEqual(io.calls, [])
        io.preexisting = true
        XCTAssertThrowsError(try run(io)) { XCTAssertEqual($0 as? Err, .targetExists) }
        XCTAssertEqual(io.calls, ["preflight"])
    }

    func testInvalidTransportStopsBeforeReadingBody() {
        let invalid = [
            Self.headers(final: URL(string: "https://release-assets.githubusercontent.com.example.invalid/foo")!),
            Self.headers(final: URL(string: "http://release-assets.githubusercontent.com/foo")!),
            Self.headers(final: URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset-2e65be/123/91f7cf17-af20-4fe8-b485-2d59d2c610ab?f=1")!),
            Self.headers(via: 307), Self.headers(size: nil), Self.headers(size: 4), Self.headers(status: 206),
            Self.headers(encoding: "gzip"), Self.headers(partial: true), Self.headers(mime: "text/html"),
            FreefallDeploymentHTTPHead(requested: Self.pin.url, finalURL: Self.safeCDN,
                redirects: [.init(from: Self.pin.url, to: Self.safeCDN, status: 302),
                            .init(from: Self.safeCDN, to: Self.safeCDN, status: 302)],
                status: 200, length: 3, mime: "application/x-apple-diskimage", encoding: nil, bodyIsPartial: false)
        ]
        for head in invalid {
            let io = FixtureIO()
            io.head = head
            XCTAssertThrowsError(try run(io)) { XCTAssertEqual($0 as? Err, .badTransport) }
            XCTAssertEqual(io.calls, ["preflight", "create stage", "headers", "cleanup stage only"])
            XCTAssertTrue(io.staged.isEmpty)
        }
    }

    func testShortWrongAndUnreadbackArchivesNeverMount() {
        for bad in [Data("a".utf8), Data("bad".utf8), Data("abcd".utf8)] {
            let io = FixtureIO()
            io.chunks = [bad]
            XCTAssertThrowsError(try run(io))
            XCTAssertFalse(io.calls.contains("mount read only"))
            XCTAssertEqual(io.calls.last, "cleanup stage only")
            if bad.count > Self.pin.byteCount { XCTAssertTrue(io.staged.isEmpty) }
        }
        let io = FixtureIO()
        io.rehashMismatch = true
        XCTAssertThrowsError(try run(io)) { XCTAssertEqual($0 as? Err, .assetMismatch) }
        XCTAssertFalse(io.calls.contains("mount read only"))
    }

    func testInvalidStageMountBundleAndDetachNeverCommit() {
        let mutations: [(FixtureIO) -> Void] = [
            { $0.suitableStage = false }, { $0.suitableMount = false }, { $0.arch = "x86_64" },
            { $0.quarantined = false }, { $0.scopedPaths = false }, { $0.signatureContentUnchanged = false },
            { $0.detachFails = true }
        ]
        for configure in mutations {
            let io = FixtureIO()
            configure(io)
            XCTAssertThrowsError(try run(io))
            XCTAssertFalse(io.calls.contains("commit exclusively"))
            XCTAssertEqual(io.calls.last, "cleanup stage only")
        }
    }

    func testCancelBeforeCommitAndConcurrentDestinationUseSafeCleanup() {
        let io = FixtureIO()
        XCTAssertThrowsError(try run(io, isCancelled: { io.calls.contains("detach") })) {
            XCTAssertEqual($0 as? Err, .cancelled)
        }
        XCTAssertFalse(io.calls.contains("commit exclusively"))
        XCTAssertEqual(io.calls.last, "cleanup stage only")
        let race = FixtureIO()
        race.raceAtPromotion = true
        XCTAssertThrowsError(try run(race)) { XCTAssertEqual($0 as? Err, .targetExists) }
        XCTAssertEqual(Array(race.calls.suffix(2)), ["commit exclusively", "cleanup stage only"])
    }

    func testUncertainPostcheckNeverRollsBackFinalPath() {
        let io = FixtureIO()
        io.postCheckFails = true
        XCTAssertThrowsError(try run(io)) { XCTAssertEqual($0 as? Err, .committedButUnverified) }
        XCTAssertEqual(Array(io.calls.suffix(3)), ["commit exclusively", "postcheck", "cleanup stage only"])
    }

    func testAtomicPromotionNeverOverwritesSyntheticApp() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("PackDeployScope-" + UUID().uuidString)
        let stage = sandbox.appendingPathComponent("stage", isDirectory: true)
        let apps = sandbox.appendingPathComponent("apps", isDirectory: true)
        let source = stage.appendingPathComponent("Freefall.app", isDirectory: true)
        let prior = apps.appendingPathComponent("Freefall.app", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }
        try fm.createDirectory(at: prior, withIntermediateDirectories: true)
        try Data("new synthetic bytes".utf8).write(to: source.appendingPathComponent("marker.txt"))
        try Data("old synthetic bytes".utf8).write(to: prior.appendingPathComponent("marker.txt"))
        let s = open(stage.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let a = open(apps.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard a >= 0, s >= 0 else {
            if a >= 0 { _ = close(a) }; if s >= 0 { _ = close(s) }
            return XCTFail("Could not open synthetic stage")
        }
        defer { _ = close(a); _ = close(s) }
        XCTAssertThrowsError(try FreefallDeploymentMacPrimitives.promoteFreefallBundleExclusively(stageFD: s, applicationsFD: a)) {
            XCTAssertEqual($0 as? Err, .targetExists)
        }
        XCTAssertEqual(try Data(contentsOf: prior.appendingPathComponent("marker.txt")), Data("old synthetic bytes".utf8))
        try fm.removeItem(at: prior)
        try FreefallDeploymentMacPrimitives.promoteFreefallBundleExclusively(stageFD: s, applicationsFD: a)
        XCTAssertEqual(try Data(contentsOf: prior.appendingPathComponent("marker.txt")), Data("new synthetic bytes".utf8))
        XCTAssertFalse(fm.fileExists(atPath: source.path))
    }

    func testUncertainAttachCopyOrDetachRetainsTheStageWithoutRetrying() throws {
        for command: FreefallDeploymentStageSafety.Operation in [.attach, .copy, .detach] {
            var safety = FreefallDeploymentStageSafety()
            XCTAssertTrue(safety.mayRemoveOnlyKnownLeaves(["release.dmg", "mounted"]))
            try safety.begin(command)
            // Cancellation/process timeout leaves this unresolved. A stale
            // or different acknowledgement cannot clear the barrier.
            XCTAssertFalse(safety.mayRemoveOnlyKnownLeaves(["release.dmg", "mounted"]))
            let wrong: FreefallDeploymentStageSafety.Operation = command == .attach ? .detach : .attach
            XCTAssertThrowsError(try safety.resolveAfterPositiveEvidence(wrong))
            XCTAssertThrowsError(try safety.begin(command))
            XCTAssertEqual(safety.pending, command)
            try safety.resolveAfterPositiveEvidence(command)
            XCTAssertTrue(safety.mayRemoveOnlyKnownLeaves(["release.dmg", "mounted"]))
            XCTAssertFalse(safety.mayRemoveOnlyKnownLeaves(["release.dmg", "Freefall.app"]))
            XCTAssertFalse(safety.mayRemoveOnlyKnownLeaves(["unexpected"]))
        }
    }

    func testPromotionWithoutPositivePostcheckKeepsMarkerEvenWithNoStageApp() throws {
        var safety = FreefallDeploymentStageSafety()
        try safety.begin(.postCommitVerification)
        // The App may already have moved out of staging or vanished from
        // the final path. Neither absence proves a non-installation.
        XCTAssertFalse(safety.mayRemoveOnlyKnownLeaves([]))
        XCTAssertFalse(safety.mayRemoveOnlyKnownLeaves(["release.dmg", "mounted"]))
        XCTAssertThrowsError(try safety.resolveAfterPositiveEvidence(.detach))
        XCTAssertEqual(safety.pending, .postCommitVerification)
        try safety.resolveAfterPositiveEvidence(.postCommitVerification)
        XCTAssertTrue(safety.mayRemoveOnlyKnownLeaves(["release.dmg", "mounted"]))
    }

    func testUncertainResultBlocksASecondWindowOrReopenedPaneInTheSameProcess() {
        for outcome: FreefallDeploymentOutcome in [
            .cleanupPending, .installedCleanupPending, .unableToConfirmInstall, .previousStageNeedsAttention
        ] {
            XCTAssertTrue(outcome.blocksRetry)
            XCTAssertTrue(outcome.requiresRecheckOrReview)
            let lock = FreefallDeploymentInterlock()
            var starts = 0
            let first = lock.performIfAvailable {
                starts += 1
                let second = lock.performIfAvailable { starts += 1; return .installed }
                XCTAssertEqual(second, .anotherWindowActive)
                return outcome
            }
            XCTAssertEqual(first, outcome)
            // A busy pane and a reopened pane both see the actual hold reason.
            XCTAssertEqual(lock.afterDetection(previous: .anotherWindowActive), outcome)
            XCTAssertEqual(lock.afterDetection(previous: nil), outcome)
            XCTAssertEqual(lock.performIfAvailable { starts += 1; return .installed }, outcome)
            XCTAssertEqual(starts, 1)
        }
    }

    func testBusyIsNotCleanupFailureAndCancelAllowsOnlyANewExplicitAttempt() {
        let lock = FreefallDeploymentInterlock()
        var starts = 0
        XCTAssertNil(lock.afterDetection(previous: nil))
        let cancelled = lock.performIfAvailable {
            starts += 1
            let blocked = lock.performIfAvailable { starts += 1; return .cleanupPending }
            XCTAssertEqual(blocked, .anotherWindowActive)
            XCTAssertTrue(blocked.requiresRecheckOrReview)
            XCTAssertFalse(blocked.blocksRetry)
            XCTAssertEqual(lock.afterDetection(previous: nil), blocked)
            XCTAssertEqual(lock.afterDetection(previous: blocked), blocked)
            return .cancelled
        }
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertNil(lock.afterDetection(previous: .anotherWindowActive))
        XCTAssertEqual(lock.afterDetection(previous: cancelled), .cancelled)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(lock.performIfAvailable { starts += 1; return .installed }, .installed)
        XCTAssertEqual(starts, 2)
    }

    func testConcurrentBusyWindowsCannotAcquireOrReleaseOwnersClaim() {
        let lock = FreefallDeploymentInterlock()
        let observed = WindowObservations()
        // Hold the first claim until all contenders have returned. No sleeps
        // or assumptions about thread ordering, and no native installer.
        let owner = lock.performIfAvailable {
            DispatchQueue.concurrentPerform(iterations: 64) { _ in
                let result = lock.performIfAvailable {
                    observed.recordUnexpectedStart()
                    return .cancelled
                }
                observed.record(result, refresh: lock.afterDetection(previous: result))
            }
            return .unableToConfirmInstall
        }
        XCTAssertEqual(owner, .unableToConfirmInstall)
        XCTAssertEqual(observed.snapshot().busy, 64)
        XCTAssertEqual(observed.snapshot().unexpected, 0)
        XCTAssertEqual(lock.afterDetection(previous: nil), .unableToConfirmInstall)
    }

    private final class WindowObservations: @unchecked Sendable {
        private let mutex = NSLock()
        private var busy = 0
        private var unexpected = 0

        func recordUnexpectedStart() {
            mutex.lock()
            unexpected += 1
            mutex.unlock()
        }

        func record(_ result: FreefallDeploymentOutcome, refresh: FreefallDeploymentOutcome?) {
            mutex.lock()
            if result == .anotherWindowActive && refresh == .anotherWindowActive { busy += 1 }
            mutex.unlock()
        }

        func snapshot() -> (busy: Int, unexpected: Int) {
            mutex.lock()
            defer { mutex.unlock() }
            return (busy, unexpected)
        }
    }

    func testBundleRelativeLinksRefuseEscapeAbsoluteDanglingAndLoop() {
        let items: [String: FreefallNativeBundleAudit.Entry] = [
            "bin": .directory, "bin/real": .regular(size: 3, mode: 0o755, digest: "synthetic"),
            "bin/other": .link("real"), "link": .link("bin/other"),
            "escape": .link("../elsewhere"), "absolute": .link("/Applications/another.app"),
            "missing": .link("missing-file"), "cycle": .link("cycle2"), "cycle2": .link("cycle")
        ]
        XCTAssertTrue(FreefallNativeBundleAudit.internalLinkResolves("link", entries: items))
        for name in ["escape", "absolute", "missing", "cycle"] {
            XCTAssertFalse(FreefallNativeBundleAudit.internalLinkResolves(name, entries: items))
        }
    }
}
