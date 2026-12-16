import CryptoKit
import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

/// Synthetic appData transport. No URLSession, OAuth, Keychain or provider.
/// A fresh XCTest process opens this directory on every packaged trial step.
private struct DiskDrive: HistoryTransport {
    enum Fault: Error, Equatable { case lostAck, interrupted, offline }
    let historySubject: String
    let folder: URL
    var staleListing = false
    var fault: Fault?

    init(_ root: URL, subject: String = "fixture-account") throws {
        historySubject = subject
        folder = root.appendingPathComponent("appData-" + WorkspaceHistory.hexDigest(Data(subject.utf8)))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func versions(in namespace: String) async throws -> [PackDrive.File] {
        if fault == .offline { throw Fault.offline }
        let entries = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return try entries.filter { $0.pathExtension == "metadata" }.map {
            try JSONDecoder().decode(PackDrive.File.self, from: Data(contentsOf: $0))
        }.filter {
            $0.appProperties?["app"] == namespace && (!staleListing || $0.appProperties?["count"] != "1")
        }
    }

    func readHistory(_ id: String, limit: Int) async throws -> Data {
        guard PackDrive.validDriveID(id) else { throw HistoryIssue.invalid }
        let bytes = try Data(contentsOf: folder.appendingPathComponent(id))
        guard bytes.count <= limit else { throw HistoryIssue.invalid }
        return bytes
    }

    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String {
        let revision = tags["kind"] == "revision-v2"
        if revision && fault == .interrupted { throw Fault.interrupted }
        let id = UUID().uuidString
        var properties = tags
        properties["app"] = namespace
        let file = PackDrive.File(id: id, name: name, appProperties: properties, createdTime: nil)
        try bytes.write(to: folder.appendingPathComponent(id), options: .withoutOverwriting)
        try JSONEncoder().encode(file).write(to: folder.appendingPathComponent(id + ".metadata"),
                                             options: .withoutOverwriting)
        if revision && fault == .lostAck { throw Fault.lostAck }
        return id
    }

    func fileCount() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).count
    }
}

@MainActor
private struct TrialDevice {
    let session: PackTrialLaunch.Session
    let prefs: PackPreferences
    let coordinator: HistoryCoordinator

    init(_ url: URL, defaults: UserDefaults) throws {
        let id = try String(contentsOf: url.appendingPathComponent(".pack-trial-id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.utf8.count == 32 else { throw HistoryIssue.invalid }
        session = .init(workspace: url, id: id)
        prefs = PackPreferences(launch: .trial(session), store: defaults)
        coordinator = HistoryCoordinator(preferences: prefs)
    }

    func reopen() -> AppState {
        let state = AppState()
        state.loadWorkspaceDrafts(from: prefs)
        return state
    }

    func pack(_ state: AppState) async throws -> HistoryContent {
        let files = try FileManager.default.contentsOfDirectory(at: session.workspace,
                                                               includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.lastPathComponent.hasPrefix(".pack-export-") }
        guard files.count == 1, let file = files.first,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize else { throw HistoryIssue.missing }
        let ticket = String(file.lastPathComponent.dropFirst(".pack-export-".count))
        let header = WorkspaceHeader(id: ticket, drafts: state.roomDrafts, seen: state.lastSeenByRoom,
                                     room: state.currentRoom, repository: nil)
        let raw = try await WorkspaceArchive.pack(file: file, bytes: size, prefs: header)
        return try HistoryContent(export: raw)
    }

    func cursor(_ journal: WorkspaceHistory) throws -> HistoryCursor {
        try XCTUnwrap(coordinator.checkpoint(journal, session: session))
    }
}

final class WorkspaceDiskHistoryTests: XCTestCase {
    @MainActor
    func testOpeningEmptyComposerDoesNotCreateADraft() async throws {
        let suite = "com.cyou.pack.empty-draft-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PackTrialLaunch.Session(workspace: FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString), id: "fixture")
        let prefs = PackPreferences(launch: .trial(session), store: defaults)
        for _ in 0..<2 {
            let state = AppState()
            state.loadWorkspaceDrafts(from: prefs)
            XCTAssertTrue(state.draftMessage.isEmpty)
            XCTAssertTrue(state.roomDrafts.isEmpty)
            state.currentRoom = "another-room"
            state.showCurrentDraft()
            XCTAssertTrue(state.roomDrafts.isEmpty)
            XCTAssertEqual(prefs.dictionary(forKey: "pack.roomDrafts") as? [String: String], [:])
            state.draftMessage = " "
            XCTAssertEqual(state.roomDrafts["another-room"], " ")
            state.draftMessage = ""
            XCTAssertNil(state.roomDrafts["another-room"])
        }
    }

    /// Standalone swift test exercises the disk/account boundary. The packaged
    /// trial runner additionally drives the phases below; its per-process witness
    /// makes a skipped, filtered-out or unexecuted phase fail the Python test.
    @MainActor
    func testPackagedHistory() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let directory = env["PACK_TEST_JOURNAL_ROOT"], let phase = env["PACK_TEST_JOURNAL_PHASE"] else {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let drive = try DiskDrive(root)
            let first = try await drive.createHistory()
            let reopened = try DiskDrive(root)
            let records = try await reopened.versions(in: "pack-room-v1")
            XCTAssertEqual(records.map(\.id), [first.id])
            let other = try DiskDrive(root, subject: "unrelated")
            let foreign = try await other.versions(in: "pack-room-v1")
            XCTAssertTrue(foreign.isEmpty)
            do {
                _ = try await WorkspaceHistory(drive: other, root: first)
                XCTFail("The wrong account must not open the root")
            } catch { }
            return
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        guard root.lastPathComponent.hasPrefix("pack-trial-zero-cost-") else { throw HistoryIssue.invalid }
        let suite = "com.cyou.pack.integration." + root.lastPathComponent
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        if phase == "uncertain-publish" || phase == "uncertain-stage" {
            defer { store.removePersistentDomain(forName: suite) }
            try await exerciseUncertainCopy(phase, root: root, defaults: store)
            try Data(phase.utf8).write(to: root.appendingPathComponent("phase-ok"), options: .withoutOverwriting)
            return
        }
        if phase == "manual-stage" {
            defer { store.removePersistentDomain(forName: suite) }
            try await stageManualFixture(root, defaults: store)
            try Data(phase.utf8).write(to: root.appendingPathComponent("phase-ok"), options: .withoutOverwriting)
            return
        }
        let a = try TrialDevice(root.appendingPathComponent("trial workspace"), defaults: store)
        let b = try TrialDevice(root.appendingPathComponent("journal"), defaults: store)
        let c = try TrialDevice(root.appendingPathComponent("rollback"), defaults: store)
        XCTAssertEqual(Set([a.session.id, b.session.id, c.session.id]).count, 3)
        try await exercise(phase, root: root, a: a, b: b, c: c)
        if phase == "verify-c" { store.removePersistentDomain(forName: suite) }
        _ = store.synchronize()
        try Data(phase.utf8).write(to: root.appendingPathComponent("phase-ok"), options: .withoutOverwriting)
    }

    @MainActor
    private func exerciseUncertainCopy(_ phase: String, root: URL, defaults: UserDefaults) async throws {
        let source = try TrialDevice(root.appendingPathComponent("uncertain-source"), defaults: defaults)
        let destination = try TrialDevice(root.appendingPathComponent("uncertain-destination"), defaults: defaults)
        XCTAssertNotEqual(source.session, destination.session)
        let drive = try DiskDrive(root, subject: "fixture-uncertain-copy")
        if phase == "uncertain-publish" { _ = try await drive.createHistory() }
        let spaces = try await drive.versions(in: "pack-room-v1")
        XCTAssertEqual(spaces.count, 1)
        let journal = try await WorkspaceHistory(drive: drive, root: XCTUnwrap(spaces.first))
        let graph = try await journal.list()
        if phase == "uncertain-publish" {
            XCTAssertTrue(graph.versions.isEmpty)
            // pack() consumes the actual packaged Hub export. DiskDrive
            // provides only storage, with the production history encoding.
            let content = try await source.pack(source.reopen())
            _ = try await journal.backup(content, cursor: nil, graph: graph)
            for file in try FileManager.default.contentsOfDirectory(at: drive.folder, includingPropertiesForKeys: nil) {
                let bytes = try Data(contentsOf: file)
                for sentinel in ["SYNTHETIC-ITEM-02", "synthetic-long-task-key"] {
                    XCTAssertNil(bytes.range(of: Data(sentinel.utf8)))
                }
            }
            return
        }
        XCTAssertEqual(graph.byID.count, 1)
        let version = try XCTUnwrap(graph.versions.first)
        let content = try await journal.content(version)
        let state = destination.reopen()
        let session = destination.session
        let identity = GoogleIdentity(subject: drive.historySubject, email: "fixture@example.test",
                                      token: "in-memory-fixture-only", expires: Date().addingTimeInterval(120))
        let authorized = try await WorkspaceRecovery.authorize(identity.accountLabel,
            current: { identity.accountLabel }, session: session, active: { session }, access: { identity })
        let count = try drive.fileCount()
        try destination.coordinator.stageRestore(content, version: version.id, history: journal,
            state: state, session: session, authorization: authorized, expected: identity.accountLabel,
            current: identity.accountLabel, active: session)
        XCTAssertEqual(try drive.fileCount(), count, "review and staging must not upload")
    }

    @MainActor
    private func verifyRestoreGuards(_ state: AppState, session: PackTrialLaunch.Session,
                                     attempt: @MainActor () throws -> Void) throws {
        let request = session.workspace.appendingPathComponent(".pack-restore-request")
        func assertOccupied(_ label: String) {
            XCTAssertThrowsError(try attempt(), label) { error in
                guard case .occupied? = error as? WorkspaceIssue else {
                    return XCTFail("Wrong refusal for \(label): \(error)")
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: request.path), label)
        }
        state.draftMessage = "ordinary draft"
        assertOccupied("ordinary draft")
        XCTAssertEqual(state.draftMessage, "ordinary draft")
        state.draftMessage = ""
        state.draftMessage = "采用这张图作为角色参考，服装：白衬衫"
        state.draftMessage = "local private correction"
        assertOccupied("private role draft")
        XCTAssertTrue(state.hasCharacterDrafts)
        XCTAssertEqual(state.draftMessage, "local private correction")
        state.draftMessage = "忘记角色参考"
        state.submitComposer()
        XCTAssertFalse(state.hasCharacterDrafts)

        let room = state.currentRoom
        state.attachmentsByRoom[room] = [PendingAttachment(id: UUID(), url: request)]
        assertOccupied("selected attachment")
        state.attachmentsByRoom[room] = []
        state.replyByRoom[room] = ReplySnapshot(author: "owner", text: "draft quoted text")
        assertOccupied("unsent reply")
        state.replyByRoom[room] = nil
        state.sendingMessage = "in flight"
        assertOccupied("active send")
        state.sendingMessage = nil
        state.inlineTaskSending = true
        assertOccupied("active assignment")
        state.inlineTaskSending = false
        let message = FailedChatMessage(id: UUID(), room: room, body: "unsent", wireBody: "unsent",
                                        reply: nil, attachments: [])
        state.failedMessagesByRoom[room] = [message]
        assertOccupied("failed unsent message")
        XCTAssertEqual(state.failedMessagesByRoom[room]?.first?.id, message.id)
        state.failedMessagesByRoom[room] = []
        state.rooms = [RoomItem(id: 2, name: "another-room", lastMessageId: 0)]
        assertOccupied("known nonempty workspace")
        state.rooms = []
    }

    @MainActor
    private func stageManualFixture(_ root: URL, defaults: UserDefaults) async throws {
        let device = try TrialDevice(root.appendingPathComponent("clean"), defaults: defaults)
        let source = root.appendingPathComponent("manual-source.json")
        let size = try XCTUnwrap(source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let id = String(repeating: "c", count: 32)
        let header = WorkspaceHeader(id: id, drafts: ["trial-team": "manual draft"], seen: [:],
                                      room: "trial-team", repository: nil)
        let content = try await WorkspaceArchive.pack(file: source, bytes: size, prefs: header)
        let owner = GoogleIdentity(subject: "fixture-account", email: "fixture@example.test",
                                   token: "fixture-token", expires: Date().addingTimeInterval(120))
        let other = GoogleIdentity(subject: "other-account", email: "other@example.test",
                                   token: owner.token, expires: owner.expires)
        let newer = GoogleIdentity(subject: owner.subject, email: owner.email,
                                   token: "new-fixture-token", expires: owner.expires)
        let expired = GoogleIdentity(subject: owner.subject, email: owner.email, token: owner.token,
                                     expires: Date().addingTimeInterval(-120))
        let key = SymmetricKey(size: .bits256)
        let ciphertext = try WorkspaceArchive.seal(content, key: key, subject: owner.subject, id: id)
        let keyBytes = key.withUnsafeBytes { Data($0) }
        XCTAssertThrowsError(try WorkspaceArchive.open(ciphertext, key: keyBytes, subject: other.subject, id: id))
        let preview = try WorkspaceArchive.open(ciphertext, key: keyBytes, subject: owner.subject, id: id)
        _ = try WorkspaceArchive.summary(preview, id: id)
        let state = device.reopen()
        let session = device.session
        for rejected in [other, newer, expired] {
            XCTAssertThrowsError(try WorkspaceRecovery.stageManual(preview, state: state, session: session,
                                                                   expected: owner, current: rejected, active: session))
        }
        XCTAssertThrowsError(try WorkspaceRecovery.stageManual(preview, state: state, session: session,
                                                               expected: owner, current: owner, active: nil))
        let attempt: @MainActor () throws -> Void = {
            try WorkspaceRecovery.stageManual(preview, state: state, session: session,
                                             expected: owner, current: owner, active: session)
        }
        try verifyRestoreGuards(state, session: session, attempt: attempt)
        let request = session.workspace.appendingPathComponent(".pack-restore-request")
        let oldAccess = expired.withEpoch(owner.epoch)
        let stored = GoogleRememberedGrant(clientID: owner.clientID, subject: owner.subject,
                                           token: "fixture-refresh")
        var selected = owner.accountLabel
        var refreshes = 0
        func broker(_ remembered: GoogleRememberedGrant?, exchange: @escaping GoogleLoginRenewal.Exchange)
            -> GoogleLoginRenewal {
            GoogleLoginRenewal(clientID: owner.clientID, subject: owner.subject, epoch: owner.epoch,
                identity: oldAccess, remembered: remembered, exchange: exchange,
                save: { _ in XCTFail("fixture unexpectedly rotated its refresh token") }, invalidated: { _, _ in })
        }
        func confirm(using renewal: GoogleLoginRenewal) async throws {
            try await WorkspaceRecovery.confirmManual(preview, state: state, session: session,
                expected: owner.accountLabel, current: { selected }, active: { session },
                stillReady: { true }, authorize: { try await renewal.access() })
        }
        let nonRenewable = broker(nil) { _ in XCTFail("no refresh grant"); throw GoogleConnectionError.expired }
        do { try await confirm(using: nonRenewable); XCTFail("same-session expired label staged restore") }
        catch { XCTAssertEqual(error as? GoogleConnectionError, .expired) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.path))
        let revoked = broker(stored) { _ in throw GoogleConnectionError.revoked }
        do { try await confirm(using: revoked); XCTFail("revoked grant staged restore") }
        catch { XCTAssertEqual(error as? GoogleConnectionError, .revoked) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.path))
        let edited = broker(stored) { _ in
            state.draftMessage = "在续签期间新写的草稿"
            return GoogleGrant(identity: newer, refreshToken: nil)
        }
        do { try await confirm(using: edited); XCTFail("late draft was overwritten") }
        catch { XCTAssertTrue(error is WorkspaceIssue) }
        XCTAssertEqual(state.draftMessage, "在续签期间新写的草稿")
        state.draftMessage = ""
        let switched = broker(stored) { _ in
            selected = newer.accountLabel // Same Google subject, a different sign-in epoch.
            return GoogleGrant(identity: newer, refreshToken: nil)
        }
        do { try await confirm(using: switched); XCTFail("stale account selection staged restore") }
        catch { XCTAssertTrue(error is WorkspaceIssue) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: request.path))
        selected = owner.accountLabel
        let continued = broker(stored) { _ in
            refreshes += 1
            return GoogleGrant(identity: newer, refreshToken: nil)
        }
        try await confirm(using: continued)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(try Data(contentsOf: request), preview)
        XCTAssertThrowsError(try attempt())
        XCTAssertEqual(try Data(contentsOf: request), preview)
        print("PASS manual restore authorization: expired and revoked held; pending draft and changed epoch held; renewed same epoch staged")
    }

    @MainActor
    private func exercise(_ phase: String, root: URL, a: TrialDevice, b: TrialDevice, c: TrialDevice) async throws {
        var drive = try DiskDrive(root)
        if phase == "publish-a" { _ = try await drive.createHistory() }
        let spaces = try await drive.versions(in: "pack-room-v1")
        XCTAssertEqual(spaces.count, 1)
        let space = try XCTUnwrap(spaces.first)
        if phase == "lost-ack" { drive.fault = .lostAck }
        if phase == "interrupt" { drive.fault = .interrupted }
        if phase == "reconnect-b" { drive.staleListing = true }
        let journal = try await WorkspaceHistory(drive: drive, root: space)
        let graph = try await journal.list()
        switch phase {
        case "publish-a":
            XCTAssertTrue(graph.versions.isEmpty)
            a.prefs.set(["trial-team": 1], forKey: "pack.lastSeen")
            let state = a.reopen()
            state.currentRoom = "trial-team"
            state.showCurrentDraft()
            XCTAssertTrue(state.roomDrafts.isEmpty)
            state.draftMessage = "shared-original"
            let content = try await a.pack(state)
            let first = try await journal.backup(content, cursor: nil, graph: graph)
            a.coordinator.save(first, journal)
            let files = try FileManager.default.contentsOfDirectory(at: drive.folder, includingPropertiesForKeys: nil)
            for file in files {
                let data = try Data(contentsOf: file)
                for value in ["shared-original", "test document", "synthetic-long-task-key"] {
                    XCTAssertNil(data.range(of: Data(value.utf8)))
                }
            }
        case "stage-b", "stage-c":
            let device = phase == "stage-b" ? b : c
            XCTAssertEqual(graph.byID.count, phase == "stage-b" ? 1 : 4)
            XCTAssertEqual(graph.tips.count, 1)
            let selected = try XCTUnwrap(graph.versions.first { graph.tips.contains($0.id) })
            let remote = try await journal.content(selected)
            XCTAssertNil(try device.coordinator.checkpoint(journal, session: device.session))
            let state = device.reopen()
            XCTAssertTrue(state.roomDrafts.isEmpty)
            let session = device.session
            let expected = GoogleIdentity(subject: drive.historySubject, email: "fixture@example.test",
                                          token: "fixture-cached-access", expires: Date().addingTimeInterval(120))
            var current = expected.accountLabel
            var refreshes = 0
            let broker = GoogleLoginRenewal(clientID: expected.clientID, subject: expected.subject,
                epoch: expected.epoch, identity: expected, exchange: { _ in
                    refreshes += 1
                    throw GoogleConnectionError.revoked
                }, save: { _ in XCTFail("the fixture must not save a refresh token") },
                invalidated: { _, _ in XCTFail("valid access was rejected") })
            let authorization = try await WorkspaceRecovery.authorize(expected.accountLabel,
                current: { current }, session: session, active: { session }, access: { try await broker.access() })
            XCTAssertEqual(refreshes, 0)
            let attempt: @MainActor () throws -> Void = {
                try device.coordinator.stageRestore(remote, version: selected.id, history: journal,
                    state: state, session: session, authorization: authorization, expected: expected.accountLabel,
                    current: current, active: session)
            }
            if phase == "stage-b" {
                try verifyRestoreGuards(state, session: session, attempt: attempt)
                current = expected.withEpoch(UUID()).accountLabel
                XCTAssertThrowsError(try attempt())
                current = expected.accountLabel
                XCTAssertThrowsError(try WorkspaceRecovery.validate(authorization, expected: expected.accountLabel,
                    current: current, session: session, active: session, now: Date().addingTimeInterval(240)))
                XCTAssertThrowsError(try WorkspaceRecovery.validate(authorization, expected: expected.accountLabel,
                    current: current, session: session, active: c.session))
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: session.workspace.appendingPathComponent(".pack-restore-request").path))
                do {
                    _ = try await WorkspaceRecovery.authorize(expected.accountLabel,
                        current: { current }, session: session, active: { session }, access: {
                            current = expected.withEpoch(UUID()).accountLabel
                            return expected
                        })
                    XCTFail("history authorization cannot outlive account re-selection")
                } catch { XCTAssertTrue(error is WorkspaceIssue) }
                current = expected.accountLabel
            }
            try attempt()
            if phase == "stage-b" {
                print("PASS history restore authorization: cached bearer without exchange, re-selection and expiry held, valid receipt staged")
            }
        case "adopt-b", "restart-b", "verify-c":
            let device = phase == "verify-c" ? c : b
            let state = device.reopen()
            XCTAssertEqual(state.currentRoom, "trial-team")
            XCTAssertEqual(state.draftMessage, "shared-original")
            XCTAssertEqual(state.lastSeenByRoom["trial-team"], 1)
            let files = try AgentLongTaskStore(root: device.session.workspace.appendingPathComponent("Agents"))
            let jobs = try files.load()
            XCTAssertEqual(jobs.count, 1)
            let job = try XCTUnwrap(jobs.values.first)
            XCTAssertEqual(job.state, .paused)
            XCTAssertNil(job.retry)
            XCTAssertTrue(try job.isValid())
            let current = try await device.pack(state)
            let adopted = try device.cursor(journal)
            XCTAssertTrue(adopted.imported)
            XCTAssertEqual(graph.tips, [adopted.id])
            let count = try drive.fileCount()
            let same = try await journal.backup(current, cursor: adopted, graph: graph)
            XCTAssertEqual(same, adopted)
            XCTAssertEqual(try drive.fileCount(), count)
            XCTAssertNil(WorkspaceHeader.takeReceipt(from: device.prefs))
            if phase == "verify-c" {
                XCTAssertEqual(a.reopen().draftMessage, "offline-a")
                XCTAssertTrue(b.reopen().roomDrafts.isEmpty)
                XCTAssertNotEqual(try a.cursor(journal).id, adopted.id)
                XCTAssertNotEqual(try b.cursor(journal).id, adopted.id)
                let other = try await drive.createHistory()
                let isolated = try await WorkspaceHistory(drive: drive, root: other)
                let isolatedGraph = try await isolated.list()
                XCTAssertTrue(isolatedGraph.versions.isEmpty)
                XCTAssertNil(try a.coordinator.checkpoint(isolated, session: a.session))
                let selected = try XCTUnwrap(graph.byID[adopted.id])
                do {
                    _ = try await isolated.content(selected)
                    XCTFail("Another stream must not decrypt this version")
                } catch { }
            }
        case "offline":
            XCTAssertEqual(try a.cursor(journal).id, try b.cursor(journal).id)
            let state = a.reopen()
            let original = try await a.pack(state)
            let prior = try a.cursor(journal)
            let preview = try await journal.review(prior.id, graph: graph, local: original, cursor: prior)
            var offline = drive
            offline.fault = .offline
            let disconnected = try await WorkspaceHistory(drive: offline, root: space)
            do {
                _ = try await disconnected.list()
                XCTFail("Expected offline listing")
            } catch DiskDrive.Fault.offline { }
            XCTAssertEqual(state.currentRoom, "trial-team")
            state.draftMessage = "offline-a"
            let editor = b.reopen()
            XCTAssertEqual(editor.currentRoom, "trial-team")
            XCTAssertEqual(editor.draftMessage, "shared-original")
            editor.draftMessage = ""
            XCTAssertNil(editor.roomDrafts["trial-team"])
            XCTAssertTrue(b.reopen().roomDrafts.isEmpty)
            let edited = try await a.pack(a.reopen())
            XCTAssertThrowsError(try preview.validate(graph: graph, current: edited, cursor: prior))
        case "interrupt", "lost-ack":
            XCTAssertEqual(graph.byID.count, 1)
            let prior = try a.cursor(journal)
            let edited = try await a.pack(a.reopen())
            XCTAssertEqual(edited.header.drafts["trial-team"], "offline-a")
            do {
                _ = try await journal.backup(edited, cursor: prior, graph: graph)
                XCTFail("Fault injection did not interrupt the publication")
            } catch let error as DiskDrive.Fault {
                XCTAssertEqual(error, drive.fault)
            }
            let after = try await journal.list()
            XCTAssertEqual(after.byID.count, phase == "interrupt" ? 1 : 2)
            XCTAssertEqual(try a.cursor(journal), prior)
        case "reconnect-b":
            XCTAssertEqual(graph.byID.count, 1) // old listing, A's commit already landed
            let current = try await b.pack(b.reopen())
            XCTAssertTrue(current.header.drafts.isEmpty)
            let prior = try b.cursor(journal)
            let edited = try await journal.backup(current, cursor: prior, graph: graph)
            XCTAssertNotEqual(prior.id, edited.id)
            b.coordinator.save(edited, journal)
        case "retry-a":
            let count = try drive.fileCount()
            let current = try await a.pack(a.reopen())
            let retried = try await journal.backup(current, cursor: a.cursor(journal), graph: graph)
            a.coordinator.save(retried, journal)
            XCTAssertEqual(try drive.fileCount(), count)
            let right = try b.cursor(journal)
            XCTAssertEqual(graph.byID.count, 3)
            XCTAssertEqual(graph.tips, [retried.id, right.id])
            let deletion = try await journal.review(right.id, graph: graph, local: current, cursor: retried)
            XCTAssertFalse(deletion.draftOnly)
            XCTAssertTrue(deletion.content.header.drafts.isEmpty)
            XCTAssertEqual(current.header.drafts["trial-team"], "offline-a")
        case "rollback":
            let left = try a.cursor(journal)
            let right = try b.cursor(journal)
            XCTAssertEqual(graph.tips, [left.id, right.id])
            let origin = try XCTUnwrap(graph.versions.first { $0.parents.isEmpty })
            let current = try await a.pack(a.reopen())
            let review = try await journal.review(origin.id, graph: graph, local: current, cursor: left)
            let chosen = try await journal.resolve(review, graph: graph, current: current, cursor: left)
            let resolved = try await journal.list()
            XCTAssertNotEqual(chosen, origin.id)
            XCTAssertEqual(resolved.tips, [chosen])
            XCTAssertEqual(resolved.byID.count, 4)
            XCTAssertTrue(resolved.includes(left.id, in: chosen) && resolved.includes(right.id, in: chosen))
            XCTAssertThrowsError(try review.validate(graph: resolved, current: current, cursor: left))
            let old = try await journal.content(XCTUnwrap(resolved.byID[left.id]))
            let other = try await journal.content(XCTUnwrap(resolved.byID[right.id]))
            XCTAssertEqual(old.header.drafts["trial-team"], "offline-a")
            XCTAssertTrue(other.header.drafts.isEmpty)
            let unchanged = try await journal.backup(b.pack(b.reopen()), cursor: right, graph: resolved)
            XCTAssertEqual(unchanged, right)
        default: throw HistoryIssue.invalid
        }
    }
}
