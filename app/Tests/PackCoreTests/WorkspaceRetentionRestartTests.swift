import Darwin
import Foundation
import XCTest
@testable import PackApp

/// An isolated file store, not a Drive adapter. Audit transport has no
/// delete method, and rejects and counts any unexpected append attempt.
private final class RetentionDiskFixture: HistoryTransport {
    enum Listing {
        case current, previouslyObserved([PackDrive.File]), missingPhysicalCopy(String), offline
    }

    let historySubject: String
    let historyClientID: String?
    let root: URL
    var swappedRoot: String?
    let setupWritesAllowed: Bool
    var listing: Listing = .current
    var corruptBlockReads = false
    private(set) var appendAttempts = 0
    private(set) var corruptedBlocksServed = 0

    init(root: URL, setupWritesAllowed: Bool = false,
         subject: String = "anonymous-retention-restart-fixture", client: String? = "synthetic-client") {
        self.root = root
        self.setupWritesAllowed = setupWritesAllowed
        historySubject = subject
        historyClientID = client
    }

    func versions(in namespace: String) async throws -> [PackDrive.File] {
        switch listing {
        case .offline:
            throw URLError(.notConnectedToInternet)
        case .previouslyObserved(let files):
            return files.filter { $0.appProperties?["app"] == namespace }
        case .current, .missingPhysicalCopy:
            let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "meta" }
                .map { try JSONDecoder().decode(PackDrive.File.self, from: Data(contentsOf: $0)) }
                .filter { $0.appProperties?["app"] == namespace }
                .sorted { $0.id < $1.id }
            if case .missingPhysicalCopy(let id) = listing { return files.filter { $0.id != id } }
            return files
        }
    }

    func readHistory(_ id: String, limit: Int) async throws -> Data {
        guard PackDrive.validDriveID(id) else { throw HistoryIssue.invalid }
        var bytes = try Data(contentsOf: root.appendingPathComponent(id + ".sealed"))
        guard bytes.count <= limit else { throw HistoryIssue.invalid }
        if id == swappedRoot, bytes.count == 32 { bytes[bytes.startIndex] ^= 1 }
        if corruptBlockReads {
            let meta = try Data(contentsOf: root.appendingPathComponent(id + ".meta"))
            if try JSONDecoder().decode(PackDrive.File.self, from: meta).appProperties?["kind"] == "block-v2" {
                guard let first = bytes.first else { throw HistoryIssue.invalid }
                bytes[bytes.startIndex] = first ^ 1
                corruptedBlocksServed += 1
            }
        }
        return bytes
    }

    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String {
        appendAttempts += 1
        guard setupWritesAllowed else { throw HistoryIssue.invalid }
        let id = UUID().uuidString
        var properties = tags
        properties["app"] = namespace
        let row = PackDrive.File(id: id, name: name, appProperties: properties, createdTime: nil)
        try bytes.write(to: root.appendingPathComponent(id + ".sealed"), options: .withoutOverwriting)
        try JSONEncoder().encode(row).write(to: root.appendingPathComponent(id + ".meta"), options: .withoutOverwriting)
        return id
    }

    func fingerprints() throws -> [String: String] {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: files.map {
            ($0.lastPathComponent, WorkspaceHistory.hexDigest(try Data(contentsOf: $0)))
        })
    }
}

final class WorkspaceRetentionRestartTests: XCTestCase {
    private static let variable = "PACK_TEST_RETENTION_RESTART"
    private let fm = FileManager.default

    private struct Evidence: Codable {
        let historyRoot: PackDrive.File
        let knownRows: [PackDrive.File]
        let duplicate: String
        let base: String
        let nodeA: String
        let nodeB: String
        let bytes: [String: String]
    }

    private func directory(_ id: UUID) -> URL {
        fm.temporaryDirectory.appendingPathComponent("PackRetentionRestart-" + id.uuidString, isDirectory: true)
    }

    private func fixtureContent(_ draft: String) throws -> HistoryContent {
        let header = WorkspaceHeader(id: String(repeating: "0", count: 32), drafts: ["pack-main": draft],
                                     seen: [:], room: "pack-main", repository: nil)
        var data = try JSONEncoder().encode(header)
        data.append(10)
        data.append(Data(#"{"schema":1,"agents":{},"tables":{"rooms":[],"messages":[],"tasks":[],"skills":[],"collaboration_room_extensions":[],"member_memory":[],"attachments":[]}}"#.utf8))
        return try HistoryContent(export: data)
    }

    private func localSession(_ root: URL) -> PackTrialLaunch.Session {
        .init(workspace: root.appendingPathComponent("pack-local", isDirectory: true),
              id: String(repeating: "f", count: 32))
    }

    @MainActor
    private func seed(_ root: URL) async throws {
        let folder = root.appendingPathComponent("synthetic-drive", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let drive = RetentionDiskFixture(root: folder, setupWritesAllowed: true)
        let historyRoot = try await drive.createHistory()
        let nodeA = try await WorkspaceHistory(drive: drive, root: historyRoot)
        let nodeB = try await WorkspaceHistory(drive: RetentionDiskFixture(root: folder, setupWritesAllowed: true),
                                             root: historyRoot)
        let base = try await nodeA.backup(fixtureContent("common"), cursor: nil, graph: nodeA.list())
        let a = try await nodeA.backup(fixtureContent("node-A"), cursor: base, graph: nodeA.list())
        let b = try await nodeB.backup(fixtureContent("node-B"), cursor: base, graph: nodeB.list())
        let beforeCopy = try await nodeA.list()
        XCTAssertEqual(beforeCopy.tips, [a.id, b.id])
        let bRecord = try XCTUnwrap(beforeCopy.byID[b.id])
        // Simulate two separate physical publications of one logical version.
        let raw = try await drive.readHistory(bRecord.file.id, limit: 32_768)
        let metadata = try XCTUnwrap(bRecord.file.appProperties)
        let namespace = try XCTUnwrap(metadata["app"])
        let duplicate = try await drive.appendHistory(name: b.id, tags: metadata, bytes: raw, in: namespace)
        let known = try await nodeA.list()
        XCTAssertEqual(known.recordCount, 4)
        XCTAssertEqual(known.tips, [a.id, b.id])
        let session = localSession(root)
        try fm.createDirectory(at: session.workspace, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let before = drive.appendAttempts
        let initial = try await nodeA.auditCatalog(in: session, validate: {})
        XCTAssertEqual(initial.observation, .noReference)
        XCTAssertFalse(fm.fileExists(atPath: session.workspace.appendingPathComponent(WorkspaceHistoryCatalogPin.directory).path),
                       "comparing without a pin creates no local record")
        // Simulate a first writer stopped after mkdir but before the lock.
        try fm.createDirectory(at: session.workspace.appendingPathComponent(WorkspaceHistoryCatalogPin.directory),
                               withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let interrupted = try await nodeA.auditCatalog(in: session, validate: {})
        XCTAssertEqual(interrupted.observation, .noReference)
        let initialPin = try await nodeA.auditCatalog(in: session, recording: initial.graph, validate: {})
        XCTAssertEqual(initialPin.observation, .remembered(count: 4))
        XCTAssertEqual(drive.appendAttempts, before, "remembering is not a Drive write")
        let evidence = Evidence(historyRoot: historyRoot, knownRows: try await drive.versions(in: namespace),
            duplicate: duplicate, base: base.id, nodeA: a.id, nodeB: b.id, bytes: try drive.fingerprints())
        let path = root.appendingPathComponent("prior-evidence.json")
        try JSONEncoder().encode(evidence).write(to: path, options: .withoutOverwriting)
        let saved = try FileHandle(forWritingTo: path)
        try saved.synchronize()
        try saved.close()
        try Data(String(getpid()).utf8).write(to: root.appendingPathComponent("seed-ready"),
                                              options: .atomic)
        // Parent kills this test child only after the old evidence is written.
        try await Task.sleep(for: .seconds(35))
        XCTFail("did not exercise the hard restart")
    }

    @MainActor
    private func audit(_ root: URL) async throws {
        let evidence = try JSONDecoder().decode(Evidence.self,
            from: Data(contentsOf: root.appendingPathComponent("prior-evidence.json")))
        let drive = RetentionDiskFixture(root: root.appendingPathComponent("synthetic-drive"))
        XCTAssertEqual(try drive.fingerprints(), evidence.bytes)
        let history = try await WorkspaceHistory(drive: drive, root: evidence.historyRoot)
        let suite = "pack-retention-restart-fixture." + root.lastPathComponent
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }

        // Re-open without an in-memory pin. The missing redundant file leaves
        // the same logical heads and a structurally valid history. Production
        // does not reload our test-only old-evidence receipt.
        drive.listing = .missingPhysicalCopy(evidence.duplicate)
        let cold = HistoryCoordinator(preferences: .init(launch: .regular, store: prefs))
        try await cold.refreshListing(history, validate: {})
        let visible = try XCTUnwrap(cold.graph)
        XCTAssertFalse(cold.requiresCheck)
        XCTAssertEqual(visible.tips, [evidence.nodeA, evidence.nodeB])
        XCTAssertEqual(visible.recordCount, 3)

        // A test-held independent receipt can still detect the missing
        // physical copy; both catalogs go through production authentication.
        drive.listing = .previouslyObserved(evidence.knownRows)
        let known = try await history.list()
        XCTAssertEqual(known.recordCount, 4)
        XCTAssertFalse(visible.preservesCatalog(known))
        let live = HistoryCoordinator(preferences: .init(launch: .regular, store: prefs))
        try await live.refreshListing(history, validate: {})
        drive.listing = .missingPhysicalCopy(evidence.duplicate)
        do {
            try await live.refreshListing(history, validate: {})
            XCTFail("an open coordinator forgot its old physical record")
        } catch HistoryIssue.changed {}
        XCTAssertEqual(live.graph?.recordCount, 4)
        XCTAssertTrue(live.requiresCheck)
        XCTAssertFalse(live.automatic)
        drive.listing = .offline
        do {
            try await live.recheckListing(history, validate: {})
            XCTFail("offline is not a completed recheck")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        XCTAssertEqual(live.graph?.recordCount, 4)
        XCTAssertTrue(live.requiresCheck)
        XCTAssertFalse(live.automatic)

        // Healthy metadata and even a verified manifest do not establish
        // that the encrypted chunk bytes are present and authentic.
        drive.listing = .current
        drive.corruptBlockReads = true
        let intactMetadata = try await history.list()
        XCTAssertTrue(intactMetadata.preservesCatalog(known))
        let version = try XCTUnwrap(intactMetadata.byID[evidence.nodeB])
        _ = try await history.manifest(version)
        var recoveredCorruptContent = false
        do {
            _ = try await history.content(version)
            recoveredCorruptContent = true
        } catch {}
        XCTAssertFalse(recoveredCorruptContent)
        XCTAssertGreaterThan(drive.corruptedBlocksServed, 0)
        drive.corruptBlockReads = false
        for (id, draft) in [(evidence.base, "common"), (evidence.nodeA, "node-A"), (evidence.nodeB, "node-B")] {
            let row = try XCTUnwrap(intactMetadata.byID[id])
            let restored = try await history.content(row)
            XCTAssertEqual(restored.header.drafts["pack-main"], draft)
        }
        try await checkProductPin(history, drive: drive, evidence: evidence, session: localSession(root))
        XCTAssertEqual(drive.appendAttempts, 0)
        XCTAssertEqual(try drive.fingerprints(), evidence.bytes, "same objects and bytes were retained")
        try Data(String(getpid()).utf8).write(to: root.appendingPathComponent("audit-ok"), options: .withoutOverwriting)
    }

    @MainActor
    private func checkProductPin(_ history: WorkspaceHistory, drive: RetentionDiskFixture,
                                 evidence: Evidence, session: PackTrialLaunch.Session) async throws {
        let local = session.workspace.appendingPathComponent(WorkspaceHistoryCatalogPin.directory)
        let files = try fm.contentsOfDirectory(at: local, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "pin" }
        XCTAssertEqual(files.count, 1)
        let pin = try XCTUnwrap(files.first)
        let original = try Data(contentsOf: pin)
        XCTAssertEqual(original.count, 40 + 32 * 4)
        XCTAssertEqual((try fm.attributesOfItem(atPath: pin.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        for secret in [evidence.historyRoot.id, drive.historySubject, try XCTUnwrap(drive.historyClientID),
                       evidence.nodeA, evidence.duplicate] {
            XCTAssertNil(original.range(of: Data(secret.utf8)))
            XCTAssertFalse(pin.lastPathComponent.contains(secret))
        }

        let preserved = try await history.auditCatalog(in: session, validate: {})
        XCTAssertEqual(preserved.observation, .preserved(prior: 4, added: 0))
        let substitution = evidence.knownRows.map { file in
            file.id == evidence.duplicate
                ? PackDrive.File(id: UUID().uuidString, name: file.name, appProperties: file.appProperties,
                                 createdTime: file.createdTime) : file
        }
        drive.listing = .previouslyObserved(substitution)
        let sameCounts = try await history.list()
        XCTAssertEqual(sameCounts.recordCount, preserved.graph.recordCount)
        XCTAssertEqual(sameCounts.tips, preserved.graph.tips)
        do {
            _ = try await history.auditCatalog(in: session, validate: {})
            XCTFail("physical substitution must fail after a fresh process")
        } catch HistoryCatalogPinIssue.incomplete {}
        do {
            _ = try await history.auditCatalog(in: session, recording: preserved.graph, validate: {})
            XCTFail("old review cannot adopt a changed physical catalog")
        } catch HistoryIssue.changed {}
        XCTAssertEqual(try Data(contentsOf: pin), original)
        // Even if a second window approved a valid superset, remembering a
        // new observation cannot promote or replace the first receipt.
        let extra = try XCTUnwrap(evidence.knownRows.first)
        let copy = PackDrive.File(id: UUID().uuidString, name: extra.name,
                                  appProperties: extra.appProperties, createdTime: extra.createdTime)
        drive.listing = .previouslyObserved(evidence.knownRows + [copy])
        let widened = try await history.auditCatalog(in: session, validate: {})
        XCTAssertEqual(widened.observation, .preserved(prior: 4, added: 1))
        let anotherWindow = try await history.auditCatalog(in: session, recording: widened.graph, validate: {})
        XCTAssertEqual(anotherWindow.observation, .preserved(prior: 4, added: 1))
        XCTAssertEqual(try Data(contentsOf: pin), original)
        drive.listing = .current

        // Same directory and physical root, changed client or subject. The
        // scope cannot reuse the old record, even if the current listing is valid.
        let otherClient = RetentionDiskFixture(root: drive.root, client: "alternate-client")
        let other = try await WorkspaceHistory(drive: otherClient, root: evidence.historyRoot)
        let clientResult = try await other.auditCatalog(in: session, validate: {})
        XCTAssertEqual(clientResult.observation, .noReference)
        try await assertOtherSubjectDoesNotSharePin(drive, evidence: evidence, session: session)
        let restoredClient = try await history.auditCatalog(in: session, validate: {})
        XCTAssertEqual(restoredClient.observation, .preserved(prior: 4, added: 0))

        // A missing Google client/session cannot borrow authorization or read
        // the receipt, including a late session loss after a successful listing.
        let anonymous = RetentionDiskFixture(root: drive.root, client: nil)
        let noAccount = try await WorkspaceHistory(drive: anonymous, root: evidence.historyRoot)
        do {
            _ = try await noAccount.auditCatalog(in: session, recording: preserved.graph, validate: {})
            XCTFail("cannot borrow a different account's authorization")
        } catch HistoryCatalogPinIssue.unavailable {}
        var identityChecks = 0
        do {
            _ = try await history.auditCatalog(in: session, recording: preserved.graph) {
                identityChecks += 1
                if identityChecks == 3 { throw CancellationError() }
            }
            XCTFail("late cancellation after the final original-root read must prevent local confirmation")
        } catch is CancellationError {}
        XCTAssertEqual(identityChecks, 3)

        // Replacing the journal secret at the same identifier does not make
        // the stable local locator disappear or establish a blank baseline.
        let changedRoot = RetentionDiskFixture(root: drive.root)
        changedRoot.swappedRoot = evidence.historyRoot.id
        changedRoot.listing = .previouslyObserved([])
        let changed = try await WorkspaceHistory(drive: changedRoot, root: evidence.historyRoot)
        do {
            _ = try await changed.auditCatalog(in: session, validate: {})
            XCTFail("same locator with different key must fail authentication")
        } catch HistoryCatalogPinIssue.damaged {}
        drive.swappedRoot = evidence.historyRoot.id
        do {
            _ = try await history.auditCatalog(in: session, recording: preserved.graph, validate: {})
            XCTFail("already-open window may not adopt a catalog after its original key changed")
        } catch HistoryCatalogPinIssue.damaged {}
        drive.swappedRoot = nil
        XCTAssertEqual(try Data(contentsOf: pin), original)

        // Deliberately spoil only the private fixture's receipt. An explicit
        // remember must not overwrite a damaged record.
        var corrupt = original
        corrupt[corrupt.index(before: corrupt.endIndex)] ^= 1
        try corrupt.write(to: pin)
        do {
            _ = try await history.auditCatalog(in: session, recording: preserved.graph, validate: {})
            XCTFail("bad record must remain isolated")
        } catch HistoryCatalogPinIssue.damaged {}
        XCTAssertEqual(try Data(contentsOf: pin), corrupt)
        try fm.removeItem(at: pin) // only our disposable local test receipt
        let target = session.workspace.appendingPathComponent("ordinary-fixture")
        try original.write(to: target)
        try fm.createSymbolicLink(at: pin, withDestinationURL: target)
        do {
            _ = try await history.auditCatalog(in: session, recording: preserved.graph, validate: {})
            XCTFail("cannot follow or replace a shortcut in a private receipt slot")
        } catch HistoryCatalogPinIssue.unavailable {}
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: pin.path), target.path)
        try fm.removeItem(at: pin)
        let deleted = try await history.auditCatalog(in: session, validate: {})
        XCTAssertEqual(deleted.observation, .noReference)
        XCTAssertFalse(fm.fileExists(atPath: pin.path), "absence is not repaired implicitly or treated as complete")
        try original.write(to: pin)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pin.path)
        let restored = try await history.auditCatalog(in: session, validate: {})
        XCTAssertEqual(restored.observation, .preserved(prior: 4, added: 0))
        let lock = open(local.appendingPathComponent(".lock").path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { throw HistoryIssue.invalid }
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        do {
            _ = try await history.auditCatalog(in: session, recording: preserved.graph, validate: {})
            XCTFail("a second handle cannot publish while another writer holds the lock")
        } catch HistoryCatalogPinIssue.unavailable {}
        XCTAssertEqual(flock(lock, LOCK_UN), 0)
        XCTAssertEqual(try Data(contentsOf: pin), original)
        XCTAssertEqual(otherClient.appendAttempts + anonymous.appendAttempts + changedRoot.appendAttempts, 0)
    }

    @MainActor
    private func assertOtherSubjectDoesNotSharePin(_ drive: RetentionDiskFixture, evidence: Evidence,
                                                   session: PackTrialLaunch.Session) async throws {
        let switched = RetentionDiskFixture(root: drive.root, subject: "anonymous-other-subject")
        switched.listing = .previouslyObserved([])
        let account = try await WorkspaceHistory(drive: switched, root: evidence.historyRoot)
        let report = try await account.auditCatalog(in: session, validate: {})
        XCTAssertEqual(report.observation, .noReference)
        XCTAssertEqual(switched.appendAttempts, 0)
    }

    private func runChild(_ id: UUID, _ phase: String) async throws {
        let root = directory(id)
        let log = root.appendingPathComponent(phase + ".log")
        try Data().write(to: log, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let child = Process()
        let runner = try XCTUnwrap(Bundle.main.executableURL)
        guard runner.lastPathComponent == "xctest" else { throw HistoryIssue.invalid }
        child.executableURL = runner
        child.arguments = ["-XCTest", "PackCoreTests.WorkspaceRetentionRestartTests/testReadOnlyRetentionAcrossHardRestart",
                           Bundle(for: WorkspaceRetentionRestartTests.self).bundleURL.path]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "XCTestConfigurationFilePath")
        env[Self.variable] = id.uuidString
        env[Self.variable + "_PHASE"] = phase
        child.environment = env
        child.standardOutput = output
        child.standardError = output
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        var killed = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        let marker = root.appendingPathComponent("seed-ready")
        while child.isRunning {
            if phase == "seed", !killed, fm.fileExists(atPath: marker.path) {
                guard try String(contentsOf: marker, encoding: .utf8) == String(child.processIdentifier),
                      child.isRunning else { throw HistoryIssue.invalid }
                // Only the Process this test started; never a PID supplied by a fixture.
                guard Darwin.kill(child.processIdentifier, SIGKILL) == 0 else { throw HistoryIssue.invalid }
                killed = true
            }
            if ContinuousClock.now >= deadline { throw HistoryIssue.changed }
            try await Task.sleep(for: .milliseconds(20))
        }
        child.waitUntilExit()
        let expected = phase == "seed" ? (killed && child.terminationReason == .uncaughtSignal
                           && child.terminationStatus == SIGKILL) : (child.terminationReason == .exit
                           && child.terminationStatus == 0)
        guard expected else {
            XCTFail("Retention fixture phase \(phase) failed: \(try String(contentsOf: log, encoding: .utf8).suffix(2400))")
            throw HistoryIssue.invalid
        }
        if phase == "audit" {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("audit-ok"), encoding: .utf8),
                           String(child.processIdentifier))
        }
    }

    func testReadOnlyRetentionAcrossHardRestart() async throws {
        let env = ProcessInfo.processInfo.environment
        if let value = env[Self.variable] {
            let id = try XCTUnwrap(UUID(uuidString: value))
            let phase = try XCTUnwrap(env[Self.variable + "_PHASE"])
            let root = directory(id)
            guard try String(contentsOf: root.appendingPathComponent("nonce"), encoding: .utf8) == value
            else { throw HistoryIssue.invalid }
            switch phase {
            case "seed": try await seed(root)
            case "audit": try await audit(root)
            default: throw HistoryIssue.invalid
            }
            return
        }

        let id = UUID()
        let root = directory(id)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) } // test-owned transient directory teardown only
        try Data(id.uuidString.utf8).write(to: root.appendingPathComponent("nonce"), options: .withoutOverwriting)
        try await runChild(id, "seed")
        try await runChild(id, "audit")
        print("PASS retention restart: two branch drafts after hard restart; cold catalog cannot prove completeness; prior evidence detects missing physical copy; metadata and manifest alone miss corrupt block; audit writes/deletes 0")
        print("PASS local catalog pin restart: same-count physical swap rejected; lost or damaged receipt not auto-written, root/client/subject isolated; read-only audit, Drive mutations 0")
    }
}
