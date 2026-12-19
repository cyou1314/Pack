import Foundation
import XCTest
@testable import PackApp

private enum ResolutionLane: String, CaseIterable, Hashable, Sendable {
    case keepLeft, keepRight
}

private enum ResolutionAttempt {
    @TaskLocal static var lane: ResolutionLane?
}

private enum ResolutionFixtureError: Error {
    case invalidTrace
}

private struct PhysicalObject: Equatable, Sendable {
    let name: String
    let namespace: String
    let tags: [String: String]
    let bytes: Data
}

/// An append-only, network-free stand-in. Both writers finish the real
/// final list+validation before either manifest append is allowed to commit.
private actor ConcurrentResolutionDrive: HistoryTransport {
    nonisolated let historySubject = "synthetic-two-reviewers"
    static let root = PackDrive.File(id: "space", name: "journal-" + String(repeating: "f", count: 32),
                                    appProperties: ["kind": "journal-v2"], createdTime: nil)

    private var storage: [String: PhysicalObject] = [:]
    private var before = Set<String>()
    private var expectedParents = [String]()
    private var finalRead = [ResolutionLane: Set<String>]()
    private var poised = Set<ResolutionLane>()
    private var waiting = [ResolutionLane: CheckedContinuation<Void, Error>]()
    private var committed = [ResolutionLane: String]()
    private var barrierOpened = false
    private var armed = false
    private var aborted = false

    func versions(in namespace: String) async throws -> [PackDrive.File] {
        let objects = storage.filter { $0.value.namespace == namespace }
        if let lane = ResolutionAttempt.lane {
            guard armed, !aborted, !barrierOpened, finalRead[lane] == nil, Set(storage.keys) == before
            else { throw ResolutionFixtureError.invalidTrace }
            finalRead[lane] = Set(objects.keys)
        } else if armed {
            throw ResolutionFixtureError.invalidTrace
        }
        return objects.sorted { $0.key < $1.key }.map { id, object in
            var tags = object.tags
            tags["app"] = namespace
            return PackDrive.File(id: id, name: object.name, appProperties: tags, createdTime: nil)
        }
    }

    func readHistory(_ id: String, limit: Int) async throws -> Data {
        if id == "space", limit >= 32 { return Data(repeating: 37, count: 32) }
        guard let record = storage[id], record.bytes.count <= limit else { throw HistoryIssue.missing }
        return record.bytes
    }

    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String {
        let lane = ResolutionAttempt.lane
        if armed {
            guard let lane, !aborted, !barrierOpened, finalRead[lane] != nil,
                  tags["kind"] == "revision-v2", tags["count"] == String(expectedParents.count),
                  expectedParents.enumerated().allSatisfy({ tags["p\($0.offset)"] == $0.element }),
                  poised.insert(lane).inserted, Set(storage.keys) == before
            else { throw ResolutionFixtureError.invalidTrace }
            try await withCheckedThrowingContinuation { (route: CheckedContinuation<Void, Error>) in
                waiting[lane] = route
                if waiting.count == ResolutionLane.allCases.count {
                    barrierOpened = true
                    let routes = Array(waiting.values)
                    waiting.removeAll()
                    for continuation in routes { continuation.resume() }
                }
            }
            guard !aborted, barrierOpened, poised.count == 2, finalRead.count == 2, committed[lane] == nil
            else { throw ResolutionFixtureError.invalidTrace }
        } else if lane != nil {
            throw ResolutionFixtureError.invalidTrace
        }
        let id = "stored-\(storage.count)"
        storage[id] = PhysicalObject(name: name, namespace: namespace, tags: tags, bytes: bytes)
        if let lane { committed[lane] = id }
        return id
    }

    func arm(expectedParents: Set<String>) throws {
        guard !armed, expectedParents.count == 2, finalRead.isEmpty else { throw ResolutionFixtureError.invalidTrace }
        self.expectedParents = expectedParents.sorted()
        before = Set(storage.keys)
        armed = true
    }

    func abort() {
        aborted = true
        let routes = Array(waiting.values)
        waiting.removeAll()
        for route in routes { route.resume(throwing: ResolutionFixtureError.invalidTrace) }
    }

    func requireCommit(_ lane: ResolutionLane) throws {
        guard committed[lane] != nil else { throw ResolutionFixtureError.invalidTrace }
    }

    func finish() throws -> (reads: [ResolutionLane: Set<String>], writes: [ResolutionLane: String]) {
        guard armed, !aborted, barrierOpened, poised.count == 2, committed.count == 2, waiting.isEmpty
        else { throw ResolutionFixtureError.invalidTrace }
        armed = false
        return (finalRead, committed)
    }

    func objectSnapshot() -> [String: PhysicalObject] { storage }
}

final class WorkspaceHistoryResolutionRaceTests: XCTestCase {
    private func example(_ draft: String, message: String) throws -> HistoryContent {
        let header = WorkspaceHeader(id: String(repeating: "a", count: 32), drafts: ["main": draft],
                                     seen: ["main": 1], room: "main", repository: nil)
        let tables: [String: [[String: String]]] = [
            "rooms": [[:]], "messages": [["body": message]], "tasks": [], "skills": [],
            "collaboration_room_extensions": [], "member_memory": [], "attachments": []
        ]
        var raw = try JSONEncoder().encode(header)
        raw.append(10)
        raw.append(try JSONSerialization.data(
            withJSONObject: ["schema": 1, "agents": [String: String](), "tables": tables], options: [.sortedKeys]))
        return try HistoryContent(export: raw)
    }

    func testConcurrentResolutionsAfterFinalReadRemainSiblingManifests() async throws {
        let drive = ConcurrentResolutionDrive()
        let root = ConcurrentResolutionDrive.root
        let writerA = try await WorkspaceHistory(drive: drive, root: root)
        let writerB = try await WorkspaceHistory(drive: drive, root: root)
        let base = try example("draft base", message: "message base")
        let left = try example("left unsent draft", message: "left body")
        let right = try example("right unsent draft", message: "right body")
        XCTAssertNotEqual(try left.encode(), try right.encode())

        let start = try await writerA.backup(base, cursor: nil, graph: writerA.list())
        let shared = try await writerA.list()
        let leftCursor = try await writerA.backup(left, cursor: start, graph: shared)
        let rightCursor = try await writerB.backup(right, cursor: start, graph: shared)
        let split = try await writerA.list()
        let oldTips = Set([leftCursor.id, rightCursor.id])
        XCTAssertEqual(split.tips, oldTips)
        XCTAssertEqual(split.byID.count, 3)
        let choiceA = try await writerA.review(leftCursor.id, graph: split, local: right, cursor: rightCursor)
        let choiceB = try await writerB.review(rightCursor.id, graph: split, local: left, cursor: leftCursor)
        XCTAssertEqual(choiceA.tips, oldTips)
        XCTAssertEqual(choiceB.tips, oldTips)
        XCTAssertTrue(choiceA.protected)
        XCTAssertTrue(choiceB.protected)
        XCTAssertFalse(choiceA.draftOnly)
        XCTAssertFalse(choiceB.draftOnly)
        let beforeObjects = await drive.objectSnapshot()
        try await drive.arm(expectedParents: oldTips)

        let outputs = try await withThrowingTaskGroup(of: (ResolutionLane, String).self) { group in
            group.addTask {
                do {
                    let id = try await ResolutionAttempt.$lane.withValue(.keepLeft) {
                        try await writerA.resolve(choiceA, graph: split, current: right, cursor: rightCursor)
                    }
                    try await drive.requireCommit(.keepLeft)
                    return (.keepLeft, id)
                } catch {
                    await drive.abort()
                    throw error
                }
            }
            group.addTask {
                do {
                    let id = try await ResolutionAttempt.$lane.withValue(.keepRight) {
                        try await writerB.resolve(choiceB, graph: split, current: left, cursor: leftCursor)
                    }
                    try await drive.requireCommit(.keepRight)
                    return (.keepRight, id)
                } catch {
                    await drive.abort()
                    throw error
                }
            }
            var resolved = [ResolutionLane: String]()
            for try await (lane, id) in group { resolved[lane] = id }
            return resolved
        }
        let trace = try await drive.finish()
        let priorPhysicalIDs = Set(split.versions.map(\.file.id))
        XCTAssertEqual(trace.reads[.keepLeft], priorPhysicalIDs)
        XCTAssertEqual(trace.reads[.keepRight], priorPhysicalIDs)
        let newLeft = try XCTUnwrap(outputs[.keepLeft])
        let newRight = try XCTUnwrap(outputs[.keepRight])
        XCTAssertNotEqual(newLeft, newRight)
        XCTAssertFalse(oldTips.contains(newLeft))
        XCTAssertFalse(oldTips.contains(newRight))

        let fresh = try await WorkspaceHistory(drive: drive, root: root)
        let latest = try await fresh.list()
        XCTAssertEqual(latest.tips, Set([newLeft, newRight]))
        XCTAssertTrue(latest.preservesCatalog(split))
        XCTAssertEqual(latest.recordCount, split.recordCount + 2)
        XCTAssertEqual(Set(latest.byID.keys), Set([start.id, leftCursor.id, rightCursor.id, newLeft, newRight]))
        let afterObjects = await drive.objectSnapshot()
        XCTAssertEqual(Set(afterObjects.keys).subtracting(beforeObjects.keys), Set(trace.writes.values))
        XCTAssertEqual(afterObjects.filter { beforeObjects[$0.key] != nil }, beforeObjects)
        for (lane, id) in [(.keepLeft, newLeft), (.keepRight, newRight)] as [(ResolutionLane, String)] {
            let v = try XCTUnwrap(latest.byID[id])
            let manifest = try await fresh.manifest(v)
            XCTAssertEqual(v.file.id, trace.writes[lane])
            XCTAssertEqual(v.parents, oldTips.sorted())
            XCTAssertEqual(manifest.parents, oldTips.sorted())
            XCTAssertTrue(latest.includes(leftCursor.id, in: id))
            XCTAssertTrue(latest.includes(rightCursor.id, in: id))
        }
        for (id, expected) in [(start.id, base), (leftCursor.id, left), (rightCursor.id, right),
                               (newLeft, left), (newRight, right)] {
            let v = try XCTUnwrap(latest.byID[id])
            let opened = try await fresh.content(v)
            XCTAssertEqual(try opened.encode(), try expected.encode())
        }
        let noAutoWinner = try await fresh.review(newLeft, graph: latest, local: right, cursor: rightCursor)
        XCTAssertFalse(noAutoWinner.draftOnly)

        // Even an original as-reviewed graph must not append after the actual
        // final listing sees the two newer siblings. No stale retry sets a winner.
        for (review, local, cursor) in [(choiceA, right, rightCursor), (choiceB, left, leftCursor)] {
            do {
                _ = try await fresh.resolve(review, graph: split, current: local, cursor: cursor)
                XCTFail("obsolete resolution unexpectedly returned success")
            } catch HistoryIssue.changed {
                // Authenticated graph changed after the original review.
            }
        }
        let afterReplay = await drive.objectSnapshot()
        XCTAssertEqual(afterReplay, afterObjects)
        print("RESOLUTION_SIBLING_RACE_ASSERTED final_reads=2 writes=2 siblings=2 readable=5 stale_retry_writes=0")
    }
}
