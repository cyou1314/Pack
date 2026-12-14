import CryptoKit
import PackCore
import XCTest
@testable import PackApp

final class GoogleRoomTests: XCTestCase {
    func testWorkspaceRejectsUnrecognizedFilesAndMalformedJobs() throws {
        let empty = Data("{}".utf8).base64EncodedString()
        XCTAssertThrowsError(try AgentExecutionJournal.validateWorkspace(["../config.json": empty]))
        XCTAssertThrowsError(try AgentExecutionJournal.validateWorkspace(["agent-provisioning.json": empty]))
        XCTAssertThrowsError(try AgentExecutionJournal.validateWorkspace(["LongTasks/11111111-2222-3333-4444-555555555555.json": empty]))
        XCTAssertNoThrow(try AgentExecutionJournal.validateWorkspace([
            "agent-registry.json": Data(#"{"schemaVersion":1,"profiles":[]}"#.utf8).base64EncodedString()
        ]))
    }

    func testWorkspaceAccountAndBackupBinding() throws {
        let id = String(repeating: "a", count: 32)
        let data = Data("room memory and results".utf8)
        let secret = SymmetricKey(size: .bits256)
        let key = secret.withUnsafeBytes { Data($0) }
        let sealed = try WorkspaceArchive.seal(data, key: secret, subject: "account", id: id)
        XCTAssertEqual(try WorkspaceArchive.open(sealed, key: key, subject: "account", id: id), data)
        XCTAssertThrowsError(try WorkspaceArchive.open(sealed, key: key, subject: "other", id: id))
        XCTAssertThrowsError(try WorkspaceArchive.open(sealed, key: key, subject: "account", id: "different"))
        var changed = sealed
        changed[13] ^= 1
        XCTAssertThrowsError(try WorkspaceArchive.open(changed, key: key, subject: "account", id: id))
    }

    func testWorkspaceManifestGuards() throws {
        let id = String(repeating: "b", count: 32)
        let name = "workspace-" + id
        func check(_ parts: [String], _ bytes: Int = 100) throws {
            try WorkspaceArchive.Manifest(version: 1, id: id, keyFile: "key", parts: parts, bytes: bytes)
                .validate(name: name)
        }
        try check(["p1"])
        try check(["p1", "p2"], WorkspaceArchive.chunkSize + 1)
        XCTAssertThrowsError(try check(["../../token"]))
        XCTAssertThrowsError(try check(["key"]))
        XCTAssertThrowsError(try check(["p1", "p1"], WorkspaceArchive.chunkSize + 1))
        XCTAssertThrowsError(try check(["p1"], Int.max))
        XCTAssertThrowsError(try check([]))
    }

    func testWorkspaceEnvelopeAndStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("snapshot")
        let data = Data(#"{"schema":1,"agents":{},"tables":{"rooms":[{}],"messages":[],"tasks":[],"skills":[],"collaboration_room_extensions":[],"member_memory":[],"attachments":[]}}"#.utf8)
        XCTAssertTrue(FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]))
        let header = WorkspaceHeader(id: String(repeating: "c", count: 32), drafts: ["room": "a\nb"], seen: [:],
                                     room: "room", repository: nil)
        let packed = try await WorkspaceArchive.pack(file: file, bytes: data.count, prefs: header)
        XCTAssertTrue(try WorkspaceArchive.summary(packed, id: header.id).contains("群聊 1"))
        XCTAssertThrowsError(try WorkspaceArchive.summary(packed, id: "wrong"))
        try WorkspaceArchive.stage(packed, in: root)
        XCTAssertThrowsError(try WorkspaceArchive.stage(packed, in: root))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(".pack-restore-request")), packed)
    }

    func testPKCEAndLoopbackBinding() {
        XCTAssertEqual(GoogleOAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let request = "GET /?state=one&code=a%2Bb HTTP/1.1\r\nHost: 127.0.0.1:8712\r\n\r\n"
        XCTAssertEqual(GoogleOAuth.callback(request, state: "one", port: 8712), "a+b")
        XCTAssertNil(GoogleOAuth.callback(request, state: "two", port: 8712))
        XCTAssertNil(GoogleOAuth.callback(request, state: "one", port: 8794))
        let duplicate = request.replacingOccurrences(of: "state=one", with: "state=one&state=one")
        XCTAssertNil(GoogleOAuth.callback(duplicate, state: "one", port: 8712))
    }

    func testOnlyInstalledClientConfigurationAccepted() throws {
        let client = #"{"installed":{"client_id":"012345-test.apps.googleusercontent.com","auth_uri":"https://ignored.invalid"}}"#
        XCTAssertEqual(try GoogleDesktopClient.read(Data(client.utf8)).client_id, "012345-test.apps.googleusercontent.com")
        XCTAssertThrowsError(try GoogleDesktopClient.read(Data(client.replacingOccurrences(of: "installed", with: "web").utf8)))
        XCTAssertThrowsError(try GoogleDesktopClient.read(Data("{}".utf8)))
    }

    func testTransferBindsBothMacsAndGoogleIdentity() throws {
        let from = GoogleRoomCipher(subject: "test-account", secret: .init())
        let to = GoogleRoomCipher(subject: "test-account", secret: .init())
        let third = GoogleRoomCipher(subject: "test-account", secret: .init())
        let other = GoogleRoomCipher(subject: "other-account", secret: to.secret)
        let batch = RoomTransfer(id: "0123456789abcdef0123456789abcdef", version: 1,
            title: "Project", brief: "Goal", memory: "Private decision",
            items: [.init(source: 4, work: "Task", checkpoint: "Saved progress", review: false)])
        let recipient = PackMac(name: "Laptop", key: to.publicKey)
        let data = try from.seal(batch, to: recipient)
        XCTAssertNil(data.range(of: Data("Private decision".utf8)))
        let recovered = try to.open(data, sender: from.publicKey)
        XCTAssertEqual(recovered.items.first?.checkpoint, "Saved progress")
        XCTAssertEqual(recovered.operation?.uuidString.lowercased().replacingOccurrences(of: "-", with: ""), batch.id)
        XCTAssertThrowsError(try other.open(data, sender: from.publicKey))
        XCTAssertThrowsError(try third.open(data, sender: from.publicKey))
        XCTAssertThrowsError(try to.open(data, sender: third.publicKey))
        var altered = data
        altered[altered.count - 1] ^= 1
        XCTAssertThrowsError(try to.open(altered, sender: from.publicKey))
    }
}
