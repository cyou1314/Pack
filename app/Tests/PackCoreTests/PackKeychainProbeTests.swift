import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import PackApp

final class PackKeychainProbeTests: XCTestCase {
    private let nonce = "00112233-4455-4677-8899-aabbccddeeff"
    private let other = "33221100-5544-4766-a998-bbcceeddff01"
    private let ci = ["PACK_SYNTHETIC_KEYCHAIN_CI": "1", "GITHUB_ACTIONS": "true",
                      "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS"]

    func testManualNormalLocalOrRealWorkspaceInvocationCannotReachProbe() {
        let arguments = [PackKeychainProbe.argument, "create", nonce]
        let revision = String(repeating: "a", count: 40)
        let bundle = PackTrialLaunch.bundleID
        XCTAssertNotNil(PackKeychainProbe.invocation(arguments: arguments, environment: ci,
                                                     bundleID: bundle, revision: revision))
        for env in [[:], ci.filter { $0.key != "PACK_SYNTHETIC_KEYCHAIN_CI" },
                    ci.merging(["RUNNER_ENVIRONMENT": "self-hosted"]) { _, new in new }] {
            XCTAssertNil(PackKeychainProbe.invocation(arguments: arguments, environment: env,
                                                      bundleID: bundle, revision: revision))
        }
        for input in [arguments + ["--pack-trial-workspace", "/owned"], [PackKeychainProbe.argument, "read-all", nonce],
                      [PackKeychainProbe.argument, "create", "remembered-login-v1"]] {
            XCTAssertNil(PackKeychainProbe.invocation(arguments: input, environment: ci, bundleID: bundle,
                                                      revision: revision))
        }
        XCTAssertNil(PackKeychainProbe.invocation(arguments: arguments, environment: ci,
                                                  bundleID: "com.cyou.pack", revision: revision))
        XCTAssertNil(PackKeychainProbe.invocation(arguments: arguments, environment: ci,
                                                  bundleID: bundle, revision: nil))
        XCTAssertNil(PackKeychainProbe.Item("00112233-4455-0677-8899-aabbccddeeff"))
        XCTAssertNil(PackKeychainProbe.runIfRequested(arguments: [], environment: ci))
    }

    func testScopeProtectionStatusAndCleanup() throws {
        let item = try XCTUnwrap(PackKeychainProbe.Item(nonce))
        let separate = try XCTUnwrap(PackKeychainProbe.Item(other))
        let service = try XCTUnwrap(item.selector[kSecAttrService as String] as? String)
        XCTAssertNotEqual(separate.selector[kSecAttrService as String] as? String, service)
        XCTAssertTrue(service.hasPrefix("com.cyou.pack.trial.ci-only-keychain-probe.v1."))
        XCTAssertEqual(item.selector[kSecAttrAccount as String] as? String, "synthetic-" + nonce)
        XCTAssertNotEqual(separate.selector[kSecAttrAccount as String] as? String, "synthetic-" + nonce)
        XCTAssertTrue((item.selector[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
        XCTAssertEqual(item.selector[kSecUseDataProtectionKeychain as String] as? Bool, true)
        XCTAssertEqual(item.selector[kSecAttrSynchronizable as String] as? Bool, false)

        var written: Data?
        var removed = 0
        var addStatus = errSecMissingEntitlement
        var lockStatus: OSStatus?
        let io = PackKeychainProbe.IO(add: { attributes in
            XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                           kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            XCTAssertEqual(attributes[kSecAttrService as String] as? String, service)
            if addStatus == errSecSuccess { written = attributes[kSecValueData as String] as? Data }
            return addStatus
        }, read: { attributes in
            XCTAssertEqual(attributes[kSecAttrService as String] as? String, service)
            if let lockStatus { return (lockStatus, nil) }
            if let written { return (errSecSuccess, written) }
            return (errSecItemNotFound, nil)
        }, remove: { attributes in
            XCTAssertEqual(attributes.keys.sorted(), item.selector.keys.sorted())
            XCTAssertEqual(attributes[kSecAttrService as String] as? String, service)
            removed += 1
            written = nil
            return errSecSuccess
        })
        XCTAssertEqual(PackKeychainProbe.execute(.create, item: item, io: io), .missingEntitlement)
        XCTAssertNil(written)
        XCTAssertEqual(PackKeychainProbe.execute(.remove, item: item, io: io), .absent)
        XCTAssertEqual(removed, 0)
        addStatus = errSecSuccess
        XCTAssertEqual(PackKeychainProbe.execute(.create, item: item, io: io), .created)
        lockStatus = errSecInteractionNotAllowed
        XCTAssertEqual(PackKeychainProbe.execute(.check, item: item, io: io), .interactionBlocked)
        XCTAssertEqual(PackKeychainProbe.execute(.remove, item: item, io: io), .interactionBlocked)
        XCTAssertEqual(removed, 0)
        lockStatus = nil
        let valid = written
        written = Data("unexpected synthetic bytes".utf8)
        XCTAssertEqual(PackKeychainProbe.execute(.remove, item: item, io: io), .mismatch)
        XCTAssertEqual(removed, 0)
        written = valid
        XCTAssertEqual(PackKeychainProbe.execute(.check, item: item, io: io), .verified)
        XCTAssertEqual(PackKeychainProbe.execute(.remove, item: item, io: io), .removed)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(PackKeychainProbe.execute(.check, item: item, io: io), .absent)
        print("PASS synthetic Keychain diagnostic: strict scope; no fallback; denied ACL and mismatched records not removed")
    }
}
