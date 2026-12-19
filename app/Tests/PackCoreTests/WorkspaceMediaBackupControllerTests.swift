import CryptoKit
import Darwin
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PackApp
@testable import PackCore

@MainActor
final class WorkspaceMediaBackupControllerTests: XCTestCase {
    @MainActor
    // Test-target-only filesystem adapter shared by the chat-to-backup fixture.
    final class DriveFixture {
        enum Fault: Error { case lostACK }
        let folder: URL
        var reserved = Set<String>()
        var creates = 0
        var posts = 0
        var disconnectBeforePost: Int?
        var allocations = 0
        var authorizeReads = true
        var objectReads = 0
        var fullBlocks: [String] = []
        var checks: [String] = []
        var disconnectAt: Int?
        var denyDownload = false
        var omitChecksum = false
        var onNextMetadata: (() throws -> Void)?
        var afterMediaRead: ((Int) throws -> Void)?
        var beforeNextObjectRead: (() throws -> Void)?
        var loseOnCreate: Int?
        var properties: [String: [String: String]] = [:]

        init(_ folder: URL) throws {
            self.folder = folder
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        func client(subject: String = "fixture-account", clientID: String = "fixture-desktop-client") -> WorkspaceMediaDriveFiles {
            WorkspaceMediaDriveFiles(subject: subject, clientID: clientID, authorize: {
                guard self.authorizeReads else { throw WorkspaceIssue.unavailable }
            },
                exchange: { request, limit in try self.exchange(request, limit: limit) },
                list: {
                    self.properties.compactMap { id, tags in
                        guard tags["app"] == "pack-media-v3" else { return nil }
                        return PackDrive.File(id: id, name: "pack-media-" + id, appProperties: tags, createdTime: nil)
                    }
                })
        }

        func exchange(_ request: URLRequest, limit: Int) throws -> Data {
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "www.googleapis.com")
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            switch url.path {
            case "/drive/v3/files/generateIds":
                XCTAssertEqual(query["space"], "appDataFolder")
                XCTAssertEqual(query["type"], "files")
                let count = try XCTUnwrap(Int(query["count"] ?? ""))
                XCTAssertTrue((1...1000).contains(count))
                allocations += 1
                let ids = (0..<count).map { _ in UUID().uuidString }
                for id in ids { XCTAssertTrue(reserved.insert(id).inserted) }
                return try JSONSerialization.data(withJSONObject: ["space": "appDataFolder", "kind": "drive#generatedIds", "ids": ids])
            case "/upload/drive/v3/files":
                posts += 1
                XCTAssertEqual(request.httpMethod, "POST")
                if posts == disconnectBeforePost { throw URLError(.networkConnectionLost) }
                XCTAssertEqual(query["uploadType"], "multipart")
                let raw = try XCTUnwrap(request.httpBody)
                let boundary = try XCTUnwrap(request.value(forHTTPHeaderField: "Content-Type")?.components(separatedBy: "boundary=").last)
                let first = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
                let second = Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
                let end = Data("\r\n--\(boundary)--\r\n".utf8)
                XCTAssertTrue(raw.starts(with: first))
                XCTAssertEqual(raw.suffix(end.count), end)
                let breakAt = try XCTUnwrap(raw.range(of: second))
                let metadata = try XCTUnwrap(try JSONSerialization.jsonObject(with: raw[first.count..<breakAt.lowerBound]) as? [String: Any])
                let id = try XCTUnwrap(metadata["id"] as? String)
                XCTAssertEqual(metadata["parents"] as? [String], ["appDataFolder"])
                XCTAssertEqual(metadata["mimeType"] as? String, "application/octet-stream")
                guard reserved.contains(id) else { throw WorkspaceIssue.invalid }
                let destination = folder.appendingPathComponent(id)
                if FileManager.default.fileExists(atPath: destination.path) { throw WorkspaceMediaDriveFiles.Response.exists }
                let payload = Data(raw[breakAt.upperBound..<(raw.count-end.count)])
                XCTAssertLessThanOrEqual(payload.count, WorkspaceLargeMediaArchive.chunkBytes + 28)
                try payload.write(to: destination, options: .withoutOverwriting)
                creates += 1
                properties[id] = metadata["appProperties"] as? [String: String] ?? [:]
                if creates == loseOnCreate {
                    loseOnCreate = nil
                    throw Fault.lostACK
                }
                return try JSONSerialization.data(withJSONObject: ["id": id])
            default:
                objectReads += 1
                let probe = beforeNextObjectRead
                beforeNextObjectRead = nil
                try probe?()
                XCTAssertTrue(url.path.hasPrefix("/drive/v3/files/"))
                let id = url.lastPathComponent
                let remote = folder.appendingPathComponent(id)
                guard FileManager.default.fileExists(atPath: remote.path) else {
                    throw WorkspaceMediaDriveFiles.Response.missing
                }
                if let fields = query["fields"] {
                    XCTAssertEqual(fields, "id,trashed,capabilities(canDownload),size,sha256Checksum")
                    XCTAssertEqual(limit, 4096)
                    XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                    checks.append(id)
                    let callback = onNextMetadata
                    onNextMetadata = nil
                    try callback?()
                    let data = try Data(contentsOf: remote)
                    var result: [String: Any] = [
                        "id": id, "trashed": false, "size": String(data.count),
                        "capabilities": ["canDownload": !denyDownload]
                    ]
                    if !omitChecksum {
                        result["sha256Checksum"] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    }
                    return try JSONSerialization.data(withJSONObject: result)
                }
                XCTAssertEqual(query["alt"], "media")
                if limit == WorkspaceLargeMediaArchive.chunkBytes + 28 {
                    if fullBlocks.count + 1 == disconnectAt {
                        disconnectAt = nil
                        throw URLError(.networkConnectionLost)
                    }
                    fullBlocks.append(id)
                }
                try afterMediaRead?(limit)
                let handle = try FileHandle(forReadingFrom: remote)
                defer { try? handle.close() }
                let value = try handle.read(upToCount: limit + 1) ?? Data()
                guard value.count <= limit else { throw WorkspaceIssue.size }
                return value
            }
        }
    }

    private func directory(_ parent: URL, _ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    func testReservedIDConflictMustNotOverwritePriorObject() async throws {
        let root = try directory(FileManager.default.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let client = cloud.client()
        let ids = try await client.reserve(1)
        let id = try XCTUnwrap(ids.first)
        let first = Data("first immutable bytes".utf8)
        try await client.create(id: id, data: first, properties: [:])
        try await client.create(id: id, data: Data("do not replace".utf8), properties: [:])
        let original = try await client.read(id: id, limit: 1024)
        XCTAssertEqual(original, first)
        XCTAssertEqual(cloud.creates, 1)
    }

    /// Real PackDrive pagination and renewal, in-memory pages. A new list
    /// must start with a fresh token/ID set, even in the same login.
    @MainActor
    private final class Listing {
        var pages: [Data] = []
        var cursors: [String] = []
        var afterPage: ((Int) throws -> Void)?

        func page(_ rows: [PackDrive.File] = [], next: String? = nil, incomplete: Bool? = nil) throws -> Data {
            struct Page: Encodable {
                let files: [PackDrive.File]
                let nextPageToken: String?
                let incompleteSearch: Bool?
            }
            return try JSONEncoder().encode(Page(files: rows, nextPageToken: next, incompleteSearch: incomplete))
        }

        func drive() -> PackDrive {
            let owner = GoogleIdentity(subject: "fixture-account", email: "unused@example.test",
                token: "fixture", expires: Date().addingTimeInterval(300), clientID: "fixture-desktop-client")
            let broker = GoogleLoginRenewal(clientID: owner.clientID, subject: owner.subject, epoch: owner.epoch,
                identity: owner, exchange: { _ in throw GoogleConnectionError.expired },
                save: { _ in XCTFail("no account storage") }, invalidated: { _, _ in XCTFail("no renewal") })
            return PackDrive(identity: owner, cipher: GoogleRoomCipher(subject: owner.subject, secret: .init()),
                             renewal: broker) { request, _ in
                let url = try XCTUnwrap(request.url)
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(url.host, "www.googleapis.com")
                XCTAssertEqual(url.path, "/drive/v3/files")
                let params = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
                let fields = try XCTUnwrap(params.first { $0.name == "fields" }?.value)
                XCTAssertTrue(fields.contains("incompleteSearch"))
                self.cursors.append(params.first { $0.name == "pageToken" }?.value ?? "-")
                guard !self.pages.isEmpty else { throw URLError(.badServerResponse) }
                let data = self.pages.removeFirst()
                try self.afterPage?(self.cursors.count)
                return data
            }
        }
    }

    func testDriveTraversalRejectsPartialListsButKeepsPhysicalCopies() async throws {
        let pager = Listing()
        let drive = pager.drive()
        let a = PackDrive.File(id: "first", name: "shared", appProperties: nil, createdTime: nil)
        let b = PackDrive.File(id: "second", name: a.name, appProperties: nil, createdTime: nil)
        func refuse(_ pages: [Data]) async throws {
            pager.pages = pages
            pager.cursors = []
            do {
                _ = try await drive.list()
                XCTFail("a partial listing must not escape")
            } catch GoogleConnectionError.drive {}
            XCTAssertEqual(pager.cursors.count, pages.count, "stop without requesting a further page")
        }
        try await refuse([pager.page([a], next: "A"), pager.page(next: "B"), pager.page(next: "A")])
        try await refuse([pager.page(next: "A"), pager.page(next: "A")])
        try await refuse([pager.page([a], next: "A"), pager.page([a])])
        try await refuse([pager.page([a], next: "A"), pager.page([b], incomplete: true)])
        try await refuse([pager.page([a], next: "")])
        try await refuse((0..<200).map { try pager.page(next: "empty-\($0)") })

        for namespace in ["pack-room-v1", "pack-versions-space", "pack-media-v3"] {
            pager.cursors = []
            pager.pages = try [pager.page([a], next: "+/="), pager.page(next: "B"),
                               pager.page([b], incomplete: false)]
            let rows = try await drive.list(namespace: namespace)
            XCTAssertEqual(rows.map(\.id), [a.id, b.id])
            XCTAssertEqual(pager.cursors, ["-", "+/=", "B"])
        }
        print("PASS Drive pagination: incomplete search, duplicate ID, cursor cycles and empty-page budget held; separate physical records retained")
    }


    func testCompletionMarkerRepairOnlyAfterScopedReadback() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try fm.removeItem(at: root) }
        let trial = try directory(root, "source")
        let stash = trial.appendingPathComponent("media", isDirectory: true)
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let space = UUID()
        let input = root.appendingPathComponent("opaque.mp4")
        try Data(repeating: 42, count: 160).write(to: input, options: .withoutOverwriting)
        func reopen(subject: String = "fixture-account") -> WorkspaceMediaBackupController {
            WorkspaceMediaBackupController(files: cloud.client(subject: subject), origin: space,
                root: stash, trial: trial, checkContent: { _, _ in })
        }
        let controller = reopen()
        let id = try await controller.prepare(controller.review([input]))
        let backup = try await controller.resumeAndList(id)
        XCTAssertEqual(backup.visible, [backup.item])
        XCTAssertEqual(cloud.posts, 4)
        XCTAssertEqual(cloud.allocations, 1)
        let folder = stash.appendingPathComponent(id.uuidString, isDirectory: true)
        let complete = folder.appendingPathComponent("completed")
        let stop = folder.appendingPathComponent("catalog-attempt")
        XCTAssertEqual(try Data(contentsOf: complete), Data("confirmed".utf8))
        XCTAssertEqual(try Data(contentsOf: stop), Data("v1".utf8))
        XCTAssertNil(controller.pendingWork().warning)

        func remoteSnapshot() throws -> [String: String] {
            let contents = try fm.contentsOfDirectory(at: cloud.folder, includingPropertiesForKeys: nil)
            return try Dictionary(uniqueKeysWithValues: contents.map {
                let bytes = try Data(contentsOf: $0)
                return ($0.lastPathComponent, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
            })
        }
        let objects = try remoteSnapshot()
        XCTAssertEqual(objects.count, 4)
        // Deterministic fixture state representing a prefix left by a short
        // write to the *owned* marker. No ENOSPC or remote failure is injected.
        do {
            let handle = try FileHandle(forWritingTo: complete)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 4)
            try handle.synchronize()
        }
        XCTAssertEqual(try Data(contentsOf: complete), Data("conf".utf8))

        let restarted = reopen()
        func assertHeld(_ controller: WorkspaceMediaBackupController, offersVerify: Bool) throws {
            let work = controller.pendingWork()
            XCTAssertTrue(work.uncertain)
            XCTAssertFalse(work.allowsNewPlan)
            XCTAssertNotNil(work.warning)
            XCTAssertEqual(work.actions.map(\.id), offersVerify ? [id] : [])
            XCTAssertEqual(work.verificationCount, offersVerify ? 1 : 0)
            XCTAssertEqual(work.resumableCount, 0)
            XCTAssertThrowsError(try controller.pendingPlans()) {
                guard case WorkspaceIssue.unavailable = $0 else { return XCTFail("Unexpected pending failure") }
            }
        }
        func rejectBeforeReads(_ controller: WorkspaceMediaBackupController) async throws {
            let before = cloud.objectReads
            do {
                _ = try await controller.resumeAndList(id)
                XCTFail("Invalid marker or scope must fail closed")
            } catch WorkspaceIssue.invalid {}
            XCTAssertEqual(cloud.objectReads, before)
        }
        func replaceMarker(with data: Data) throws {
            try fm.removeItem(at: complete)
            XCTAssertTrue(fm.createFile(atPath: complete.path, contents: data,
                                        attributes: [.posixPermissions: 0o600]))
        }
        try assertHeld(restarted, offersVerify: true)
        do {
            _ = try await restarted.prepare(restarted.review([input]))
            XCTFail("Truncated marker must block new plans pending read-back")
        } catch WorkspaceIssue.unavailable {}
        let listed = try await restarted.list()
        XCTAssertEqual(listed, [backup.item])
        try assertHeld(reopen(subject: "different-fixture-subject"), offersVerify: false)
        try await rejectBeforeReads(reopen(subject: "different-fixture-subject"))

        try replaceMarker(with: Data("junk".utf8))
        try assertHeld(restarted, offersVerify: false)
        try await rejectBeforeReads(restarted)
        try fm.removeItem(at: complete)
        let linkTarget = root.appendingPathComponent("not-a-marker")
        XCTAssertTrue(fm.createFile(atPath: linkTarget.path, contents: Data("conf".utf8),
                                    attributes: [.posixPermissions: 0o600]))
        try fm.createSymbolicLink(at: complete, withDestinationURL: linkTarget)
        try assertHeld(restarted, offersVerify: false)
        try await rejectBeforeReads(restarted)
        try fm.removeItem(at: complete)
        try fm.linkItem(at: linkTarget, to: complete)
        try assertHeld(restarted, offersVerify: false)
        try await rejectBeforeReads(restarted)
        XCTAssertEqual(try Data(contentsOf: linkTarget), Data("conf".utf8))
        try replaceMarker(with: Data("conf".utf8))

        try fm.removeItem(at: stop)
        try assertHeld(restarted, offersVerify: false)
        try await rejectBeforeReads(restarted)
        XCTAssertTrue(fm.createFile(atPath: stop.path, contents: Data("v1".utf8),
                                    attributes: [.posixPermissions: 0o600]))
        do {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw WorkspaceIssue.invalid }
            defer { close(fd) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw WorkspaceIssue.occupied }
            let before = cloud.objectReads
            do {
                _ = try await restarted.resumeAndList(id)
                XCTFail("A second plan writer must not read or repair the marker")
            } catch WorkspaceIssue.occupied {}
            XCTAssertEqual(cloud.objectReads, before)
        }

        // Keep both inodes present to prohibit inode reuse in this witness.
        let displaced = root.appendingPathComponent("prior-marker")
        cloud.beforeNextObjectRead = {
            try fm.moveItem(at: complete, to: displaced)
            XCTAssertTrue(fm.createFile(atPath: complete.path, contents: Data("conf".utf8),
                                        attributes: [.posixPermissions: 0o600]))
        }
        do {
            _ = try await restarted.resumeAndList(id)
            XCTFail("A later identity change, even with identical bytes, invalidates read-back")
        } catch WorkspaceIssue.invalid {}
        XCTAssertEqual(try Data(contentsOf: complete), Data("conf".utf8))
        try assertHeld(restarted, offersVerify: true)

        // Remote objects missing after approval still cannot cause any POST or repair.
        let away = root.appendingPathComponent("held-catalog")
        let catalog = cloud.folder.appendingPathComponent(backup.item.id)
        try fm.moveItem(at: catalog, to: away)
        do {
            _ = try await restarted.resumeAndList(id)
            XCTFail("Missing catalog must remain held")
        } catch WorkspaceIssue.unavailable {}
        try fm.moveItem(at: away, to: catalog)
        XCTAssertEqual(try Data(contentsOf: complete), Data("conf".utf8))
        try assertHeld(restarted, offersVerify: true)

        // Exercise a real local refusal without filling the disk: after
        // fixture reads start, remove owner write permission from only this
        // private directory. A non-root runner cannot create the guard.
        guard geteuid() != 0 else { throw WorkspaceIssue.unavailable }
        do {
            defer { _ = chmod(folder.path, 0o700) }
            cloud.beforeNextObjectRead = {
                guard chmod(folder.path, 0o500) == 0 else { throw WorkspaceIssue.invalid }
            }
            do {
                _ = try await restarted.resumeAndList(id, verifyOnly: true)
                XCTFail("A local persistence refusal must never report verified completion")
            } catch WorkspaceIssue.occupied {}
        }
        XCTAssertEqual(try Data(contentsOf: complete), Data("conf".utf8))
        XCTAssertFalse(fm.fileExists(atPath: folder.appendingPathComponent("completion-commit").path))
        try assertHeld(restarted, offersVerify: true)

        let reads = cloud.objectReads
        let recheck = try await restarted.resumeAndList(id, verifyOnly: true)
        XCTAssertGreaterThan(cloud.objectReads, reads)
        XCTAssertEqual(recheck.item, backup.item)
        XCTAssertEqual(recheck.visible, [backup.item])
        XCTAssertEqual(try Data(contentsOf: complete), Data("confirmed".utf8))
        XCTAssertEqual(try Data(contentsOf: stop), Data("v1".utf8))
        XCTAssertTrue(reopen().pendingWork().allowsNewPlan)
        XCTAssertTrue(reopen().pendingWork().actions.isEmpty)
        let guardFile = folder.appendingPathComponent("completion-commit")
        XCTAssertFalse(fm.fileExists(atPath: guardFile.path))

        // Synthetic interrupted commit state after terminal rename but before
        // durable completion: valid terminal bytes are not enough to unblock.
        // This seeds on-disk evidence; it is not a real failed fsync injection.
        XCTAssertTrue(fm.createFile(atPath: guardFile.path, contents: Data(),
                                    attributes: [.posixPermissions: 0o600]))
        try assertHeld(reopen(), offersVerify: true)
        let again = try await reopen().resumeAndList(id)
        XCTAssertEqual(again.item, backup.item)
        XCTAssertFalse(fm.fileExists(atPath: guardFile.path))
        XCTAssertTrue(reopen().pendingWork().allowsNewPlan)
        XCTAssertEqual(try Data(contentsOf: complete), Data("confirmed".utf8))
        XCTAssertEqual(try Data(contentsOf: stop), Data("v1".utf8))
        XCTAssertEqual(cloud.posts, 4)
        XCTAssertEqual(cloud.creates, 4)
        XCTAssertEqual(cloud.allocations, 1)
        XCTAssertEqual(try remoteSnapshot(), objects)
        print("PASS scoped completion marker repair: blocked until read-back, unsafe states held, four unchanged objects, zero repeat uploads")
    }

    func testMediaCommitWaitsForVisibleCatalogAndRechecksWithoutPosting() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let trial = try directory(root, "source")
        let stash = trial.appendingPathComponent("media", isDirectory: true)
        let input = root.appendingPathComponent("opaque.mp4")
        let original = Data(repeating: 7, count: 180)
        try original.write(to: input)
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let space = UUID()
        let pager = Listing()
        var sameTrial = true
        func reopen() -> WorkspaceMediaBackupController {
            let drive = pager.drive()
            let files = WorkspaceMediaDriveFiles(drive: drive, currentTrial: { sameTrial },
                currentDrive: { drive }, transport: { try cloud.exchange($0, limit: $1) })
            // This fixture exercises publication, not media format decoding.
            return WorkspaceMediaBackupController(files: files, origin: space, root: stash,
                trial: trial, epoch: drive.identity.epoch, checkContent: { _, _ in })
        }
        let source = reopen()
        let id = try await source.prepare(source.review([input]))
        XCTAssertEqual(source.pendingWork().resumableCount, 1)
        let complete = stash.appendingPathComponent(id.uuidString).appendingPathComponent("completed")
        pager.pages = [try pager.page()] // Direct GET succeeds, but the picker can't find it.
        do {
            _ = try await source.resumeAndList(id)
            XCTFail("the final POST and a direct GET are not a discovery receipt")
        } catch WorkspaceIssue.unavailable {}
        XCTAssertEqual(cloud.posts, 4)
        XCTAssertEqual(cloud.allocations, 1)
        let real = try XCTUnwrap(cloud.properties.first { $0.value["kind"] == "media-root-v3" })
        let row = PackDrive.File(id: real.key, name: "pack-media-" + real.key,
                                  appProperties: real.value, createdTime: nil)
        let visible = try pager.page([row])
        let other = PackDrive.File(id: UUID().uuidString, name: row.name,
                                   appProperties: real.value, createdTime: nil)
        enum Pause: Equatable { case unavailable, incomplete, offline, cancelled, missingObject }
        func held(_ pages: [Data], only: Bool = false, reason: Pause = .unavailable) async throws {
            let reopened = reopen()
            let work = reopened.pendingWork()
            XCTAssertEqual(work.verificationCount, 1)
            XCTAssertEqual(work.resumableCount, 0)
            let action = try XCTUnwrap(work.actions.first)
            XCTAssertEqual(action.id, id)
            XCTAssertTrue(action.verifyOnly)
            XCTAssertTrue(action.title.hasPrefix("只核对提交结果 "))
            pager.cursors = []
            pager.pages = pages
            do {
                _ = try await reopened.resumeAndList(id, verifyOnly: only)
                XCTFail("unknown publication must stay pending")
            } catch WorkspaceIssue.unavailable {
                XCTAssertTrue(reason == .unavailable || reason == .missingObject)
            } catch {
                switch reason {
                case .unavailable: throw error
                case .incomplete:
                    XCTAssertEqual(error as? GoogleConnectionError, .drive)
                case .offline:
                    XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
                case .cancelled:
                    XCTAssertTrue(error is CancellationError)
                case .missingObject:
                    XCTAssertEqual(error as? WorkspaceLargeMediaArchive.Issue, .missing)
                }
            }
            XCTAssertFalse(fm.fileExists(atPath: complete.path))
            XCTAssertEqual(try reopened.pendingPlans(), [id])
            XCTAssertEqual(cloud.posts, 4, "not even a rejected POST is permitted")
            XCTAssertEqual(cloud.allocations, 1)
            XCTAssertTrue(pager.pages.isEmpty)
            XCTAssertEqual(pager.cursors.count, pages.count, "no hidden retry after list failure")
        }
        try await held([pager.page([other])])
        try await held([pager.page([row, other])])
        try await held([pager.page([row], incomplete: true)], reason: .incomplete)
        try await held([visible, pager.page()]) // vanished during byte verification
        pager.afterPage = { if $0 == 2 { sameTrial = false } }
        try await held([visible, visible], only: true)
        sameTrial = true
        pager.afterPage = { if $0 == 2 { throw URLError(.networkConnectionLost) } }
        try await held([visible, visible], reason: .offline)
        pager.afterPage = { if $0 == 2 { throw CancellationError() } }
        try await held([visible, visible], reason: .cancelled)
        pager.afterPage = nil

        // A stale directory result can't authorize recreating any lost
        // object: chunk, manifest, key or final catalog.
        for object in cloud.reserved {
            let url = cloud.folder.appendingPathComponent(object)
            let heldBack = root.appendingPathComponent("temporarily-absent")
            try fm.moveItem(at: url, to: heldBack)
            try await held([visible], reason: .missingObject)
            try fm.moveItem(at: heldBack, to: url)
        }

        let reopened = reopen()
        pager.cursors = []
        pager.pages = try [pager.page(next: "again"), visible, pager.page(next: "again"), visible]
        let receipt = try await reopened.resumeAndList(id, verifyOnly: true)
        XCTAssertEqual(receipt.visible, [receipt.item])
        XCTAssertEqual(receipt.item.id, row.id)
        XCTAssertEqual(pager.cursors, ["-", "again", "-", "again"])
        XCTAssertEqual(try reopened.pendingPlans(), [])
        XCTAssertTrue(fm.fileExists(atPath: complete.path))
        XCTAssertEqual(cloud.posts, 4)
        XCTAssertEqual(cloud.creates, 4)
        XCTAssertEqual(cloud.allocations, 1)
        XCTAssertEqual(try Data(contentsOf: input), original)
        print("PASS media discovery: hidden, partial, switched trial and missing objects held; exact list recovered after reopen; repeat POSTs 0")
    }

    func testUncertainRootDoesNotTurnIntoAResumableUploadWhenNothingArrived() async throws {
        let root = try directory(FileManager.default.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let trial = try directory(root, "trial")
        let origin = UUID()
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let a = root.appendingPathComponent("opaque-a.mp4")
        let b = root.appendingPathComponent("opaque-b.mp4")
        try Data(repeating: 1, count: 256).write(to: a)
        try Data(repeating: 2, count: 256).write(to: b)
        func reopen() -> WorkspaceMediaBackupController {
            WorkspaceMediaBackupController(files: cloud.client(), origin: origin,
                root: trial.appendingPathComponent("media", isDirectory: true), trial: trial,
                checkContent: { _, _ in })
        }
        let original = reopen()
        let first = try await original.prepare(original.review([a]))
        let second = try await original.prepare(original.review([b]))
        cloud.disconnectBeforePost = 4 // The final catalog never reaches the fixture store.
        do {
            _ = try await original.resumeAndList(first)
            XCTFail("a failed request must not confirm")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        let next = reopen()
        // Completed and unrelated entries cannot hide actual pending work
        // by exhausting the 500-record decode allowance.
        let media = trial.appendingPathComponent("media", isDirectory: true)
        for _ in 0..<501 {
            let previous = try directory(media, UUID().uuidString)
            XCTAssertTrue(FileManager.default.createFile(atPath: previous.appendingPathComponent("completed").path,
                contents: Data("confirmed".utf8), attributes: [.posixPermissions: 0o600]))
        }
        let work = next.pendingWork()
        XCTAssertFalse(work.limited)
        XCTAssertTrue(work.allowsNewPlan)
        XCTAssertEqual(work.resumableCount, 1)
        XCTAssertEqual(work.verificationCount, 1)
        XCTAssertEqual(work.actions.filter(\.verifyOnly).map(\.id), [first])
        XCTAssertEqual(work.actions.filter { !$0.verifyOnly }.map(\.id), [second])
        do {
            // Even a stale 'resume' button is constrained by the saved stop.
            _ = try await next.resumeAndList(first, verifyOnly: false)
            XCTFail("no cloud row must remain unconfirmed")
        } catch WorkspaceIssue.unavailable {}
        XCTAssertEqual(cloud.posts, 4)
        XCTAssertEqual(cloud.creates, 3)
        XCTAssertEqual(cloud.allocations, 2)
        XCTAssertEqual(next.pendingWork().verificationCount, 1)
        for _ in 0..<501 { _ = try directory(media, UUID().uuidString) }
        XCTAssertTrue(next.pendingWork().limited)
        XCTAssertFalse(next.pendingWork().allowsNewPlan)
        XCTAssertThrowsError(try next.pendingPlans())
        XCTAssertEqual(cloud.posts, 4)
        print("PASS media mixed pending: 1 uncertain, 1 resumable despite 501 completed; scan cap signaled; stale action did not submit")
    }

    func testDamagedSubmittedPlanAndUnreadableRootAreNeverAnEmptyInventory() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let trial = try directory(root, "local")
        let stash = trial.appendingPathComponent("media", isDirectory: true)
        let input = root.appendingPathComponent("opaque.mp4")
        let data = Data(repeating: 17, count: 211)
        try data.write(to: input)
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let space = UUID(), epoch = UUID()
        func reopen() -> WorkspaceMediaBackupController {
            WorkspaceMediaBackupController(files: cloud.client(), origin: space, root: stash,
                trial: trial, epoch: epoch, checkContent: { _, _ in })
        }

        let fresh = reopen()
        let selection = try fresh.review([input])
        XCTAssertTrue(fresh.pendingWork().allowsNewPlan)
        XCTAssertEqual(try fresh.pendingPlans(), [])
        XCTAssertFalse(fm.fileExists(atPath: stash.path))

        func assertHeld() async throws {
            let client = reopen()
            let work = client.pendingWork()
            XCTAssertTrue(work.uncertain)
            XCTAssertFalse(work.allowsNewPlan)
            XCTAssertTrue(try XCTUnwrap(work.warning).contains("不要重复上传"))
            XCTAssertThrowsError(try client.pendingPlans(), "unknown cannot become an authoritative zero")
            let before = (cloud.allocations, cloud.posts, cloud.objectReads)
            do {
                _ = try await client.prepare(selection)
                XCTFail("a stale picker cannot create another plan from unknown inventory")
            } catch {}
            XCTAssertEqual(cloud.allocations, before.0)
            XCTAssertEqual(cloud.posts, before.1)
            XCTAssertEqual(cloud.objectReads, before.2)
        }

        // The old fileExists check reported this dangling fixture root as absent.
        try fm.createSymbolicLink(at: stash, withDestinationURL: root.appendingPathComponent("absent"))
        try await assertHeld()
        try fm.moveItem(at: stash, to: root.appendingPathComponent("owned-test-link"))
        XCTAssertEqual(cloud.allocations, 0)

        let id = try await fresh.prepare(selection)
        cloud.loseOnCreate = 4
        do {
            _ = try await fresh.resumeAndList(id)
            XCTFail("lost final response must not confirm")
        } catch DriveFixture.Fault.lostACK {}
        let folder = stash.appendingPathComponent(id.uuidString, isDirectory: true)
        let record = folder.appendingPathComponent("pending")
        let stop = folder.appendingPathComponent("catalog-attempt")
        let saved = try Data(contentsOf: record)
        let receipt = try Data(contentsOf: stop)
        let remote = try digests(in: cloud.folder)
        let reads = cloud.objectReads
        func replaceFixture(_ bytes: Data) throws {
            let handle = try FileHandle(forWritingTo: record)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        }
        let fragment = Data(saved.prefix(12))
        try replaceFixture(fragment)
        try await assertHeld()
        XCTAssertEqual(try Data(contentsOf: record), fragment)
        XCTAssertEqual(try Data(contentsOf: stop), receipt)
        XCTAssertEqual(cloud.objectReads, reads)
        XCTAssertEqual(try digests(in: cloud.folder), remote)

        try replaceFixture(saved) // fixture repair only, never production recovery
        let repaired = reopen()
        XCTAssertEqual(repaired.pendingWork().verificationCount, 1)
        do {
            _ = try await repaired.prepare(selection)
            XCTFail("a known uncertain upload cannot be repeated via a new picker plan")
        } catch WorkspaceIssue.unavailable {}
        XCTAssertEqual(cloud.allocations, 1)
        let actual = try await repaired.resumeAndList(id, verifyOnly: true)
        XCTAssertEqual(actual.item.archive, id)
        XCTAssertEqual(try repaired.pendingPlans(), [])
        XCTAssertEqual(cloud.posts, 4)
        XCTAssertEqual(try Data(contentsOf: input), data)
        XCTAssertEqual(try Data(contentsOf: stop), receipt)
        XCTAssertEqual(try digests(in: cloud.folder), remote)
        print("PASS media unknown inventory: inaccessible root and damaged submitted plan block fresh selection; original receipt preserved, rechecked by GET")
    }

    func testTwoWorkspaceSelected65MiBBackupResumeAndVerifiedRecovery() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let inputs = try directory(root, "selected-files")
        let trialA = try directory(root, "trial-a")
        let trialB = try directory(root, "trial-b")
        let backupA = trialA.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true)
        let backupB = trialB.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true)
        let actual = inputs.appendingPathComponent("fixture.mp4")
        XCTAssertTrue(fm.createFile(atPath: actual.path, contents: nil, attributes: [.posixPermissions: 0o600]))
        let output = try FileHandle(forWritingTo: actual)
        for i in 0..<65 {
            try output.write(contentsOf: Data(repeating: UInt8(i + 9), count: WorkspaceLargeMediaArchive.chunkBytes))
        }
        try output.close()
        let excluded = trialA.appendingPathComponent("role-reference.png")
        try Data("no publication".utf8).write(to: excluded)
        let existing = trialB.appendingPathComponent("leave-unmodified")
        try Data("independent workspace".utf8).write(to: existing)

        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let a = UUID(), b = UUID()
        func source() -> WorkspaceMediaBackupController {
            // 65 MiB of fixture-only opaque bytes. AV decoding is not being
            // simulated as a successful production format validation.
            WorkspaceMediaBackupController(files: cloud.client(), origin: a, root: backupA, trial: trialA,
                                            checkContent: { _, _ in })
        }
        let picker = source()
        XCTAssertEqual(try picker.pendingPlans(), [])
        XCTAssertFalse(fm.fileExists(atPath: trialA.appendingPathComponent("Agents").path))
        XCTAssertThrowsError(try picker.review([excluded]))
        XCTAssertThrowsError(try picker.review([actual, actual]))
        let picks = try picker.review([actual])
        XCTAssertEqual(cloud.allocations, 0)
        XCTAssertEqual(cloud.creates, 0)
        let restoreRequest = trialA.appendingPathComponent(".pack-restore-request")
        try Data("staged full restore".utf8).write(to: restoreRequest, options: .withoutOverwriting)
        do {
            _ = try await picker.prepare(picks)
            XCTFail("media preparation must not run while full restore is staged")
        } catch WorkspaceIssue.occupied {}
        XCTAssertEqual(cloud.allocations, 0)
        XCTAssertFalse(fm.fileExists(atPath: trialA.appendingPathComponent("Agents").path))
        try fm.removeItem(at: restoreRequest)
        let id = try await picker.prepare(picks)
        XCTAssertEqual(cloud.allocations, 1)
        XCTAssertEqual(cloud.reserved.count, 68) // 65 chunks, archive manifest, secret and discoverable root
        XCTAssertEqual(cloud.creates, 0)
        cloud.loseOnCreate = 4
        do {
            _ = try await picker.resume(id)
            XCTFail("first lost ACK cannot report success")
        } catch DriveFixture.Fault.lostACK {}
        XCTAssertEqual(cloud.creates, 4)
        XCTAssertEqual(picker.pendingWork().resumableCount, 1, "a partial chunk upload can still resume")
        XCTAssertTrue(try XCTUnwrap(picker.pendingWork().actions.first).title.hasPrefix("续传已批准备份 "))
        let notPublished = try await picker.list()
        XCTAssertTrue(notPublished.isEmpty)

        let wrongClient = WorkspaceMediaBackupController(files: cloud.client(clientID: "other-desktop-client"),
                                                          origin: a, root: backupA, trial: trialA)
        XCTAssertEqual(try wrongClient.pendingPlans(), [])
        do {
            _ = try await wrongClient.resume(id)
            XCTFail("same account but a different OAuth client must not take over a staged upload")
        } catch WorkspaceIssue.invalid {}
        XCTAssertEqual(cloud.creates, 4)
        let reopened = source()
        XCTAssertEqual(try reopened.pendingPlans(), [id])
        cloud.loseOnCreate = 68
        do {
            _ = try await reopened.resume(id)
            XCTFail("lost catalog ACK cannot report confirmation")
        } catch DriveFixture.Fault.lostACK {}
        XCTAssertEqual(cloud.creates, 68)
        XCTAssertEqual(source().pendingWork().verificationCount, 1, "a lost root ACK is now a read-only check")
        let previousPosts = cloud.posts
        let published = try await source().resume(id)
        XCTAssertEqual(cloud.creates, 68)
        XCTAssertEqual(cloud.posts, previousPosts)
        XCTAssertEqual(cloud.allocations, 1)
        XCTAssertEqual(try reopened.pendingPlans(), [])
        XCTAssertNotEqual(a, b)

        XCTAssertFalse(fm.fileExists(atPath: trialB.appendingPathComponent("Agents").path))
        let firstReceiver = WorkspaceMediaBackupController(files: cloud.client(), origin: b, root: backupB, trial: trialB)
        let originalPreview = try await firstReceiver.inspect(published)
        cloud.fullBlocks = []
        cloud.disconnectAt = 4
        var interrupted: [WorkspaceLargeMediaArchive.RestoreProgress] = []
        do {
            _ = try await firstReceiver.recover(originalPreview, resumable: true) { interrupted.append($0) }
            XCTFail("a dropped download cannot be accepted")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertEqual(cloud.fullBlocks.count, 3)
        XCTAssertEqual(interrupted.map(\.checkedBytes), (1...3).map { $0 * WorkspaceLargeMediaArchive.chunkBytes })
        XCTAssertEqual(interrupted.last?.reused, 0)
        XCTAssertEqual(interrupted.last?.downloaded, 3)
        let remaining = try fm.contentsOfDirectory(at: backupB, includingPropertiesForKeys: nil)
        XCTAssertEqual(remaining.count, 1, "no plaintext stage or partial delivery")
        let retry = try XCTUnwrap(remaining.first)
        XCTAssertTrue(retry.lastPathComponent.hasPrefix(".pack-media-retry-"))
        let sealed = try Data(contentsOf: retry)
        var encrypted = Data()
        for remote in cloud.fullBlocks {
            encrypted.append(try Data(contentsOf: cloud.folder.appendingPathComponent(remote)))
        }
        XCTAssertEqual(Data(sealed.suffix(encrypted.count)), encrypted)
        XCTAssertLessThan(sealed.count - encrypted.count, 128)
        XCTAssertEqual(try Data(contentsOf: existing), Data("independent workspace".utf8))
        XCTAssertEqual(cloud.creates, 68)

        let epoch = UUID()
        let receiver = WorkspaceMediaBackupController(files: cloud.client(), origin: b, root: backupB, trial: trialB,
                                                      epoch: epoch)
        let reads = cloud.objectReads
        let anotherDevice = WorkspaceMediaBackupController(files: cloud.client(), origin: UUID(),
                                                            root: backupB, trial: trialB, epoch: originalPreview.sessionEpoch)
        for denied in [receiver, anotherDevice] {
            do {
                _ = try await denied.recover(originalPreview, resumable: true)
                XCTFail("approval cannot cross a login epoch or destination")
            } catch WorkspaceIssue.unavailable {}
        }
        XCTAssertEqual(cloud.objectReads, reads)
        XCTAssertEqual(try receiver.pendingPlans(), [])
        let listed = try await receiver.list()
        XCTAssertEqual(listed.map(\.id), [published.id])
        XCTAssertEqual(try Data(contentsOf: existing), Data("independent workspace".utf8))
        let item = try XCTUnwrap(listed.first)
        XCTAssertEqual(item.workspace, a)
        let preview = try await receiver.inspect(item)
        XCTAssertEqual(preview.assets.count, 1)
        XCTAssertEqual(preview.assets.first?.length, 65 * WorkspaceLargeMediaArchive.chunkBytes)
        XCTAssertEqual(preview.assets.first?.kind, .mp4)
        XCTAssertEqual(preview.revision, originalPreview.revision)
        let forged = WorkspaceMediaRecoveryPreview(item: item, revision: String(repeating: "0", count: 64),
                                                   sessionEpoch: epoch, destinationWorkspace: b, plan: preview.plan)
        do {
            _ = try await receiver.recover(forged, resumable: true)
            XCTFail("a different reviewed revision cannot use the retry file")
        } catch WorkspaceIssue.invalid {}
        XCTAssertTrue(cloud.checks.isEmpty)

        // A local hit is never sufficient after remote deletion, permission
        // changes, or logout during an in-flight metadata request.
        let firstID = try XCTUnwrap(cloud.fullBlocks.first)
        let firstObject = cloud.folder.appendingPathComponent(firstID)
        let hold = root.appendingPathComponent("held-object")
        try fm.moveItem(at: firstObject, to: hold)
        do {
            _ = try await receiver.recover(preview, resumable: true)
            XCTFail("missing remote object must not be resurrected")
        } catch WorkspaceMediaDriveFiles.Response.missing {}
        try fm.moveItem(at: hold, to: firstObject)
        cloud.denyDownload = true
        do {
            _ = try await receiver.recover(preview, resumable: true)
            XCTFail("revoked download rights cannot be bypassed")
        } catch WorkspaceIssue.unavailable {}
        cloud.denyDownload = false
        cloud.onNextMetadata = { cloud.authorizeReads = false }
        do {
            _ = try await receiver.recover(preview, resumable: true)
            XCTFail("session loss during a cache check cannot succeed")
        } catch WorkspaceIssue.unavailable {}
        cloud.authorizeReads = true
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backupB.path), [retry.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: retry), sealed)
        XCTAssertEqual(try Data(contentsOf: existing), Data("independent workspace".utf8))
        let previousBlocks = cloud.fullBlocks
        let originalObject = try Data(contentsOf: firstObject)
        var modified = originalObject
        modified[0] ^= 0x08
        try modified.write(to: firstObject)
        do {
            _ = try await receiver.recover(preview, resumable: true)
            XCTFail("changed remote ciphertext cannot be hidden behind a valid partial cache")
        } catch WorkspaceLargeMediaArchive.Issue.invalid {}
        XCTAssertEqual(cloud.fullBlocks, previousBlocks + [firstID], "digest mismatch must fetch and authenticate")
        XCTAssertEqual(try Data(contentsOf: retry), sealed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backupB.path), [retry.lastPathComponent])
        try originalObject.write(to: firstObject)
        cloud.checks = []
        cloud.fullBlocks = []
        var verified: [WorkspaceLargeMediaArchive.RestoreProgress] = []
        let recovered = try await receiver.recover(preview, resumable: true) { verified.append($0) }
        XCTAssertEqual(verified.count, 65)
        XCTAssertEqual(verified.map(\.checkedBytes), (1...65).map { $0 * WorkspaceLargeMediaArchive.chunkBytes })
        XCTAssertEqual(verified.last?.totalBytes, 65 * WorkspaceLargeMediaArchive.chunkBytes)
        XCTAssertEqual(verified.last?.reused, 3)
        XCTAssertEqual(verified.last?.downloaded, 62)
        XCTAssertEqual(cloud.checks, previousBlocks)
        XCTAssertEqual(cloud.fullBlocks.count, 62)
        XCTAssertEqual(Set(previousBlocks + cloud.fullBlocks).count, 65)
        XCTAssertFalse(fm.fileExists(atPath: retry.path))
        XCTAssertEqual(cloud.creates, 68)
        print("PASS interrupted media recovery: 3 encrypted blocks revalidated online, 62 fetched on fresh review; changed scope, lost permission and missing object blocked")
        let stage = recovered.stage
        XCTAssertEqual(stage.plan.assets.first?.approvedSelection, id)
        let asset = try XCTUnwrap(stage.plan.assets.first)
        let restored = try XCTUnwrap(stage.file(for: asset))
        let restoredFile = try FileHandle(forReadingFrom: restored)
        let sourceFile = try FileHandle(forReadingFrom: actual)
        defer { try? restoredFile.close(); try? sourceFile.close() }
        for _ in 0..<65 {
            XCTAssertEqual(try restoredFile.read(upToCount: WorkspaceLargeMediaArchive.chunkBytes),
                           try sourceFile.read(upToCount: WorkspaceLargeMediaArchive.chunkBytes))
        }
        XCTAssertTrue(try restoredFile.read(upToCount: 1)?.isEmpty ?? true)
        XCTAssertEqual(try Data(contentsOf: existing), Data("independent workspace".utf8))
        let foreign = WorkspaceMediaBackupController(files: cloud.client(subject: "foreign-account"), origin: b,
                                                      root: backupB, trial: trialB)
        do {
            _ = try await foreign.recover(item)
            XCTFail("foreign account cannot open authenticated root")
        } catch WorkspaceIssue.invalid {}
        let export = try directory(root, "authorized-output")
        let otherEpoch = WorkspaceMediaBackupController(files: cloud.client(), origin: b, root: backupB, trial: trialB)
        do {
            _ = try await otherEpoch.saveCopy(asset, from: recovered, in: export)
            XCTFail("old consent cannot survive a new login epoch")
        } catch WorkspaceIssue.unavailable {}
        let unrelated = WorkspaceLargeMediaArchive.Asset(id: UUID(), room: 0, message: 0, kind: .png,
                                                          length: 1, sha256: asset.sha256, approvedSelection: id)
        do {
            _ = try await receiver.saveCopy(unrelated, from: recovered, in: export)
            XCTFail("an unselected asset has no export authority")
        } catch WorkspaceIssue.invalid {}
        cloud.authorizeReads = false
        do {
            _ = try await receiver.saveCopy(asset, from: recovered, in: export)
            XCTFail("revoked account cannot authorize an export")
        } catch WorkspaceIssue.unavailable {}
        cloud.authorizeReads = true
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: export.path), [])
        let copied = try await receiver.saveCopy(asset, from: recovered, in: export)
        XCTAssertEqual(copied.lastPathComponent, WorkspaceMediaRecoveryPreview.copiedName(asset))
        XCTAssertEqual(try copied.resourceValues(forKeys: [.fileSizeKey]).fileSize, asset.length)
        let userEdit = Data("keep the existing local copy".utf8)
        try userEdit.write(to: copied, options: .atomic)
        do {
            _ = try await receiver.saveCopy(asset, from: recovered, in: export)
            XCTFail("an existing file must never be overwritten")
        } catch WorkspaceIssue.occupied {}
        XCTAssertEqual(try Data(contentsOf: copied), userEdit)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: export.path), [copied.lastPathComponent])
        XCTAssertEqual(cloud.creates, 68)
        print("PASS recovered media catalog: reviewed 65 MiB file, current epoch and read authorization, non-overwriting explicit copy")
        print("PASS media backup scope: blank listing leaves no files, full restore and different desktop client block writes")
        print("PASS selected 65 MiB Drive fixture: two workspaces, preallocation, lost ACK resume, authenticated staged restore")
    }

    func testReopenedGrantRotatesDuringApprovedRetryWithoutChangingTheTrial() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let first = try directory(root, "source")
        let second = try directory(root, "destination")
        let output = try directory(root, "copies")
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let actual = root.appendingPathComponent("fixture.mp4")
        let data = Data(repeating: 13, count: WorkspaceLargeMediaArchive.chunkBytes * 2)
        try data.write(to: actual)
        let producer = WorkspaceMediaBackupController(files: cloud.client(), origin: UUID(),
            root: first.appendingPathComponent("media", isDirectory: true), trial: first,
            checkContent: { _, _ in }) // opaque fixture; no video decoding claim
        let id = try await producer.prepare(producer.review([actual]))
        let item = try await producer.resume(id)
        let creates = cloud.creates
        cloud.fullBlocks = []

        // Memory-only credential slot, independently reconstructed preferences,
        // actual broker and media adapter. No real Google account or Keychain.
        let suite = "pack-media-login-" + UUID().uuidString
        let session = PackTrialLaunch.Session(workspace: second, id: suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var slot: Data?
        func vault() -> GoogleLoginVault {
            GoogleLoginVault(preferences: PackPreferences(launch: .trial(session), store: defaults),
                read: { slot }, put: { slot = $0 }, erase: { slot = nil })
        }
        let subject = "fixture-account", client = "fixture-desktop-client"
        let epoch = UUID()
        try vault().remember(GoogleRememberedGrant(clientID: client, subject: subject, token: "fixture-initial"))
        let reopened = vault()
        let grant = try XCTUnwrap(try reopened.restore(clientID: client))
        var renewals = 0
        let broker = GoogleLoginRenewal(clientID: client, subject: subject, epoch: epoch,
            remembered: grant, exchange: { incoming in
                renewals += 1
                guard incoming == "fixture-initial", renewals <= 2 else { throw GoogleConnectionError.revoked }
                let access = GoogleIdentity(subject: subject, email: "fixture@example.test",
                    token: "fixture-\(renewals)", expires: Date().addingTimeInterval(300),
                    clientID: client, epoch: UUID())
                return GoogleGrant(identity: access, refreshToken: renewals == 2 ? "fixture-rotated" : nil)
            }, save: { try reopened.remember($0) }, invalidated: { _, _ in XCTFail("unexpected invalidation") })
        let original = try await broker.access()
        let drive = PackDrive(identity: original, cipher: GoogleRoomCipher(subject: subject, secret: .init()),
                              renewal: broker) { _, _ in throw WorkspaceIssue.invalid }
        var active: PackDrive? = drive
        var sameTrial = true
        var challenges = 0
        let adapter = WorkspaceMediaDriveFiles(drive: drive, currentTrial: { sameTrial },
            currentDrive: { active }, transport: { request, limit in
                guard request.httpMethod == "GET" else { throw WorkspaceIssue.invalid }
                if request.url?.query?.contains("sha256Checksum") == true && challenges == 0 {
                    challenges += 1
                    throw GoogleConnectionError.expired
                }
                guard request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-\(renewals)"
                else { throw WorkspaceIssue.unavailable }
                return try cloud.exchange(request, limit: limit)
            })
        let receiver = WorkspaceMediaBackupController(files: adapter, origin: UUID(),
            root: second.appendingPathComponent("media", isDirectory: true), trial: second, epoch: epoch)
        let preview = try await receiver.inspect(item)
        cloud.disconnectAt = 2
        do {
            _ = try await receiver.recover(preview, resumable: true)
            XCTFail("network loss must not publish a stage")
        } catch let error as URLError { XCTAssertEqual(error.code, .networkConnectionLost) }
        XCTAssertEqual(cloud.fullBlocks.count, 1)
        let staged = try await receiver.recover(preview, resumable: true)
        XCTAssertEqual(renewals, 2, "one login restore and one 401 renewal")
        XCTAssertEqual(challenges, 1)
        XCTAssertEqual(cloud.fullBlocks.count, 2)
        XCTAssertEqual(cloud.checks, Array(cloud.fullBlocks.prefix(1)))
        XCTAssertEqual(try reopened.restore(clientID: client)?.token, "fixture-rotated")
        let current = try await broker.access()
        XCTAssertTrue(current.matchesSession(original))
        XCTAssertEqual(staged.preview, preview)
        let asset = try XCTUnwrap(staged.preview.assets.first)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(staged.stage.file(for: asset))), data)
        let before = cloud.objectReads
        sameTrial = false
        do {
            _ = try await receiver.saveCopy(asset, from: staged, in: output)
            XCTFail("a switched trial cannot reuse an earlier approval")
        } catch WorkspaceIssue.unavailable {}
        sameTrial = true
        active = nil
        do {
            _ = try await receiver.saveCopy(asset, from: staged, in: output)
            XCTFail("a disconnected drive cannot deliver a local copy")
        } catch WorkspaceIssue.unavailable {}
        XCTAssertEqual(cloud.objectReads, before)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), [])
        XCTAssertEqual(cloud.creates, creates)
        XCTAssertFalse(defaults.dictionaryRepresentation().description.contains("fixture-rotated"))
        print("PASS media session bridge: restored grant, single 401 rotation on resume, approval retained; trial switch and logout block delivery")
    }

    func testApprovalScopeAndStagedBytesStayPinnedBeforeAnyUpload() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let trial = try directory(root, "trial")
        let stash = trial.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true)
        let source = root.appendingPathComponent("selected-fixture.mp4")
        let content = Data(repeating: 7, count: 512)
        try content.write(to: source)
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let workspace = UUID(), epoch = UUID()
        func controller(subject: String = "fixture-account", client: String = "fixture-desktop-client",
                        selectedEpoch: UUID? = nil, origin: UUID? = nil) -> WorkspaceMediaBackupController {
            WorkspaceMediaBackupController(files: cloud.client(subject: subject, clientID: client),
                                           origin: origin ?? workspace, root: stash, trial: trial, epoch: selectedEpoch ?? epoch,
                                           checkContent: { _, _ in })
        }

        let reviewed = try controller().review([source])
        for mismatched in [controller(subject: "unrelated-account"), controller(client: "another-oauth-client"),
                           controller(selectedEpoch: UUID()), controller(origin: UUID())] {
            do {
                _ = try await mismatched.prepare(reviewed)
                XCTFail("a choice from a different session/scope is not approval")
            } catch WorkspaceIssue.unavailable {}
        }
        XCTAssertEqual(cloud.allocations, 0)
        XCTAssertEqual(cloud.objectReads, 0)
        XCTAssertEqual(cloud.creates, 0)
        XCTAssertFalse(fm.fileExists(atPath: stash.path))

        // Another controller in the same verified scope can proceed; labels
        // do not bind to a transient OAuth access token that may renew.
        let current = controller()
        let id = try await current.prepare(reviewed)
        let dir = stash.appendingPathComponent(id.uuidString, isDirectory: true)
        let staged = try XCTUnwrap(fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                                   .first(where: { $0.lastPathComponent.hasPrefix("approved-") }))
        func setFirstByte(_ value: UInt8) throws {
            let handle = try FileHandle(forWritingTo: staged)
            defer { try? handle.close() }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Data([value]))
        }
        try setFirstByte(9)
        do {
            _ = try await current.resume(id)
            XCTFail("no Drive request may start before the approved local revision verifies")
        } catch WorkspaceLargeMediaArchive.Issue.sourceChanged {}
        XCTAssertEqual(cloud.objectReads, 0)
        XCTAssertEqual(cloud.creates, 0)

        // Synthetic disk edit after the whole-file local check but before
        // the first useful read. A changed chunk never reaches create.
        try setFirstByte(7)
        cloud.beforeNextObjectRead = { try setFirstByte(9) }
        do {
            _ = try await current.resume(id)
            XCTFail("the exact returned chunk must still match the frozen fingerprint")
        } catch WorkspaceLargeMediaArchive.Issue.sourceChanged {}
        XCTAssertEqual(cloud.objectReads, 1)
        XCTAssertEqual(cloud.creates, 0)
        XCTAssertEqual(try Data(contentsOf: source), content)

        try setFirstByte(7)
        _ = try await current.resume(id)
        XCTAssertEqual(cloud.allocations, 1)
        XCTAssertEqual(cloud.creates, 4)
        print("PASS approved media byte fence: wrong client/account/epoch/workspace and changed stage block before upload")
    }

    private static let restartEnv = "PACK_TEST_INTERRUPTED_MEDIA_STAGE"
    private static let destination = UUID(uuidString: "F4C3A998-DC06-4CEE-98A3-EBD9EF49504B")!

    private struct StageFixtureEvidence: Codable {
        let oldStage: String
        let asset: String
        let digest: String
        let cloud: [String: String]
    }

    private func digests(in folder: URL) throws -> [String: String] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: files.map {
            ($0.lastPathComponent, SHA256.hash(data: try Data(contentsOf: $0))
                .map { String(format: "%02x", $0) }.joined())
        })
    }

    private func createInterruptedStage(_ root: URL) async throws {
        let fm = FileManager.default
        let input = try directory(root, "input")
        let a = try directory(root, "source-trial")
        let b = try directory(root, "destination-trial")
        let agents = try directory(b, "Agents")
        let scratch = agents.appendingPathComponent("LargeMediaBackup", isDirectory: true)
        let sourceMovie = try await WorkspaceMediaMovieFixture.make(in: input)
        // Use a valid top-level free-space MP4 box so this short decodable
        // synthetic video spans multiple chunks without GPU/codec variance.
        let padSize = 2 * WorkspaceLargeMediaArchive.chunkBytes
        var boxLength = UInt32(padSize + 8).bigEndian
        var box = withUnsafeBytes(of: &boxLength) { Data($0) }
        box.append(contentsOf: "free".utf8)
        box.append(Data(count: padSize))
        let padded = try FileHandle(forWritingTo: sourceMovie)
        _ = try padded.seekToEnd()
        try padded.write(contentsOf: box)
        try padded.close()
        let duration = try await WorkspaceMediaMovieFixture.decode(sourceMovie)
        guard duration > 0 else { throw WorkspaceIssue.invalid }
        let remote = try DriveFixture(root.appendingPathComponent("fixture-cloud"))
        let source = WorkspaceMediaBackupController(files: remote.client(), origin: UUID(),
            root: a.appendingPathComponent("media", isDirectory: true), trial: a)
        let receiver = WorkspaceMediaBackupController(files: remote.client(), origin: Self.destination,
                                                        root: scratch, trial: b)
        let id = try await source.prepare(source.review([sourceMovie]))
        let item = try await source.resume(id)
        let before = remote.creates
        let preview = try await receiver.inspect(item)
        let complete = try await receiver.recover(preview)
        let asset = try XCTUnwrap(complete.preview.assets.first)
        let verified = try XCTUnwrap(complete.stage.file(for: asset))
        let evidence = StageFixtureEvidence(oldStage: complete.stage.directory.lastPathComponent,
            asset: verified.lastPathComponent, digest: SHA256.hash(data: try Data(contentsOf: verified))
                .map { String(format: "%02x", $0) }.joined(),
            cloud: try digests(in: remote.folder))
        try JSONEncoder().encode(evidence).write(to: root.appendingPathComponent("evidence"), options: .atomic)
        let report = WorkspaceMediaStageReview(workspace: Self.destination, trial: b, scratch: scratch)
        guard report.scan().waiting == 0 else { throw WorkspaceIssue.invalid }
        _ = try await receiver.recover(preview) { progress in
            guard progress.checkedBytes > 0, progress.checkedBytes < progress.totalBytes,
                  remote.creates == before, report.scan().waiting == 0 else {
                XCTFail("must be own active plaintext stage without a Drive write")
                return
            }
            do {
                let all = try fm.contentsOfDirectory(atPath: scratch.path)
                let staged = try XCTUnwrap(all.first { $0.hasPrefix(".pack-media-stage-") && $0 != evidence.oldStage })
                let partial = scratch.appendingPathComponent(staged, isDirectory: true).appendingPathComponent(evidence.asset)
                guard try Data(contentsOf: partial).count == progress.checkedBytes
                else { throw WorkspaceIssue.invalid }
                // Parent can kill only this subprocess after its checked write.
                try Data(String(getpid()).utf8).write(to: root.appendingPathComponent("ready-media"), options: .atomic)
                if Darwin.raise(SIGSTOP) != 0 { XCTFail("failed to stop owned fixture child") }
            } catch { XCTFail("fixture couldn't prove staged bytes before interruption") }
        }
        XCTFail("did not simulate hard interruption")
    }

    private func auditInterruptedStage(_ root: URL) throws {
        let fm = FileManager.default
        let b = root.appendingPathComponent("destination-trial", isDirectory: true)
        let scratch = b.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true)
        let evidence = try JSONDecoder().decode(StageFixtureEvidence.self, from:
            Data(contentsOf: root.appendingPathComponent("evidence")))
        let audit = WorkspaceMediaStageReview(workspace: Self.destination, trial: b, scratch: scratch)
        XCTAssertEqual(audit.scan().waiting, 1)
        XCTAssertFalse(audit.scan().uncertain)
        let listed = try fm.contentsOfDirectory(atPath: scratch.path)
        let ticketName = try XCTUnwrap(listed.first { $0.hasPrefix(".pack-media-inflight-") })
        let stageName = try XCTUnwrap(listed.first { $0.hasPrefix(".pack-media-stage-") && $0 != evidence.oldStage })
        let originalTicket = scratch.appendingPathComponent(ticketName)
        let originalFolder = scratch.appendingPathComponent(stageName, isDirectory: true)
        let old = scratch.appendingPathComponent(evidence.oldStage).appendingPathComponent(evidence.asset)
        let partial = originalFolder.appendingPathComponent(evidence.asset)
        let oldData = try Data(contentsOf: old)
        let partialData = try Data(contentsOf: partial)
        let marker = try Data(contentsOf: originalTicket)
        XCTAssertNil(marker.range(of: Data(root.path.utf8)))
        XCTAssertGreaterThan(partialData.count, 0)
        XCTAssertEqual(SHA256.hash(data: oldData).map { String(format: "%02x", $0) }.joined(), evidence.digest)

        let wrongID = WorkspaceMediaStageReview(workspace: UUID(), trial: b, scratch: scratch)
        XCTAssertEqual(wrongID.scan().waiting, 0)
        XCTAssertTrue(wrongID.scan().uncertain)
        let anotherTrial = try directory(root, "another-trial")
        let transplanted = anotherTrial.appendingPathComponent("media", isDirectory: true)
        try fm.copyItem(at: scratch, to: transplanted)
        let foreign = WorkspaceMediaStageReview(workspace: Self.destination, trial: anotherTrial, scratch: transplanted)
        XCTAssertEqual(foreign.scan().waiting, 0)
        XCTAssertTrue(foreign.scan().uncertain)

        let held = root.appendingPathComponent("held-fixture-stage", isDirectory: true)
        try fm.moveItem(at: originalFolder, to: held)
        try fm.createSymbolicLink(at: originalFolder, withDestinationURL: held)
        XCTAssertEqual(audit.scan().waiting, 0)
        XCTAssertTrue(audit.scan().uncertain)
        try fm.removeItem(at: originalFolder) // only the test's symbolic link
        try fm.createDirectory(at: originalFolder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        XCTAssertEqual(audit.scan().waiting, 0)
        XCTAssertTrue(audit.scan().uncertain)
        try fm.removeItem(at: originalFolder) // only the test's empty replacement
        try fm.moveItem(at: held, to: originalFolder)
        try Data("bad-fixture-receipt".utf8).write(to: originalTicket)
        XCTAssertEqual(audit.scan().waiting, 0)
        XCTAssertTrue(audit.scan().uncertain)
        try marker.write(to: originalTicket)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: originalTicket.path)
        XCTAssertEqual(audit.scan().waiting, 1)
        XCTAssertEqual(try Data(contentsOf: old), oldData)
        XCTAssertEqual(try Data(contentsOf: partial), partialData)
        XCTAssertEqual(try digests(in: root.appendingPathComponent("fixture-cloud")), evidence.cloud)
        try Data(String(getpid()).utf8).write(to: root.appendingPathComponent("audited-media"), options: .withoutOverwriting)
    }

    private func runMediaChild(_ root: URL, id: UUID, seed: Bool) async throws {
        let runner = try XCTUnwrap(Bundle.main.executableURL)
        guard runner.lastPathComponent == "xctest" else { throw WorkspaceIssue.invalid }
        let child = Process()
        child.executableURL = runner
        child.arguments = ["-XCTest",
            "PackCoreTests.WorkspaceMediaBackupControllerTests/testInterruptedMediaRecoveryOwnedStageAfterHardRestart",
            Bundle(for: WorkspaceMediaBackupControllerTests.self).bundleURL.path]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "XCTestConfigurationFilePath")
        env[Self.restartEnv] = id.uuidString
        env[Self.restartEnv + "_PHASE"] = seed ? "seed" : "audit"
        child.environment = env
        let log = root.appendingPathComponent(seed ? "seed.log" : "audit.log")
        try Data().write(to: log, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        child.standardOutput = output
        child.standardError = output
        try child.run()
        defer {
            if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(35))
        let marker = root.appendingPathComponent("ready-media")
        var killed = false
        while child.isRunning {
            if seed, !killed, FileManager.default.fileExists(atPath: marker.path) {
                guard try String(contentsOf: marker, encoding: .utf8) == String(child.processIdentifier),
                      child.isRunning, Darwin.kill(child.processIdentifier, SIGKILL) == 0
                else { throw WorkspaceIssue.invalid }
                killed = true
            }
            if ContinuousClock.now >= deadline { throw WorkspaceIssue.unavailable }
            try await Task.sleep(for: .milliseconds(20))
        }
        child.waitUntilExit()
        let result = seed ? (killed && child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL)
            : (child.terminationReason == .exit && child.terminationStatus == 0)
        guard result else {
            XCTFail("owned media restart fixture failed: \(try String(contentsOf: log, encoding: .utf8).suffix(2400))")
            throw WorkspaceIssue.invalid
        }
        if !seed {
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("audited-media"), encoding: .utf8),
                           String(child.processIdentifier))
        }
    }

    func testInterruptedMediaRecoveryOwnedStageAfterHardRestart() async throws {
        let temp = FileManager.default.temporaryDirectory
        let env = ProcessInfo.processInfo.environment
        if let value = env[Self.restartEnv] {
            let id = try XCTUnwrap(UUID(uuidString: value))
            let root = temp.appendingPathComponent("PackInterruptedMedia-" + id.uuidString, isDirectory: true)
            guard try String(contentsOf: root.appendingPathComponent("nonce"), encoding: .utf8) == value
            else { throw WorkspaceIssue.invalid }
            switch env[Self.restartEnv + "_PHASE"] {
            case "seed": try await createInterruptedStage(root)
            case "audit": try auditInterruptedStage(root)
            default: throw WorkspaceIssue.invalid
            }
            return
        }
        let id = UUID()
        let root = try directory(temp, "PackInterruptedMedia-" + id.uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(id.uuidString.utf8).write(to: root.appendingPathComponent("nonce"), options: .withoutOverwriting)
        try await runMediaChild(root, id: id, seed: true)
        try await runMediaChild(root, id: id, seed: false)
        print("PASS media hard restart: owned partial synthetic MP4 reported read-only; verified stage and fixture Drive bytes unchanged; foreign, replaced and damaged evidence refused")
    }

    func testPortraitMovieThroughPickerDriveStagingAndExport() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let a = try directory(root, "source-trial")
        let b = try directory(root, "destination-trial")
        let input = try directory(root, "selected")
        let output = try directory(root, "copies")
        let original = try await WorkspaceMediaMovieFixture.make(in: input)
        let bytes = try Data(contentsOf: original)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let remote = try DriveFixture(root.appendingPathComponent("appData"))
        let source = WorkspaceMediaBackupController(files: remote.client(), origin: UUID(),
            root: a.appendingPathComponent("media", isDirectory: true), trial: a)
        let destination = WorkspaceMediaBackupController(files: remote.client(), origin: UUID(),
            root: b.appendingPathComponent("media", isDirectory: true), trial: b)

        // No checkContent override: production AVFoundation validation is required.
        let approved = try source.review([original])
        let plan = try await source.prepare(approved)
        let published = try await source.resume(plan)
        let writes = remote.creates
        let listed = try await destination.list()
        XCTAssertEqual(listed, [published])
        let preview = try await destination.inspect(published)
        let asset = try XCTUnwrap(preview.assets.first)
        XCTAssertEqual(asset.kind, .mp4)
        XCTAssertEqual(asset.sha256, digest)
        XCTAssertEqual(asset.length, bytes.count)
        let recovered = try await destination.recover(preview, resumable: true)
        let staged = try XCTUnwrap(recovered.stage.file(for: asset))
        let copy = try await destination.saveCopy(asset, from: recovered, in: output)
        for file in [original, staged, copy] {
            let value = try Data(contentsOf: file)
            XCTAssertTrue(value == bytes)
            XCTAssertEqual(SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined(), digest)
        }
        let duration = try await WorkspaceMediaMovieFixture.decode(copy)
        XCTAssertEqual(remote.creates, writes, "recovery must remain read-only in Drive")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), [copy.lastPathComponent])
        print("PASS synthetic MP4: 360x640 silent, decoded frames 0s + 4s, duration=\(duration)s, source=stage=copy bytes=\(bytes.count) SHA256=\(digest)")
    }

    func testVerifiedPNGPickerAndCorruptRecoveredCopyRefusal() async throws {
        let fm = FileManager.default
        let root = try directory(fm.temporaryDirectory, UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let a = try directory(root, "trial-a")
        let b = try directory(root, "trial-b")
        let old = a.appendingPathComponent(".pack-trial-id")
        try Data("fixture".utf8).write(to: old)
        let local = root.appendingPathComponent("explicit-photo.png")
        let image = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        image.setFillColor(red: 0.7, green: 0.3, blue: 0.1, alpha: 1)
        image.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let target = try XCTUnwrap(CGImageDestinationCreateWithURL(local as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, try XCTUnwrap(image.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        let direct = try Data(contentsOf: local)
        let cloud = try DriveFixture(root.appendingPathComponent("appData"))
        let producer = WorkspaceMediaBackupController(files: cloud.client(), origin: UUID(),
            root: a.appendingPathComponent("media", isDirectory: true), trial: a)
        let client = WorkspaceMediaBackupController(files: cloud.client(), origin: UUID(),
            root: b.appendingPathComponent("media", isDirectory: true), trial: b)
        let selection = try producer.review([local])
        let id = try await producer.prepare(selection)  // Actual ImageIO type check.
        let item = try await producer.resume(id)
        let preview = try await client.inspect(item)
        let staged = try await client.recover(preview)
        let asset = try XCTUnwrap(preview.assets.first)
        let folder = try directory(root, "saved")
        let successful = try await client.saveCopy(asset, from: staged, in: folder)
        XCTAssertEqual(try Data(contentsOf: successful), direct)
        let localStage = try XCTUnwrap(staged.stage.file(for: asset))
        let restoreMarker = b.appendingPathComponent(".pack-restore-request")
        let retryRoot = b.appendingPathComponent("media", isDirectory: true)
        var payloadReads = 0
        cloud.afterMediaRead = { limit in
            if limit == direct.count + 28 { payloadReads += 1 }
            if limit == 32 && payloadReads > 0 {
                try Data("pending full workspace".utf8).write(to: restoreMarker, options: .withoutOverwriting)
            }
        }
        do {
            _ = try await client.recover(preview, resumable: true)
            XCTFail("a full restore staged during final inspection blocks delivery")
        } catch WorkspaceIssue.occupied {}
        cloud.afterMediaRead = nil
        XCTAssertEqual(payloadReads, 1)
        XCTAssertEqual(try Data(contentsOf: localStage), direct, "previously completed stage must survive")
        let retained = try fm.contentsOfDirectory(atPath: retryRoot.path)
        XCTAssertEqual(retained.count, 2)
        XCTAssertTrue(retained.contains(staged.stage.directory.lastPathComponent))
        XCTAssertEqual(retained.filter { $0.hasPrefix(".pack-media-retry-") }.count, 1)
        try fm.removeItem(at: restoreMarker)
        cloud.omitChecksum = true
        cloud.afterMediaRead = { limit in
            if limit == direct.count + 28 { payloadReads += 1 }
        }
        let resumed = try await client.recover(preview, resumable: true)
        cloud.afterMediaRead = nil
        XCTAssertEqual(cloud.checks.count, 1)
        XCTAssertEqual(payloadReads, 2, "no online SHA-256 means a full authenticated download")
        let resumedFile = try XCTUnwrap(resumed.stage.file(for: asset))
        XCTAssertEqual(try Data(contentsOf: resumedFile), direct)
        XCTAssertNotEqual(resumedFile, localStage)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: retryRoot.path).count, 2)
        print("PASS final media restore race: pending workspace blocks delivery, previous PNG survives, absent Drive digest requires full authenticated read")
        // Stop after the last authenticated write but before the final
        // receipt. A progress update at the total is not a completed stage.
        let interrupted = Task { @MainActor in
            do {
                _ = try await client.recover(preview) { update in
                    XCTAssertEqual(update.checkedBytes, update.totalBytes)
                    XCTAssertEqual(update.downloaded, 1)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return false
            } catch is CancellationError { return true }
        }
        let stopped = try await interrupted.value
        XCTAssertTrue(stopped)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: retryRoot.path).count, 2)
        XCTAssertEqual(try Data(contentsOf: localStage), direct)
        print("PASS media progress: cancellation after last checked chunk does not deliver a new stage")
        let edited = try FileHandle(forWritingTo: localStage)
        try edited.seek(toOffset: 4)
        try edited.write(contentsOf: Data([0]))
        try edited.close()
        let empty = try directory(root, "must-remain-empty")
        do {
            _ = try await client.saveCopy(asset, from: staged, in: empty)
            XCTFail("the local stage must be rehashed before committing a copy")
        } catch WorkspaceIssue.invalid {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: empty.path), [])
        XCTAssertEqual(try Data(contentsOf: local), direct)
        XCTAssertEqual(try Data(contentsOf: successful), direct)
        print("PASS recovered PNG: explicit picker path, real image metadata validation, byte-exact copy, corrupted stage leaves no output")
    }

}
