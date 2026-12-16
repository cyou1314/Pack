import CryptoKit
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
    private final class DriveFixture {
        enum Fault: Error { case lostACK }
        let folder: URL
        var reserved = Set<String>()
        var creates = 0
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
                XCTAssertEqual(request.httpMethod, "POST")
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
        let published = try await source().resume(id)
        XCTAssertEqual(cloud.creates, 68)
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
