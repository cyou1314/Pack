import CryptoKit
import Foundation
import PackCore
import XCTest
@testable import PackApp

private final class CoordinatorDrive: HistoryTransport {
    let historySubject = "test-subject"
    let root = PackDrive.File(id: "root", name: "journal-" + String(repeating: "a", count: 32),
                              appProperties: ["kind": "journal-v2"], createdTime: nil)
    var data = ["root": Data(repeating: 15, count: 32)]
    var catalog = [PackDrive.File]()
    var listingError: Error?
    var loseAck = false
    var afterBlockPersisted: (@MainActor () async -> Void)?
    var listings = 0
    var appends = 0

    func versions(in namespace: String) async throws -> [PackDrive.File] {
        listings += 1
        if let listingError { throw listingError }
        return catalog.filter { $0.appProperties?["app"] == namespace }
    }

    func readHistory(_ id: String, limit: Int) async throws -> Data {
        guard let bytes = data[id], bytes.count <= limit else { throw HistoryIssue.missing }
        return bytes
    }

    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String {
        appends += 1
        let id = "file-\(catalog.count)"
        data[id] = bytes
        var metadata = tags
        metadata["app"] = namespace
        catalog.append(.init(id: id, name: name, appProperties: metadata, createdTime: nil))
        if tags["kind"] == "block-v2" { await afterBlockPersisted?() }
        if loseAck && tags["kind"] == "revision-v2" { throw URLError(.networkConnectionLost) }
        return id
    }
}

final class WorkspaceCoordinatorTests: XCTestCase {
    private func snapshot(_ draft: String? = nil) throws -> HistoryContent {
        let header = WorkspaceHeader(id: String(repeating: "d", count: 32),
                                     drafts: draft.map { ["main": $0] } ?? [:], seen: [:],
                                     room: "main", repository: nil)
        var data = try JSONEncoder().encode(header)
        data.append(10)
        data.append(Data(#"{"schema":1,"agents":{},"tables":{"rooms":[],"messages":[],"tasks":[],"skills":[],"collaboration_room_extensions":[],"member_memory":[],"attachments":[]}}"#.utf8))
        return try HistoryContent(export: data)
    }

    @MainActor
    func testRealCoordinatorOfflineDelayAndUnacknowledgedManifestMustBeRechecked() async throws {
        let key = "pack-test-history-" + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        var tick: Double = 100
        let coordinator = HistoryCoordinator(preferences: PackPreferences(launch: .regular, store: store), uptime: { tick })
        let drive = CoordinatorDrive()
        let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
        let content = try snapshot()
        var exports = 0
        @MainActor func run(_ scheduled: Bool) async {
            await coordinator.runBackup(journal, scheduled: scheduled, validate: {}, snapshot: {
                exports += 1
                XCTAssertEqual(coordinator.health.phase, .syncing)
                return content
            })
        }
        await run(true)
        XCTAssertEqual(drive.listings, 0)
        drive.listingError = URLError(.notConnectedToInternet)
        await run(false)
        XCTAssertTrue(coordinator.status.contains("离线"))
        XCTAssertEqual(coordinator.health.phase, .waiting(reason: .network, failures: 1, retryAt: 115))
        XCTAssertTrue(coordinator.automatic)
        tick = 114
        await run(true)
        XCTAssertEqual(drive.listings, 1)
        XCTAssertEqual(exports, 0)
        tick = 115
        drive.listingError = nil
        drive.loseAck = true
        await run(true)
        XCTAssertEqual(exports, 1)
        XCTAssertEqual(drive.catalog.count, 3)
        XCTAssertNil(coordinator.cursor)
        XCTAssertTrue(coordinator.requiresCheck)
        XCTAssertTrue(coordinator.status.contains("不会自动重传"))
        XCTAssertFalse(coordinator.automatic)
        tick = 900
        await run(true)
        await run(false)
        XCTAssertEqual(drive.listings, 2)
        XCTAssertEqual(exports, 1)
        try await coordinator.recheckListing(journal, validate: {})
        XCTAssertEqual(coordinator.graph?.versions.count, 1)
        XCTAssertNil(coordinator.cursor)
        XCTAssertEqual(coordinator.health.phase, .disabled)
        XCTAssertEqual(drive.catalog.count, 3)
        await run(true)
        XCTAssertEqual(exports, 1)
        await run(false) // explicit approval; find existing immutable revision
        XCTAssertNotNil(coordinator.cursor)
        XCTAssertEqual(coordinator.health.phase, .ready)
        XCTAssertEqual(drive.catalog.count, 3)
        XCTAssertEqual(exports, 2)
        coordinator.stop()
        print("PASS sync coordinator: offline GET backoff, lost manifest ACK paused, read-only retry, one revision")
    }

    @MainActor
    func testKnownWriteCapacityRefusalDoesNotMarkUploadUncertain() async throws {
        @MainActor func exercise(previousUncertainty: Bool) async throws {
            let key = "pack-test-write-cap-" + UUID().uuidString
            let store = try XCTUnwrap(UserDefaults(suiteName: key))
            defer { store.removePersistentDomain(forName: key) }
            let coordinator = HistoryCoordinator(preferences: PackPreferences(launch: .regular, store: store))
            let drive = CoordinatorDrive()
            let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
            let original = try snapshot("kept backup")
            let cursor = try await journal.backup(original, cursor: nil, graph: journal.list())
            coordinator.save(cursor, journal)
            if previousUncertainty {
                drive.loseAck = true
                let unknown = try snapshot("earlier lost response")
                await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: { unknown })
                drive.loseAck = false
                XCTAssertTrue(coordinator.possibleUnconfirmedWrites)
                XCTAssertTrue(coordinator.requiresCheck)
                try await coordinator.recheckListing(journal, validate: {})
            }

            let exemplar = try XCTUnwrap(drive.catalog.first { $0.name == cursor.id })
            let exemplarBytes = try XCTUnwrap(drive.data[exemplar.id])
            let revisions = drive.catalog.filter { $0.appProperties?["kind"] == "revision-v2" }.count
            // Physical copies keep the same valid signed revision and each
            // distinct Drive ID counts toward the real catalog write limit.
            for index in revisions..<HistoryGraph.writeLimit {
                let copy = PackDrive.File(id: "cap-copy-\(index)", name: exemplar.name,
                    appProperties: exemplar.appProperties, createdTime: nil)
                drive.catalog.append(copy)
                drive.data[copy.id] = exemplarBytes
            }
            let appends = drive.appends
            let ids = drive.catalog.map(\.id)
            let bytes = drive.data
            let fresh = try snapshot("brand new edit")
            await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: { fresh })
            XCTAssertEqual(drive.appends, appends, "not even an attempted write can cross the capacity guard")
            XCTAssertEqual(drive.catalog.map(\.id), ids)
            XCTAssertEqual(drive.data, bytes)
            XCTAssertEqual(coordinator.cursor, cursor)
            XCTAssertEqual(coordinator.health.phase, .disabled)
            XCTAssertFalse(coordinator.automatic)
            XCTAssertFalse(coordinator.requiresCheck, "a known refusal must not lock out existing versions")
            XCTAssertEqual(coordinator.possibleUnconfirmedWrites, previousUncertainty)
            XCTAssertTrue(coordinator.status.contains("本次未上传快照"))
            XCTAssertEqual(coordinator.status.contains("此前的上传结果仍需核对"), previousUncertainty)

            let visible = try XCTUnwrap(coordinator.graph)
            XCTAssertEqual(visible.recordCount, HistoryGraph.writeLimit)
            let retained = try await journal.content(XCTUnwrap(visible.byID[cursor.id]))
            XCTAssertEqual(retained.header.drafts, original.header.drafts)
            let listings = drive.listings
            await coordinator.runBackup(journal, scheduled: true, validate: {}, snapshot: {
                XCTFail("a capacity refusal must not schedule another attempt")
                return fresh
            })
            XCTAssertEqual(drive.listings, listings)
            XCTAssertEqual(drive.appends, appends)
        }
        try await exercise(previousUncertainty: false)
        try await exercise(previousUncertainty: true)
    }

    @MainActor
    func testResolveKnownCapacityRaceDoesNotInventAnUnconfirmedUpload() async throws {
        @MainActor func exercise(previousUncertainty: Bool) async throws {
            let key = "pack-test-resolve-cap-" + UUID().uuidString
            let store = try XCTUnwrap(UserDefaults(suiteName: key))
            defer { store.removePersistentDomain(forName: key) }
            let coordinator = HistoryCoordinator(preferences: PackPreferences(launch: .regular, store: store))
            let drive = CoordinatorDrive()
            let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
            let original = try snapshot("original")
            let baseline = try await journal.backup(original, cursor: nil, graph: journal.list())
            let current = try snapshot("local")
            let cursor = try await journal.backup(current, cursor: baseline, graph: journal.list())
            coordinator.save(cursor, journal)

            if previousUncertainty {
                drive.loseAck = true
                let other = try snapshot("earlier lost acknowledgment")
                await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: { other })
                drive.loseAck = false
                XCTAssertTrue(coordinator.possibleUnconfirmedWrites)
                try await coordinator.recheckListing(journal, validate: {})
            }

            let exemplar = try XCTUnwrap(drive.catalog.first { $0.name == cursor.id })
            let bytes = try XCTUnwrap(drive.data[exemplar.id])
            func copy(_ index: Int) {
                let id = "resolve-cap-copy-\(index)"
                drive.catalog.append(.init(id: id, name: exemplar.name, appProperties: exemplar.appProperties,
                                           createdTime: nil))
                drive.data[id] = bytes
            }
            let revisions = drive.catalog.filter { $0.appProperties?["kind"] == "revision-v2" }.count
            for index in revisions..<(HistoryGraph.writeLimit - 1) { copy(index) }
            let previewGraph = try await journal.list()
            XCTAssertEqual(previewGraph.recordCount, HistoryGraph.writeLimit - 1)
            let preview = try await journal.review(baseline.id, graph: previewGraph, local: current, cursor: cursor)
            XCTAssertTrue(preview.protected)

            copy(HistoryGraph.writeLimit - 1)
            let latest = try await journal.list()
            XCTAssertEqual(latest.tips, previewGraph.tips)
            XCTAssertTrue(latest.preservesCatalog(previewGraph))
            let appends = drive.appends
            let originalIDs = drive.catalog.map(\.id)
            let originalData = drive.data
            try await coordinator.resolveReviewedVersion(preview, stream: journal, latest: latest,
                                                         current: current, validate: {})
            XCTAssertEqual(drive.appends, appends)
            XCTAssertEqual(drive.catalog.map(\.id), originalIDs)
            XCTAssertEqual(drive.data, originalData)
            XCTAssertEqual(coordinator.cursor, cursor)
            XCTAssertFalse(coordinator.requiresCheck)
            XCTAssertEqual(coordinator.possibleUnconfirmedWrites, previousUncertainty)
            XCTAssertTrue(coordinator.status.contains("本次未写入云端"))
            XCTAssertEqual(coordinator.status.contains("此前的上传结果仍需核对"), previousUncertainty)
            let kept = try XCTUnwrap(coordinator.graph)
            XCTAssertEqual(kept.recordCount, HistoryGraph.writeLimit)
            XCTAssertEqual(kept.tips, previewGraph.tips)
            let recovered = try await journal.content(XCTUnwrap(kept.byID[baseline.id]))
            XCTAssertEqual(recovered.header.drafts, original.header.drafts)
        }
        try await exercise(previousUncertainty: false)
        try await exercise(previousUncertainty: true)
    }

    @MainActor
    func testResolveLostManifestAcknowledgmentStillRequiresReadOnlyRecheck() async throws {
        let key = "pack-test-resolve-ack-" + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let coordinator = HistoryCoordinator(preferences: PackPreferences(launch: .regular, store: store))
        let drive = CoordinatorDrive()
        let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
        let baseline = try await journal.backup(snapshot("original"), cursor: nil, graph: journal.list())
        let current = try snapshot("local")
        let cursor = try await journal.backup(current, cursor: baseline, graph: journal.list())
        coordinator.save(cursor, journal)
        let latest = try await journal.list()
        let preview = try await journal.review(baseline.id, graph: latest, local: current, cursor: cursor)
        let appends = drive.appends
        drive.loseAck = true
        do {
            try await coordinator.resolveReviewedVersion(preview, stream: journal, latest: latest,
                                                         current: current, validate: {})
            XCTFail("an actual manifest acknowledgment loss must not be described as zero writes")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        XCTAssertEqual(drive.appends, appends + 1, "rollback can reuse the selected revision's blocks")
        XCTAssertEqual(coordinator.cursor, cursor)
        XCTAssertTrue(coordinator.requiresCheck)
        XCTAssertTrue(coordinator.possibleUnconfirmedWrites)
        drive.loseAck = false
        try await coordinator.recheckListing(journal, validate: {})
        XCTAssertEqual(drive.appends, appends + 1)
        XCTAssertFalse(coordinator.requiresCheck)
        XCTAssertTrue(coordinator.possibleUnconfirmedWrites)
    }

    @MainActor
    func testRetentionReadRecheckPinsBothBranchesAndPhysicalCopies() async throws {
        let key = "pack-test-retention-" + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let coordinator = HistoryCoordinator(preferences: PackPreferences(launch: .regular, store: store))
        let drive = CoordinatorDrive()
        let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
        let original = try snapshot("common")
        let base = try await journal.backup(original, cursor: nil, graph: journal.list())
        let selected = try await journal.backup(snapshot("local"), cursor: base, graph: journal.list())
        let remote = try await journal.backup(snapshot("offline edit elsewhere"), cursor: base, graph: journal.list())
        coordinator.save(selected, journal)
        let outside = try XCTUnwrap(drive.catalog.first { $0.name == remote.id })
        let copied = PackDrive.File(id: "duplicate-physical-file", name: outside.name,
                                    appProperties: outside.appProperties, createdTime: nil)
        drive.catalog.append(copied)
        drive.data[copied.id] = try XCTUnwrap(drive.data[outside.id])
        try await coordinator.refreshListing(journal, validate: {})
        func plan() throws -> WorkspaceRetentionPlan {
            WorkspaceRetentionPlan(graph: try XCTUnwrap(coordinator.graph), cursor: coordinator.cursor,
                review: coordinator.review, busy: coordinator.busy, needsCheck: coordinator.requiresCheck,
                possibleUnconfirmedWrites: coordinator.possibleUnconfirmedWrites)
        }
        let known = try plan()
        XCTAssertEqual(known.versions, 3)
        XCTAssertEqual(known.branches, 2)
        XCTAssertEqual(known.ancestors, 1)
        XCTAssertEqual(known.repeatedRecords, 1)
        XCTAssertEqual(known.estimatedSlots, HistoryGraph.writeLimit - 4)

        let records = drive.catalog
        let files = drive.data
        drive.catalog.removeAll { $0.id == copied.id }
        let paging = try await journal.list()
        XCTAssertEqual(paging.tips, [selected.id, remote.id])
        XCTAssertEqual(paging.byID.count, known.versions)
        do {
            try await coordinator.refreshListing(journal, validate: {})
            XCTFail("same logical heads may not hide a previously seen physical record")
        } catch HistoryIssue.changed {}
        XCTAssertEqual(try plan().state, .needsCheck)
        XCTAssertNil(try plan().estimatedSlots)
        XCTAssertEqual(coordinator.cursor, selected)

        // Reappearance under a different file ID does not reestablish the old
        // receipt, even if logical topology and number of records now match.
        drive.catalog.append(.init(id: "replacement-file", name: copied.name,
                                   appProperties: copied.appProperties, createdTime: nil))
        let replacement = try await journal.list()
        XCTAssertEqual(replacement.recordCount, 4)
        do {
            try await coordinator.recheckListing(journal, validate: {})
            XCTFail("replacing a known physical copy cannot acknowledge it")
        } catch HistoryIssue.changed {}
        XCTAssertNil(try plan().estimatedSlots)
        XCTAssertFalse(coordinator.automatic)

        drive.catalog = Array(records.reversed())
        try await coordinator.recheckListing(journal, validate: {})
        XCTAssertEqual(try plan().estimatedSlots, known.estimatedSlots)
        XCTAssertEqual(coordinator.cursor, selected)
        XCTAssertEqual(drive.data, files, "refresh and recheck must be read-only and must not publish")
        XCTAssertEqual(drive.catalog.map(\.id), Array(records.map(\.id).reversed()))

        // A lost write receipt keeps the last pinned catalog. A fresh complete
        // listing may restore an estimate, but must not imply no old writes.
        let local = try snapshot("unconfirmed")
        drive.loseAck = true
        await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: { local })
        XCTAssertEqual(try plan().state, .needsCheck)
        XCTAssertTrue(try plan().possibleUnconfirmedWrites)
        XCTAssertNil(try plan().estimatedSlots)
        let acknowledged = drive.catalog
        let acknowledgedBytes = drive.data
        drive.loseAck = false
        try await coordinator.recheckListing(journal, validate: {})
        XCTAssertTrue(try plan().possibleUnconfirmedWrites)
        XCTAssertTrue(try plan().detail.contains("不能证明未发布分块不存在"))
        XCTAssertEqual(coordinator.cursor, selected, "readonly recheck cannot move a local baseline")
        XCTAssertFalse(coordinator.automatic)
        XCTAssertEqual(drive.data, acknowledgedBytes)
        XCTAssertEqual(drive.catalog.map(\.id), acknowledged.map(\.id))
        for version in [base, selected, remote] {
            let graph = try XCTUnwrap(coordinator.graph)
            let entry = try XCTUnwrap(graph.byID[version.id])
            let content = try await journal.content(entry)
            XCTAssertEqual(try content.baseline(), version.baseline)
        }
        print("PASS retention entry: fork, base, duplicate receipt, lost ACK and offline revisions preserved; incomplete list blocks estimate; read-only recheck never writes")
    }

    @MainActor
    func testCoordinatorNeverRetriesHubExportOrPublishesAfterStop() async throws {
        let drive = CoordinatorDrive()
        let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
        let content = try snapshot()
        let coordinator = HistoryCoordinator()
        await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: {
            throw URLError(.timedOut)
        })
        XCTAssertFalse(coordinator.automatic)
        XCTAssertTrue(coordinator.requiresCheck)
        coordinator.stop()
        await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: {
            coordinator.stop()
            return content
        })
        XCTAssertEqual(coordinator.health.phase, .disabled)
        XCTAssertEqual(coordinator.status, "")
        XCTAssertNil(coordinator.cursor)
        XCTAssertTrue(drive.catalog.isEmpty)
    }

    @MainActor
    func testStoppedBackupDoesNotPublishAfterLateBlockReceiptOrRestart() async throws {
        let key = "pack-test-sync-restart-" + UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { store.removePersistentDomain(forName: key) }
        let prefs = PackPreferences(launch: .regular, store: store)
        let drive = CoordinatorDrive()
        let journal = try await WorkspaceHistory(drive: drive, root: drive.root)
        let coordinator = HistoryCoordinator(preferences: prefs)
        let local = try snapshot("fixture pending write")

        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var release: CheckedContinuation<Void, Never>?
        var touched = 0
        drive.afterBlockPersisted = {
            touched += 1
            guard touched == 1 else { return } // A regression must not park a second write.
            await withCheckedContinuation { continuation in
                release = continuation
                entered.continuation.yield(())
            }
        }
        let operation = Task { @MainActor in
            // If production never reaches the write, finish the stream so the
            // test fails rather than waiting indefinitely for the missing mark.
            defer { entered.continuation.finish() }
            await coordinator.runBackup(journal, scheduled: false, validate: {}, snapshot: { local })
        }
        var progress = entered.stream.makeAsyncIterator()
        guard await progress.next() != nil, let receipt = release else {
            await operation.value
            drive.afterBlockPersisted = nil
            XCTFail("the first simulated cloud write did not park its reply")
            return
        }
        XCTAssertEqual(coordinator.health.phase, .syncing)
        XCTAssertEqual(drive.catalog.count, 1)
        XCTAssertTrue(drive.catalog.first.flatMap { drive.data[$0.id] }.map { !$0.isEmpty } ?? false)

        // Match the two parts of the production stop before letting the fake
        // server return success. A committed block may remain an orphan, but
        // a delayed response is not new permission to write or update state.
        coordinator.stop()
        operation.cancel()
        release = nil
        receipt.resume()
        await operation.value
        drive.afterBlockPersisted = nil

        XCTAssertEqual(touched, 1)
        XCTAssertEqual(drive.catalog.compactMap { $0.appProperties?["kind"] }, ["block-v2"])
        XCTAssertEqual(coordinator.health.phase, .disabled)
        XCTAssertFalse(coordinator.automatic)
        XCTAssertNil(coordinator.cursor)

        let reopened = HistoryCoordinator(preferences: prefs)
        let entries = drive.catalog.map(\.id)
        let data = drive.data
        try await reopened.refreshListing(journal, validate: {})
        XCTAssertEqual(reopened.graph?.versions.count, 0)
        XCTAssertFalse(reopened.automatic)
        XCTAssertNil(reopened.cursor)
        let listings = drive.listings
        await reopened.runBackup(journal, scheduled: true, validate: {}, snapshot: {
            XCTFail("reconnection must not schedule a new local export")
            return local
        })
        XCTAssertEqual(drive.listings, listings)
        XCTAssertEqual(drive.catalog.map(\.id), entries)
        XCTAssertEqual(drive.data, data)
    }

    @MainActor
    func testLegacyHandoffListIsReadOnlyApprovalIsSingleUseAndLosingAckDoesNotReplay() async throws {
        let identity = GoogleIdentity(subject: "fixture", email: "a@example.test", token: "test-token",
                                      expires: Date().addingTimeInterval(3600))
        let renewal = GoogleLoginRenewal(clientID: identity.clientID, subject: identity.subject,
            epoch: identity.epoch, identity: identity, exchange: { _ in throw GoogleConnectionError.login },
            save: { _ in XCTFail("unexpected save") }, invalidated: { _, _ in XCTFail("unexpected invalidation") })
        let cipher = GoogleRoomCipher(subject: identity.subject, secret: .init())
        let existing = PackDrive.File(id: "mac-id", name: "Studio 2",
            appProperties: ["kind": "mac-v1", "key": cipher.publicKey.base64EncodedString()], createdTime: nil)
        var catalog = [PackDrive.File]()
        var writes = 0
        let service = PackDrive(identity: identity, cipher: cipher, renewal: renewal) { request, _ in
            if request.httpMethod == "POST" {
                writes += 1
                XCTAssertTrue(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("Studio 2"))
                catalog = [existing]
                throw URLError(.networkConnectionLost)
            }
            return try JSONEncoder().encode(["files": catalog])
        }
        let directory = GoogleHandoffDirectory()
        _ = try await directory.list(service) { true }
        _ = try await directory.list(service) { true }
        XCTAssertEqual(directory.state, .absent)
        XCTAssertEqual(writes, 0)
        XCTAssertNil(directory.prepare(service, alias: "not\nsafe"))
        let stale = try XCTUnwrap(directory.prepare(service, alias: "Studio 1"))
        let offer = try XCTUnwrap(directory.prepare(service, alias: "Studio 2"))
        do {
            _ = try await directory.register(stale, service: service) { true }
            XCTFail("obsolete approval")
        } catch { XCTAssertEqual(writes, 0) }
        do {
            _ = try await directory.register(offer, service: service) { true }
            XCTFail("missing acknowledgement")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        XCTAssertEqual(directory.state, .unknown)
        XCTAssertNil(directory.prepare(service, alias: "Studio 2"))
        _ = try await directory.list(service) { true }
        XCTAssertEqual(directory.state, .listed("Studio 2"))
        do {
            _ = try await directory.register(offer, service: service) { true }
            XCTFail("replayed approval")
        } catch { XCTAssertEqual(writes, 1) }
        directory.clear()
        XCTAssertEqual(directory.state, .unknown)
        XCTAssertEqual(catalog.count, 1)
        _ = try await directory.list(service) { true }
        XCTAssertEqual(directory.state, .listed("Studio 2"))
        XCTAssertEqual(writes, 1)
        print("PASS handoff directory: list-only refresh; one approval, one POST, lost ACK rechecked, legacy preserved")
    }
}
