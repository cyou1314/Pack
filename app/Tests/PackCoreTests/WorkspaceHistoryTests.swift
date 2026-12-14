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
        drive.catalog.append(try XCTUnwrap(drive.catalog.last))
        let dedup = try await stream.list()
        XCTAssertEqual(dedup.versions.count, 1)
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
        let same = try await history.backup(sanitized, cursor: restored, graph: history.list())
        XCTAssertEqual(same.id, base.id)
        XCTAssertEqual(drive.catalog.count, 3)
        let changed = try await history.backup(sample("edited", message: "paused"), cursor: same, graph: history.list())
        XCTAssertNotEqual(changed.id, same.id)
    }
}
