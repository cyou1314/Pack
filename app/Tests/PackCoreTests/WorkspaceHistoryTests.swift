import Foundation
import XCTest
@testable import PackApp

private final class JournalDrive: HistoryTransport {
    var historySubject = "synthetic-account"
    let root = PackDrive.File(id: "space", name: "journal-" + String(repeating: "c", count: 32),
                              appProperties: ["kind": "journal-v2"], createdTime: nil)
    var storage = ["space": Data(repeating: 42, count: 32)]
    var catalog = [PackDrive.File]()
    var loseManifestAck = false
    var interruptBeforeManifest = false

    func versions(in namespace: String) async throws -> [PackDrive.File] {
        catalog.filter { $0.appProperties?["app"] == namespace }
    }

    func readHistory(_ id: String, limit: Int) async throws -> Data {
        guard let data = storage[id], data.count <= limit else { throw HistoryIssue.missing }
        return data
    }

    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String {
        let revision = tags["kind"] == "revision-v2"
        if revision && interruptBeforeManifest { throw HistoryIssue.changed }
        let id = "file-\(catalog.count)"
        var properties = tags
        properties["app"] = namespace
        storage[id] = bytes
        catalog.append(.init(id: id, name: name, appProperties: properties, createdTime: nil))
        if revision && loseManifestAck { throw HistoryIssue.changed }
        return id
    }
}

final class WorkspaceHistoryTests: XCTestCase {
    private func sample(_ draft: String?, message: String = "one") throws -> HistoryContent {
        let header = WorkspaceHeader(id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                                     drafts: draft.map { ["main": $0] } ?? [:], seen: ["main": 1],
                                     room: "main", repository: nil)
        let tables: [String: [[String: String]]] = [
            "rooms": [[:]], "messages": [["body": message]], "tasks": [], "skills": [],
            "collaboration_room_extensions": [], "member_memory": [], "attachments": []
        ]
        let body: [String: Any] = ["schema": 1, "agents": [String: String](), "tables": tables]
        var raw = try JSONEncoder().encode(header)
        raw.append(10)
        raw.append(try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
        return try HistoryContent(export: raw)
    }

    private func fails<T>(_ action: () async throws -> T, line: UInt = #line) async {
        do {
            _ = try await action()
            XCTFail("Expected rejection", line: line)
        } catch { }
    }

    @MainActor
    func testReopeningTrialWindowKeepsOneWriterAndDismissalInvalidatesPendingInspection() {
        let session = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/synthetic"),
                                              id: String(repeating: "c", count: 32))
        let trial = PackWindowState(launch: .trial(session))
        let original = trial.forWindow()
        original.roomDrafts = ["main": "unsent"]
        XCTAssertTrue(trial.forWindow() === original)
        XCTAssertEqual(trial.forWindow().roomDrafts["main"], "unsent")
        let regular = PackWindowState(launch: .regular)
        XCTAssertFalse(regular.forWindow() === regular.forWindow())
        let coordinator = HistoryCoordinator()
        let pending = coordinator.inspectionTicket()
        XCTAssertTrue(coordinator.acceptsInspection(pending))
        coordinator.dismissReview()
        XCTAssertFalse(coordinator.acceptsInspection(pending))
        XCTAssertTrue(coordinator.acceptsInspection(coordinator.inspectionTicket()))
        coordinator.stop()
    }

    func testRandomTicketsAreNotChangesAndOnlyChangedBlocksAreUploaded() async throws {
        let drive = JournalDrive()
        let stream = try await WorkspaceHistory(drive: drive, root: drive.root)
        let first = try await stream.backup(sample("private-draft"), cursor: nil, graph: stream.list())
        XCTAssertEqual(drive.catalog.count, 3)
        XCTAssertTrue(drive.storage.values.allSatisfy { $0.range(of: Data("private-draft".utf8)) == nil })
        let same = try await stream.backup(sample("private-draft"), cursor: first, graph: stream.list())
        XCTAssertEqual(same, first)
        XCTAssertEqual(drive.catalog.count, 3)
        let second = try await stream.backup(sample("edited"), cursor: first, graph: stream.list())
        XCTAssertEqual(drive.catalog.count, 5)
        let graph = try await stream.list()
        XCTAssertEqual(graph.tips, [second.id])
        let preview = try await stream.review(second.id, graph: graph, local: sample("private-draft"), cursor: first)
        XCTAssertTrue(preview.draftOnly)
        XCTAssertEqual(preview.content.header.drafts["main"], "edited")
        XCTAssertThrowsError(try preview.validate(graph: graph, current: sample("racing"), cursor: first))
        let altered = try await stream.review(second.id, graph: graph, local: sample("edited", message: "two"), cursor: first)
        XCTAssertFalse(altered.draftOnly)
    }

    func testOfflineEditEditAndDeleteEditBothSurviveAndRollbackIsANewRevision() async throws {
        for secondDraft in ["offline-b", nil] as [String?] {
            let drive = JournalDrive()
            let a = try await WorkspaceHistory(drive: drive, root: drive.root)
            let b = try await WorkspaceHistory(drive: drive, root: drive.root)
            let start = try await a.backup(sample("base"), cursor: nil, graph: a.list())
            let offline = try await a.list()
            let left = try await a.backup(sample("offline-a"), cursor: start, graph: offline)
            let right = try await b.backup(sample(secondDraft), cursor: start, graph: offline)
            let conflict = try await a.list()
            XCTAssertEqual(conflict.tips, [left.id, right.id])
            let theirs = try await a.review(right.id, graph: conflict, local: sample("offline-a"), cursor: left)
            XCTAssertFalse(theirs.draftOnly)
            XCTAssertEqual(theirs.content.header.drafts["main"], secondDraft)
            let rollback = try await a.review(start.id, graph: conflict, local: sample("offline-a"), cursor: left)
            await fails { try await a.resolve(rollback, graph: conflict, current: self.sample("new edit"), cursor: left) }
            let count = drive.catalog.count
            let restored = try await a.resolve(rollback, graph: conflict, current: sample("offline-a"), cursor: left)
            XCTAssertEqual(drive.catalog.count, count + 1)
            let graph = try await b.list()
            XCTAssertEqual(graph.tips, [restored])
            XCTAssertEqual(graph.byID.count, 4)
            XCTAssertNotEqual(restored, start.id)
            XCTAssertTrue(graph.includes(left.id, in: restored))
            XCTAssertTrue(graph.includes(right.id, in: restored))
            let check = try await b.review(restored, graph: graph, local: sample(secondDraft), cursor: right)
            XCTAssertEqual(check.content.header.drafts["main"], "base")
            await fails { try await a.resolve(rollback, graph: graph, current: self.sample("offline-a"), cursor: left) }
            let unchanged = try await b.backup(sample(secondDraft), cursor: right, graph: graph)
            XCTAssertEqual(unchanged, right)
            XCTAssertEqual(drive.catalog.count, count + 1)
        }
    }


    // Two writers share a journal; a commit receipt can be lost even when the
    // manifest is durable. A retry must not choose the other writer's newer tip.
    func testLostManifestAckThenSiblingPublishAndClientRestartPreserveBothDrafts() async throws {
        let drive = JournalDrive()
        let firstClient = try await WorkspaceHistory(drive: drive, root: drive.root)
        let otherClient = try await WorkspaceHistory(drive: drive, root: drive.root)
        let original = try sample("base")
        let a = try sample("A offline draft")
        let b = try sample("B offline draft")
        let base = try await firstClient.backup(original, cursor: nil, graph: firstClient.list())
        let oldGraph = try await otherClient.list()

        drive.loseManifestAck = true
        do {
            _ = try await firstClient.backup(a, cursor: base, graph: oldGraph)
            XCTFail("The fixture must drop the receipt AFTER manifest publication")
            return
        } catch HistoryIssue.changed {
            // Expected synthetic transport error; do not swallow other failures.
        }
        drive.loseManifestAck = false
        let afterLostAck = try await otherClient.list()
        let aID = try XCTUnwrap(afterLostAck.tips.first)
        XCTAssertEqual(afterLostAck.tips, [aID])
        XCTAssertNotEqual(aID, base.id)
        XCTAssertEqual(afterLostAck.byID[aID]?.parents, [base.id])

        // B publishes from its original observation, not a rebase onto A.
        let bCursor = try await otherClient.backup(b, cursor: base, graph: oldGraph)
        let beforeRetry = try await otherClient.list()
        XCTAssertEqual(beforeRetry.tips, [aID, bCursor.id])
        XCTAssertEqual(beforeRetry.byID.count, 3)
        let physicalFiles = drive.catalog.map(\.id)
        let storedBytes = drive.storage

        // A has no returned cursor. A fresh client retries from the old base.
        let fresh = try await WorkspaceHistory(drive: drive, root: drive.root)
        let retried = try await fresh.backup(a, cursor: base, graph: fresh.list())
        XCTAssertEqual(retried.id, aID)
        let final = try await fresh.list()
        XCTAssertEqual(final.tips, beforeRetry.tips)
        XCTAssertEqual(final.byID.count, 3)
        XCTAssertEqual(final.byID[bCursor.id]?.parents, [base.id])
        for (id, expected) in [(base.id, original), (aID, a), (bCursor.id, b)] {
            let version = try XCTUnwrap(final.byID[id])
            let restored = try await fresh.content(version)
            XCTAssertEqual(try restored.encode(), try expected.encode())
        }
        XCTAssertEqual(drive.catalog.map(\.id), physicalFiles, "No new block or manifest")
        XCTAssertEqual(drive.storage, storedBytes, "No existing bytes changed")
    }

    func testIncompleteBackupLostAckAndDuplicateListing() async throws {
        let drive = JournalDrive()
        let stream = try await WorkspaceHistory(drive: drive, root: drive.root)
        drive.interruptBeforeManifest = true
        await fails { try await stream.backup(self.sample("work"), cursor: nil, graph: stream.list()) }
        let unfinished = try await stream.list()
        XCTAssertTrue(unfinished.versions.isEmpty)
        drive.interruptBeforeManifest = false
        drive.loseManifestAck = true
        await fails { try await stream.backup(self.sample("work"), cursor: nil, graph: stream.list()) }
        drive.loseManifestAck = false
        let count = drive.catalog.count
        let retry = try await stream.backup(sample("work"), cursor: nil, graph: stream.list())
        XCTAssertEqual(drive.catalog.count, count)
        let same = try XCTUnwrap(drive.catalog.last)
        let duplicate = PackDrive.File(id: "duplicate-manifest", name: same.name,
                                       appProperties: same.appProperties, createdTime: same.createdTime)
        drive.storage[duplicate.id] = drive.storage[same.id]
        drive.catalog.append(duplicate)
        let dedup = try await stream.list()
        XCTAssertEqual(dedup.recordCount, 2)
        XCTAssertEqual(dedup.versions.count, 1)
        drive.catalog.append(same)
        await fails { try await stream.list() }
        XCTAssertEqual(dedup.tips, [retry.id])
    }

    func testWrongAccountCorruptionAndMissingParentsFailClosed() async throws {
        let drive = JournalDrive()
        let stream = try await WorkspaceHistory(drive: drive, root: drive.root)
        let base = try await stream.backup(sample("private"), cursor: nil, graph: stream.list())
        let first = try await stream.list()
        let revision = try XCTUnwrap(first.byID[base.id])
        drive.historySubject = "unrelated-account"
        let wrong = try await WorkspaceHistory(drive: drive, root: drive.root)
        await fails { try await wrong.list() }
        await fails { try await wrong.content(revision) }
        drive.historySubject = "synthetic-account"
        let manifest = try await stream.manifest(revision)
        let file = try XCTUnwrap(manifest.parts.last?.file)
        let original = try XCTUnwrap(drive.storage[file])
        var corrupt = original
        corrupt[0] ^= 1
        drive.storage[file] = corrupt
        await fails { try await stream.content(revision) }
        await fails { try await stream.backup(self.sample("edited"), cursor: base, graph: first) }
        drive.storage[file] = nil
        await fails { try await stream.content(revision) }
        drive.storage[file] = original
        _ = try await stream.backup(sample("edited"), cursor: base, graph: first)
        drive.catalog.removeAll { $0.id == revision.file.id }
        await fails { try await stream.list() }
        let cycle = HistoryVersion(id: base.id, parents: [base.id], file: revision.file)
        XCTAssertThrowsError(try HistoryGraph([cycle]))
    }

    func testDuplicateAndConcurrentPublicationHeadroomStaysReadableAtCap() async throws {
        let drive = JournalDrive()
        let history = try await WorkspaceHistory(drive: drive, root: drive.root)
        let value = try sample("existing")
        let first = try await history.backup(value, cursor: nil, graph: history.list())
        let original = try await history.list()
        let entry = try XCTUnwrap(original.byID[first.id])
        let full = try HistoryGraph(Array(repeating: entry, count: HistoryGraph.writeLimit + 1))
        let retry = try await history.backup(value, cursor: nil, graph: full)
        XCTAssertEqual(first, retry)
        let recovered = try await history.content(entry)
        XCTAssertEqual(recovered.header.drafts["main"], "existing")
        await fails { try await history.backup(self.sample("new"), cursor: first, graph: full) }
        XCTAssertThrowsError(try HistoryGraph(Array(repeating: entry, count: HistoryGraph.readLimit + 1)))
    }

    func testHealthyNewDraftCannotReplaceOnlySurvivingLocalDraft() async throws {
        let drive = JournalDrive()
        let history = try await WorkspaceHistory(drive: drive, root: drive.root)
        let local = try sample("old")
        let first = try await history.backup(local, cursor: nil, graph: history.list())
        let second = try await history.backup(sample("new"), cursor: first, graph: history.list())
        let graph = try await history.list()
        let preview = try await history.review(second.id, graph: graph, local: local, cursor: first)
        XCTAssertTrue(preview.draftOnly)
        let rollback = try await history.review(first.id, graph: graph, local: local, cursor: first)
        let base = try XCTUnwrap(graph.byID[first.id])
        let parts = try await history.manifest(base)
        let header = try XCTUnwrap(parts.parts.first)
        drive.storage[header.file] = nil
        let view = try await history.review(second.id, graph: graph, local: local, cursor: first)
        XCTAssertEqual(view.content.header.drafts["main"], "new")
        XCTAssertFalse(view.protected)
        XCTAssertFalse(view.draftOnly)
        await fails { try await history.verifySafety(first, local: local, graph: graph) }
        await fails { try await history.backup(local, cursor: first, graph: graph) }
        await fails { try await history.resolve(rollback, graph: graph, current: local, cursor: first) }
        XCTAssertEqual(drive.catalog.count, 5)
    }

    func testRemoteEditDuringResolutionInvalidatesFinalManifestPublication() async throws {
        let drive = JournalDrive()
        let history = try await WorkspaceHistory(drive: drive, root: drive.root)
        let local = try sample("local")
        let initial = try await history.backup(sample("start"), cursor: nil, graph: history.list())
        let saved = try await history.backup(local, cursor: initial, graph: history.list())
        let graph = try await history.list()
        let review = try await history.review(initial.id, graph: graph, local: local, cursor: saved)
        let concurrent = try await history.backup(sample("new"), cursor: saved, graph: graph)
        await fails { try await history.resolve(review, graph: graph, current: local, cursor: saved) }
        let latest = try await history.list()
        XCTAssertEqual(latest.tips, [concurrent.id])
        XCTAssertEqual(latest.versions.count, 3)
    }

    func testPublishedBytesAlwaysLeaveRoomForTheJournalMarker() throws {
        let local = try sample("boundary")
        let staged = try local.stageData(ticket: String(repeating: "0", count: 32))
        let extra = staged.count - (try local.encode()).count
        XCTAssertEqual(HistoryContent.portableLimit + extra, WorkspaceArchive.limit)
        XCTAssertNoThrow(try HistoryContent.checkPortableSize(WorkspaceArchive.limit - extra))
        XCTAssertThrowsError(try HistoryContent.checkPortableSize(WorkspaceArchive.limit - extra + 1))
    }

    func testRestoredBaselineUsesSanitizedBodyAndMatchingOperationOnly() async throws {
        let drive = JournalDrive()
        let history = try await WorkspaceHistory(drive: drive, root: drive.root)
        let raw = try sample("a", message: "approval")
        let base = try await history.backup(raw, cursor: nil, graph: history.list())
        let sanitized = try sample("a", message: "paused")
        let ticket = String(repeating: "9", count: 32)
        let staged = try raw.stageData(ticket: ticket)
        var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(staged.prefix(while: { $0 != 10 }))) as? [String: Any])
        XCTAssertEqual(receipt.removeValue(forKey: "journal") as? Bool, true)
        receipt["journalBody"] = WorkspaceHistory.hexDigest(sanitized.body)
        let data = try JSONSerialization.data(withJSONObject: receipt)
        let pending = ["ticket": ticket, "version": base.id]
        XCTAssertThrowsError(try HistoryCursor.restored(receipt: data, applied: "older", pending: pending))
        let restored = try HistoryCursor.restored(receipt: data, applied: ticket, pending: pending)
        try await history.verifySafety(restored, local: sanitized, graph: history.list())
        let wrongDraft = try sample("different", message: "paused")
        let forged = HistoryCursor(id: restored.id, baseline: try wrongDraft.baseline(), imported: true)
        await fails { try await history.verifySafety(forged, local: wrongDraft, graph: history.list()) }
        let same = try await history.backup(sanitized, cursor: restored, graph: history.list())
        XCTAssertEqual(same.id, base.id)
        XCTAssertEqual(drive.catalog.count, 3)
        let changed = try await history.backup(sample("edited", message: "paused"), cursor: same, graph: history.list())
        XCTAssertNotEqual(changed.id, same.id)
    }
}
