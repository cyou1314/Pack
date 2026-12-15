import CryptoKit
import Foundation
import XCTest
@testable import PackCore

private typealias LargeMedia = WorkspaceLargeMediaArchive

final class WorkspaceLargeMediaArchiveTests: XCTestCase {
    private actor Disk: WorkspaceLargeMediaTransport {
        enum Failure: Error { case acknowledgedLate }
        let folder: URL
        private var created = [String]()
        private var lostOnWrite: Int?
        private var maxRead = 0

        init(_ folder: URL) throws {
            self.folder = folder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        func loseAcknowledgment(on number: Int) { lostOnWrite = number }
        func creationCount() -> Int { created.count }
        func largestReadLimit() -> Int { maxRead }

        func read(_ id: String, limit: Int) async throws -> Data? {
            maxRead = max(maxRead, limit)
            let file = folder.appendingPathComponent(id)
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            let info = try file.resourceValues(forKeys: [.fileSizeKey])
            guard let size = info.fileSize, size <= limit else { throw LargeMedia.Issue.limit }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw LargeMedia.Issue.limit }
            return data
        }

        func createIfAbsent(_ data: Data, id: String) async throws {
            let file = folder.appendingPathComponent(id)
            guard !FileManager.default.fileExists(atPath: file.path) else { return }
            try data.write(to: file, options: .withoutOverwriting)
            created.append(id)
            if created.count == lostOnWrite {
                lostOnWrite = nil
                throw Failure.acknowledgedLate
            }
        }

        func damage(_ index: Int) throws {
            let file = folder.appendingPathComponent(created[index])
            var value = try Data(contentsOf: file)
            value[value.startIndex] ^= 1
            try value.write(to: file, options: .atomic)
        }

        func encryptedObject(_ index: Int) throws -> Data {
            try Data(contentsOf: folder.appendingPathComponent(created[index]))
        }
    }

    /// Models one immutable authorization to an already-published asset, not
    /// a path exposed by a request. No live identity, provider or Drive I/O.
    private actor Source: WorkspacePublishedMediaSource {
        let file: URL
        let expected: LargeMedia.Asset
        let authorized: LargeMedia.Scope
        private var maxCount = 0

        init(file: URL, expected: LargeMedia.Asset, authorized: LargeMedia.Scope) {
            self.file = file
            self.expected = expected
            self.authorized = authorized
        }

        func largestRead() -> Int { maxCount }

        func readPublished(_ asset: LargeMedia.Asset, scope: LargeMedia.Scope,
                           offset: Int, count: Int) async throws -> Data {
            guard asset == expected, scope == authorized,
                  offset >= 0, count > 0, count <= LargeMedia.chunkBytes,
                  offset <= asset.length - count else { throw LargeMedia.Issue.invalid }
            maxCount = max(maxCount, count)
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: count) ?? Data()
        }
    }

    private func root() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: file) }
        return file
    }

    private func fixture(in directory: URL, length: Int) throws -> (URL, LargeMedia.Asset) {
        let file = directory.appendingPathComponent("synthetic-published-source")
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: nil,
                                                       attributes: [.posixPermissions: 0o600]))
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var hash = SHA256()
        for offset in stride(from: 0, to: length, by: LargeMedia.chunkBytes) {
            let byte = UInt8(truncatingIfNeeded: offset / LargeMedia.chunkBytes + 83)
            let chunk = Data(repeating: byte, count: min(LargeMedia.chunkBytes, length - offset))
            try handle.write(contentsOf: chunk)
            hash.update(data: chunk)
        }
        try handle.synchronize()
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        // Payload is deliberately synthetic opaque bytes, not a decoded video.
        return (file, .init(id: UUID(), room: 2, message: 7, kind: .mp4, length: length, sha256: digest))
    }

    private func directoryEntries(_ root: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: root.path))
    }

    func testLargeMedia65MiBResumesLostChunkAndManifestAcknowledgments() async throws {
        let root = try root()
        let bytes = 65 * 1024 * 1024
        let (input, asset) = try fixture(in: root, length: bytes)
        let scope = try LargeMedia.Scope(accountSubject: "fixture-owner", workspace: UUID())
        let key = SymmetricKey(size: .bits256)
        let plan = try LargeMedia.Plan(id: UUID(), assets: [asset])
        let disk = try Disk(root.appendingPathComponent("fixture-transport"))
        let source = Source(file: input, expected: asset, authorized: scope)
        let archive = try LargeMedia(scope: scope, key: key, transport: disk)
        // First acknowledgment is lost after the third durable chunk write.
        await disk.loseAcknowledgment(on: 3)
        do {
            try await archive.publish(plan, source: source)
            XCTFail("interrupt must not report success")
        } catch Disk.Failure.acknowledgedLate {}
        let afterLoss = await disk.creationCount()
        XCTAssertEqual(afterLoss, 3)
        let unpublished = try await archive.publishedPlan(plan.id)
        XCTAssertNil(unpublished)
        let untouched = try directoryEntries(root)
        do {
            _ = try await archive.restore(plan.id, stagingIn: root)
            XCTFail("chunks without manifest cannot restore")
        } catch LargeMedia.Issue.missing {}
        XCTAssertEqual(try directoryEntries(root), untouched)

        // Recreate the archive wrapper with the same frozen plan and key. A
        // second lost ACK occurs at the only manifest/commit record.
        let reopened = try LargeMedia(scope: scope, key: key, transport: disk)
        await disk.loseAcknowledgment(on: 66)
        do {
            try await reopened.publish(plan, source: source)
            XCTFail("the lost manifest acknowledgment must be visible")
        } catch Disk.Failure.acknowledgedLate {}
        let published = try await reopened.publishedPlan(plan.id)
        XCTAssertEqual(published, plan)
        try await reopened.publish(plan, source: source)
        let finalCount = await disk.creationCount()
        let maxInput = await source.largestRead()
        let maxTransport = await disk.largestReadLimit()
        XCTAssertEqual(finalCount, 66)
        XCTAssertEqual(maxInput, LargeMedia.chunkBytes)
        XCTAssertLessThanOrEqual(maxTransport, LargeMedia.chunkBytes + 28)

        let stage = try await reopened.restore(plan.id, stagingIn: root)
        XCTAssertEqual(stage.plan, plan)
        XCTAssertNotEqual(stage.directory, root)
        let restored = try XCTUnwrap(stage.file(for: asset))
        // Verify all bytes without reading the entire asset into memory.
        let old = try FileHandle(forReadingFrom: input)
        let new = try FileHandle(forReadingFrom: restored)
        defer { try? old.close(); try? new.close() }
        for _ in 0..<65 {
            let lhs = try old.read(upToCount: LargeMedia.chunkBytes)
            let rhs = try new.read(upToCount: LargeMedia.chunkBytes)
            XCTAssertEqual(rhs?.count, LargeMedia.chunkBytes)
            XCTAssertEqual(rhs, lhs)
        }
        XCTAssertTrue(try new.read(upToCount: 1)?.isEmpty ?? true)
        let values = try FileManager.default.attributesOfItem(atPath: restored.path)
        XCTAssertEqual((values[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        print("PASS V3 media 65 MiB: chunk ACK and manifest ACK loss resumed, 66 immutable objects, private staged restore")
    }

    func testCorruptOrForeignV3CannotRestoreOrReplaceExistingStage() async throws {
        let root = try root()
        let (input, asset) = try fixture(in: root, length: 12345)
        let scope = try LargeMedia.Scope(accountSubject: "fixture-owner", workspace: UUID())
        let key = SymmetricKey(size: .bits256)
        let plan = try LargeMedia.Plan(id: UUID(), assets: [asset])
        let disk = try Disk(root.appendingPathComponent("fixture-transport"))
        let source = Source(file: input, expected: asset, authorized: scope)
        let archive = try LargeMedia(scope: scope, key: key, transport: disk)
        try await archive.publish(plan, source: source)
        let different = LargeMedia.Asset(id: asset.id, room: asset.room + 1, message: asset.message,
                                        kind: asset.kind, length: asset.length, sha256: asset.sha256)
        let conflictingPlan = try LargeMedia.Plan(id: plan.id, assets: [different])
        do {
            try await archive.publish(conflictingPlan, source: source)
            XCTFail("the same archive id must not publish a conflicting plan")
        } catch LargeMedia.Issue.conflict {}
        let chunk = try await disk.encryptedObject(0)
        XCTAssertNil(chunk.range(of: Data(repeating: 83, count: 64)))

        for other in [
            try LargeMedia.Scope(accountSubject: "another-owner", workspace: scope.workspace),
            try LargeMedia.Scope(accountSubject: scope.accountSubject, workspace: UUID())
        ] {
            let foreign = try LargeMedia(scope: other, key: key, transport: disk)
            let unavailable = try await foreign.publishedPlan(plan.id)
            XCTAssertNil(unavailable)
        }

        let earlier = try await archive.restore(plan.id, stagingIn: root)
        let preserved = try XCTUnwrap(earlier.file(for: asset))
        let originals = try directoryEntries(root)
        try await disk.damage(0)
        do {
            _ = try await archive.restore(plan.id, stagingIn: root)
            XCTFail("corrupt chunk must not return a stage")
        } catch LargeMedia.Issue.invalid {}
        XCTAssertEqual(try directoryEntries(root), originals)
        XCTAssertEqual(try Data(contentsOf: preserved), try Data(contentsOf: input))

        try await disk.damage(1)
        do {
            _ = try await archive.publishedPlan(plan.id)
            XCTFail("a corrupt manifest must never open")
        } catch LargeMedia.Issue.invalid {}
        let attempts = await disk.creationCount()
        XCTAssertEqual(attempts, 2)
        print("PASS V3 scope and corruption: foreign owner/workspace and damaged manifest/chunk fail closed; prior staging unchanged")
    }

    func testInvalidPublicationOrChangedSourceDoesNotPublish() async throws {
        let root = try root()
        let (input, asset) = try fixture(in: root, length: 99)
        let scope = try LargeMedia.Scope(accountSubject: "fixture-owner", workspace: UUID())
        let key = SymmetricKey(size: .bits256)
        let invalid = LargeMedia.Asset(id: UUID(), room: asset.room, message: 0, kind: asset.kind,
                                      length: asset.length, sha256: asset.sha256)
        XCTAssertThrowsError(try LargeMedia.Plan(id: UUID(), assets: [invalid]))
        let disk = try Disk(root.appendingPathComponent("fixture-transport"))
        let archive = try LargeMedia(scope: scope, key: key, transport: disk)
        let changed = LargeMedia.Asset(id: asset.id, room: asset.room, message: asset.message, kind: asset.kind,
                                      length: asset.length, sha256: String(repeating: "a", count: 64))
        let wrongDigest = try LargeMedia.Plan(id: UUID(), assets: [changed])
        let source = Source(file: input, expected: changed, authorized: scope)
        do {
            try await archive.publish(wrongDigest, source: source)
            XCTFail("changed data must never publish a manifest")
        } catch LargeMedia.Issue.sourceChanged {}
        let unpublished = try await archive.publishedPlan(wrongDigest.id)
        XCTAssertNil(unpublished)
        let orphanCount = await disk.creationCount()
        XCTAssertEqual(orphanCount, 1)
    }
}
