import CryptoKit
import Foundation
import XCTest
@testable import PackApp

final class GoogleHandoffRotationFailureTests: XCTestCase {
    /// Interleave two real Drive readers at the transport boundary, without sleeps.
    /// The directory preflight gets a valid empty list *after* the other reader
    /// loses the session. Even a stale caller still saying "current" must not
    /// be able to publish that list or turn the pending approval into a POST.
    @MainActor
    func testLockedRotationBlocksLateRegistrationAndReopenedReminder() async throws {
        let suite = "pack-handoff-rotation-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = PackTrialLaunch.Session(workspace: URL(fileURLWithPath: "/synthetic"), id: suite)
        let initial = GoogleIdentity(subject: "fixture-A", email: "a@example.test",
                                     token: "old-access", expires: .distantFuture)
        let prior = GoogleRememberedGrant(clientID: initial.clientID, subject: initial.subject,
                                          token: "old-refresh")
        var stored: Data?
        var locked = false
        var reads = 0, rotations = 0, erases = 0
        func openVault(_ store: UserDefaults) -> GoogleLoginVault {
            GoogleLoginVault(preferences: PackPreferences(launch: .trial(session), store: store),
                read: { reads += 1; return stored },
                put: { data in
                    if locked {
                        rotations += 1
                        let value = try JSONDecoder().decode(GoogleRememberedGrant.self, from: data)
                        XCTAssertEqual(value.token, "new-refresh")
                        throw GoogleConnectionError.keychain
                    }
                    stored = data
                }, erase: {
                    erases += 1
                    if locked { throw GoogleConnectionError.keychain }
                    stored = nil
                })
        }
        let vault = openVault(defaults)
        try vault.remember(prior)
        let original = try XCTUnwrap(stored)
        let remembered = try XCTUnwrap(try vault.restore(clientID: initial.clientID))
        XCTAssertEqual(remembered, prior)
        let cipher = GoogleRoomCipher(subject: initial.subject, secret: .init())
        var invalidations: [GoogleConnectionError] = []
        var renewals = 0
        let broker = GoogleLoginRenewal(clientID: initial.clientID, subject: initial.subject,
            epoch: initial.epoch, identity: initial, remembered: remembered, exchange: { token in
                renewals += 1
                XCTAssertEqual(token, prior.token)
                let replacement = GoogleIdentity(subject: initial.subject, email: initial.email,
                    token: "new-access", expires: .distantFuture, clientID: initial.clientID)
                return GoogleGrant(identity: replacement, refreshToken: "new-refresh")
            }, save: { try vault.remember($0) }, invalidated: { epoch, reason in
                XCTAssertEqual(epoch, initial.epoch)
                invalidations.append(reason)
                // Mirror the account's disconnect cleanup; never touch the OS vault.
                do { try vault.forget(); XCTFail("locked cleanup unexpectedly succeeded") }
                catch { XCTAssertEqual(error as? GoogleConnectionError, .keychain) }
            })

        var requests: [String] = []
        let reader = PackDrive(identity: initial, cipher: cipher, renewal: broker) { request, _ in
            requests.append("other " + (request.httpMethod ?? "?"))
            throw GoogleConnectionError.expired
        }
        let service = PackDrive(identity: initial, cipher: cipher, renewal: broker) { request, _ in
            requests.append("directory " + (request.httpMethod ?? "?"))
            guard request.httpMethod == "GET" else {
                XCTFail("registration was sent")
                throw GoogleConnectionError.drive
            }
            if requests.count == 2 {
                locked = true
                do { _ = try await reader.list(); XCTFail("failed rotation allowed a retry") }
                catch { XCTAssertEqual(error as? GoogleConnectionError, .keychain) }
                XCTAssertFalse(broker.active)
            }
            return Data(#"{"files":[]}"#.utf8)
        }
        let directory = GoogleHandoffDirectory()
        _ = try await directory.list(service) { true }
        XCTAssertEqual(directory.state, .absent)
        let offer = try XCTUnwrap(directory.prepare(service, alias: "Studio 2"))
        do {
            _ = try await directory.register(offer, service: service) { true }
            XCTFail("late list advanced registration")
        } catch { XCTAssertEqual(error as? GoogleConnectionError, .unavailable) }
        XCTAssertEqual(directory.state, .unknown)
        XCTAssertNil(directory.prepare(service, alias: "Studio 2"))
        do {
            _ = try await service.list()
            XCTFail("retired broker made another request")
        } catch { XCTAssertEqual(error as? GoogleConnectionError, .unavailable) }
        XCTAssertEqual(requests, ["directory GET", "directory GET", "other GET"])
        XCTAssertEqual(renewals, 1)
        XCTAssertEqual(rotations, 1)
        XCTAssertEqual(invalidations, [.keychain])
        XCTAssertEqual(erases, 1)
        XCTAssertEqual(stored, original)

        locked = false
        let reopened = openVault(try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertFalse(reopened.enabled)
        XCTAssertTrue(reopened.cleanupPending)
        XCTAssertNil(try reopened.restore(clientID: initial.clientID))
        XCTAssertEqual(reads, 1, "unlocking must not read the stale credential")
        try reopened.forget()
        XCTAssertNil(stored)
        XCTAssertEqual(erases, 2)
        XCTAssertFalse(reopened.cleanupPending)
        print("PASS handoff rotation: locked save and cleanup; late directory refused; POST 0; reopened stale reads 0")
    }
}
