import CryptoKit
import Foundation
import XCTest
@testable import PackApp

final class GoogleLoginRenewalTests: XCTestCase {
    private let client = "synthetic-client"
    private let subject = "subject-A"

    private func identity(_ token: String, subject: String? = nil, epoch: UUID = UUID(),
                          seconds: Double = 180) -> GoogleIdentity {
        GoogleIdentity(subject: subject ?? self.subject, email: "fixture@example.test",
                       token: token, expires: Date().addingTimeInterval(seconds),
                       clientID: client, epoch: epoch)
    }

    private var persisted: GoogleRememberedGrant {
        GoogleRememberedGrant(clientID: client, subject: subject, token: "synthetic-refresh")
    }

    private let listing = "https://www.googleapis.com/drive/v3/files?spaces=appDataFolder"

    @MainActor
    func testMissingSigningPermissionNeverUsesExistingReminderOrPersistsANewOne() throws {
        let bundle = "com.cyou.pack.trial"
        let noPermission = GoogleLoginPersistencePreflight.evaluate(bundleID: bundle, appID: nil, groups: [])
        XCTAssertEqual(noPermission, .missingEntitlement)
        XCTAssertFalse(noPermission.requestOfflineConsent(userOptedIn: true))
        XCTAssertTrue(noPermission.detail.contains("仅本次会话"))
        XCTAssertTrue(noPermission.detail.contains("钥匙串签名权限"))
        let comparable = GoogleLoginPersistencePreflight.evaluate(bundleID: bundle,
            appID: "AB12345XYZ." + bundle, groups: [])
        XCTAssertEqual(comparable, .eligible)
        XCTAssertFalse(comparable.requestOfflineConsent(userOptedIn: false))
        XCTAssertTrue(comparable.requestOfflineConsent(userOptedIn: true))
        let group = GoogleLoginPersistencePreflight.evaluate(bundleID: bundle,
            appID: nil, groups: ["AB12345XYZ.pack-only"])
        XCTAssertEqual(group, .eligible)
        let malformed = GoogleLoginPersistencePreflight.evaluate(bundleID: bundle,
            appID: "AB12345XYZ.other", groups: ["com.apple.token", "AB12345XYZ.*", "bad/group"])
        XCTAssertEqual(malformed, .missingEntitlement)
        XCTAssertEqual(GoogleLoginPersistencePreflight.evaluate(bundleID: "", appID: nil, groups: []), .unavailable)

        let suite = "pack-keychain-signing-test-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = PackPreferences(launch: .regular, store: defaults)
        var bytes: Data?
        let prior = GoogleLoginVault(preferences: preferences, read: { bytes },
                                     put: { bytes = $0 }, erase: { bytes = nil })
        try prior.remember(persisted)
        let existing = try XCTUnwrap(bytes)
        let blocked = GoogleLoginVault(preferences: preferences, read: {
            XCTFail("blocked app must not read old token"); return nil
        }, put: { _ in
            XCTFail("blocked app must not save a token or fall back")
        }, erase: {
            XCTFail("the preflight itself must not attempt credential cleanup")
        }, persistenceAllowed: noPermission.allowsSelection)
        XCTAssertTrue(blocked.enabled)
        XCTAssertNil(try blocked.restore(clientID: client))
        XCTAssertThrowsError(try blocked.remember(persisted))
        XCTAssertEqual(bytes, existing)
        XCTAssertFalse(defaults.dictionaryRepresentation().description.contains(persisted.token))

        let configured = GoogleDesktopClient(client_id: client, client_secret: "fixture")
        let consent = noPermission.requestOfflineConsent(userOptedIn: true)
        let url = try XCTUnwrap(GoogleOAuth.authorizationURL(client: configured, redirect: "http://127.0.0.1:49100/",
                                        state: "fixture-state", verifier: "fixture-verifier", remember: consent))
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertFalse(query.contains(where: { $0.name == "access_type" }))
        XCTAssertTrue(query.contains(where: { $0.name == "prompt" && $0.value == "select_account" }))
        print("PASS Google persistence preflight: unsigned profile stays session-only, no OAuth offline grant or token vault I/O")
    }

    func testOfflineConsentIsOnlyRequestedWhenExplicitlySelected() throws {
        let desktop = GoogleDesktopClient(client_id: client, client_secret: "not-in-a-browser-link")
        func items(_ remember: Bool) throws -> [String: String] {
            let url = try XCTUnwrap(GoogleOAuth.authorizationURL(client: desktop, redirect: "http://127.0.0.1:49100/",
                                                                 state: "fixture-state", verifier: "fixture-verifier",
                                                                 remember: remember))
            XCTAssertEqual(url.host, "accounts.google.com")
            let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            return Dictionary(uniqueKeysWithValues: query.compactMap { item in item.value.map { (item.name, $0) } })
        }
        let online = try items(false), offline = try items(true)
        XCTAssertNil(online["access_type"])
        XCTAssertEqual(online["prompt"], "select_account")
        XCTAssertEqual(offline["access_type"], "offline")
        XCTAssertEqual(offline["prompt"], "select_account consent")
        XCTAssertEqual(offline["scope"], online["scope"])
        XCTAssertNil(offline["client_secret"])
        XCTAssertNil(offline["code_verifier"])
        XCTAssertEqual(offline["code_challenge_method"], "S256")
    }

    @MainActor
    func testTwentyDriveReadersShareOneRenewalAndKeepWorkspaceScope() async throws {
        let original = identity("expired-by-server")
        var exchanges = 0, oldRequests = 0, goodRequests = 0
        var saved: [GoogleRememberedGrant] = []
        let broker = GoogleLoginRenewal(clientID: client, subject: subject, epoch: original.epoch,
            identity: original, remembered: persisted, exchange: { token in
                exchanges += 1
                XCTAssertEqual(token, self.persisted.token)
                try await Task.sleep(for: .milliseconds(15))
                return GoogleGrant(identity: self.identity("new-access"), refreshToken: "rotated-refresh")
            }, save: { saved.append($0) }, invalidated: { _, _ in XCTFail("unexpected invalidation") })
        let service = PackDrive(identity: original,
                                cipher: GoogleRoomCipher(subject: subject, secret: .init()), renewal: broker) { request, limit in
            XCTAssertEqual(request.url?.host, "www.googleapis.com")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(limit, 1024)
            let header = request.value(forHTTPHeaderField: "Authorization")
            if header == "Bearer expired-by-server" {
                oldRequests += 1
                throw GoogleConnectionError.expired
            }
            XCTAssertEqual(header, "Bearer new-access")
            goodRequests += 1
            return Data("fixture".utf8)
        }
        let calls = (1...20).map { _ in Task { try await service.call(self.listing, limit: 1024) } }
        for call in calls {
            let data = try await call.value
            XCTAssertEqual(data, Data("fixture".utf8))
        }
        XCTAssertEqual(exchanges, 1)
        XCTAssertGreaterThan(oldRequests, 0)
        XCTAssertLessThanOrEqual(oldRequests, 20)
        XCTAssertEqual(goodRequests, 20)
        XCTAssertEqual(saved.map(\.token), ["rotated-refresh"])
        XCTAssertTrue(service.identity.token.isEmpty)
        let refreshed = try await broker.access()
        XCTAssertTrue(original.matchesSession(refreshed))
        XCTAssertNotEqual(original.token, refreshed.token)
        let workspace = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/synthetic-trial"),
                                                id: "physical-trial-one")
        let other = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/other-trial"),
                                            id: "physical-trial-two")
        XCTAssertNoThrow(try WorkspaceRecovery.requireIdentity(service.identity, current: refreshed.accountLabel,
                           session: workspace, active: workspace))
        XCTAssertThrowsError(try WorkspaceRecovery.requireIdentity(service.identity, current: refreshed.accountLabel,
                             session: workspace, active: other))
        let sameMail = identity("new-access", subject: "subject-B", epoch: refreshed.epoch)
        XCTAssertThrowsError(try WorkspaceRecovery.requireIdentity(service.identity, current: sameMail,
                             session: workspace, active: workspace))
        XCTAssertThrowsError(try WorkspaceRecovery.requireIdentity(service.identity, current: identity("new-access"),
                             session: workspace, active: workspace))
        print("PASS Google renewal: 20 readers, 1 exchange, 1 stored rotation, same logical scope")
    }

    @MainActor
    func testGoogleDriveDoesNotReplayPostAndGetStopsAtSecond401() async throws {
        let original = identity("old-access")
        var requests: [String] = []
        var exchanges = 0
        var invalidated: [GoogleConnectionError] = []
        let broker = GoogleLoginRenewal(clientID: client, subject: subject, epoch: original.epoch,
            identity: original, remembered: persisted, exchange: { _ in
                exchanges += 1
                return GoogleGrant(identity: self.identity("replacement-\(exchanges)"), refreshToken: nil)
            }, save: { _ in XCTFail("no refresh replacement") }, invalidated: { _, reason in invalidated.append(reason) })
        let service = PackDrive(identity: original,
                                cipher: GoogleRoomCipher(subject: subject, secret: .init()), renewal: broker) { request, _ in
            requests.append(request.httpMethod ?? "")
            throw GoogleConnectionError.expired
        }
        do {
            _ = try await service.upload(name: "fixture", properties: ["kind":"fixture"], data: Data("x".utf8))
            XCTFail("POST must not recover by replay")
        } catch { XCTAssertEqual(error as? GoogleConnectionError, .expired) }
        XCTAssertEqual(requests, ["POST"])
        XCTAssertEqual(exchanges, 0)
        do {
            _ = try await service.list()
            XCTFail("2nd rejection must stop")
        } catch { XCTAssertEqual(error as? GoogleConnectionError, .expired) }
        XCTAssertEqual(requests, ["POST", "GET", "GET"])
        XCTAssertEqual(exchanges, 2)
        XCTAssertEqual(invalidated, [.expired])
        XCTAssertFalse(broker.active)
        do { _ = try await service.list(); XCTFail("closed broker sent another request") }
        catch { XCTAssertEqual(error as? GoogleConnectionError, .unavailable) }
        XCTAssertEqual(requests.count, 3)
        print("PASS Google retry: POST once; GET one retry; repeated rejection retires session")
    }

    @MainActor
    func testOptInVaultReopenRevocationAndLockedSignOut() async throws {
        let id = "pack-google-renewal-" + UUID().uuidString
        let session = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/synthetic"), id: id)
        let preferences = PackPreferences(launch: .trial(session), store: try XCTUnwrap(UserDefaults(suiteName: id)))
        defer { preferences.store.removePersistentDomain(forName: id) }
        var stored: Data?
        var reads = 0
        var erases = 0
        var locked = false
        func openVault(_ preferences: PackPreferences) -> GoogleLoginVault {
            GoogleLoginVault(preferences: preferences, read: { reads += 1; return stored },
                put: { stored = $0 }, erase: {
                    erases += 1
                    if locked { throw GoogleConnectionError.keychain }
                    stored = nil
                })
        }
        let vault = openVault(preferences)
        XCTAssertNil(try vault.restore(clientID: client))
        XCTAssertEqual(reads, 0)
        try vault.remember(persisted)
        let reopened = openVault(PackPreferences(launch: .trial(session), store: try XCTUnwrap(UserDefaults(suiteName: id))))
        let cached = try XCTUnwrap(try reopened.restore(clientID: client))
        XCTAssertEqual(cached, persisted)
        XCTAssertThrowsError(try reopened.restore(clientID: "wrong-client"))
        XCTAssertFalse(preferences.store.dictionaryRepresentation().description.contains(persisted.token))

        var refreshes = 0
        let broker = GoogleLoginRenewal(clientID: client, subject: subject, remembered: cached,
            exchange: { token in
                refreshes += 1
                XCTAssertEqual(token, self.persisted.token)
                if refreshes > 1 { throw GoogleConnectionError.revoked }
                return GoogleGrant(identity: self.identity("fresh-access"), refreshToken: nil)
            }, save: { _ in XCTFail("missing replacement must preserve old token") },
            invalidated: { _, reason in
                XCTAssertEqual(reason, .revoked)
                do { try reopened.forget() }
                catch { XCTFail("failed to remove revoked fixture grant: \(error)") }
            })
        let user = try await broker.access()
        XCTAssertEqual(user.subject, subject)
        XCTAssertEqual(try reopened.restore(clientID: client), persisted)
        do {
            _ = try await broker.access(now: Date().addingTimeInterval(200))
            XCTFail("revoked")
        } catch { XCTAssertEqual(error as? GoogleConnectionError, .revoked) }
        XCTAssertEqual(refreshes, 2)
        XCTAssertEqual(erases, 1)
        XCTAssertNil(stored)
        XCTAssertFalse(reopened.enabled)
        XCTAssertNil(try reopened.restore(clientID: client))

        try reopened.remember(persisted)
        locked = true
        XCTAssertThrowsError(try reopened.forget())
        XCTAssertNotNil(stored)
        XCTAssertTrue(reopened.cleanupPending)
        let before = reads
        XCTAssertNil(try openVault(preferences).restore(clientID: client))
        XCTAssertEqual(reads, before)
        locked = false
        let retry = openVault(preferences)
        try retry.forget()
        XCTAssertFalse(retry.cleanupPending)
        XCTAssertNil(stored)
        print("PASS Google vault: explicit opt-in, reopen, revocation and locked-keychain sign-out")
    }

    @MainActor
    func testLateRenewalAndWrongSubjectNeverCommit() async throws {
        var entered = false
        var finish: CheckedContinuation<GoogleGrant, Never>?
        let broker = GoogleLoginRenewal(clientID: client, subject: subject, remembered: persisted,
            exchange: { _ in
                await withCheckedContinuation { continuation in
                    finish = continuation
                    entered = true
                }
            }, save: { _ in XCTFail("stale rotation written") }, invalidated: { _, _ in XCTFail("stale invalidation") })
        let pending = Task { try await broker.access() }
        let deadline = Date().addingTimeInterval(2)
        while !entered && Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        guard let finish else { pending.cancel(); return XCTFail("refresh never entered") }
        broker.stop()
        finish.resume(returning: GoogleGrant(identity: identity("late-access"), refreshToken: "late-rotation"))
        do { _ = try await pending.value; XCTFail("late response revived broker") }
        catch { XCTAssertEqual(error as? GoogleConnectionError, .unavailable) }
        XCTAssertFalse(broker.active)

        var refused = false
        let wrong = GoogleLoginRenewal(clientID: client, subject: subject, remembered: persisted,
            exchange: { _ in GoogleGrant(identity: self.identity("different", subject: "subject-B"),
                                         refreshToken: "different-rotation") },
            save: { _ in XCTFail("wrong subject written") },
            invalidated: { _, reason in refused = reason == .revoked })
        do { _ = try await wrong.access(); XCTFail("same mail cannot authorize another subject") }
        catch { XCTAssertEqual(error as? GoogleConnectionError, .revoked) }
        XCTAssertTrue(refused && !wrong.active)
        print("PASS Google epoch: logout fences late renewal; changed subject rejected")
    }
}
