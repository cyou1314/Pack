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
    var listings = 0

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
        let id = "file-\(catalog.count)"
        data[id] = bytes
        var metadata = tags
        metadata["app"] = namespace
        catalog.append(.init(id: id, name: name, appProperties: metadata, createdTime: nil))
        if loseAck && tags["kind"] == "revision-v2" { throw URLError(.networkConnectionLost) }
        return id
    }
}

final class WorkspaceCoordinatorTests: XCTestCase {
    private func snapshot() throws -> HistoryContent {
        let header = WorkspaceHeader(id: String(repeating: "d", count: 32), drafts: [:], seen: [:],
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
