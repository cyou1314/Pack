import Darwin
import Foundation
import LocalAuthentication
import Security

/// A pre-GUI, CI-only diagnostic, not the Google vault. Its keys are scoped
/// to one random synthetic probe. Nothing ever reads or changes an account,
/// workspace preference, legacy keychain item or stored login credential.
enum PackKeychainProbe {
    static let trialBundleID = "com.cyou.pack.trial"
    static let argument = "--pack-trial-keychain-probe"
    private static let scope = "com.cyou.pack.trial.ci-only-keychain-probe.v1."

    enum Step: String { case create, check, remove }
    enum Result: String {
        case created, verified, removed, absent
        case missingEntitlement = "missing-entitlement"
        case interactionBlocked = "interaction-blocked"
        case authenticationBlocked = "authentication-blocked"
        case keychainUnavailable = "keychain-unavailable"
        case occupied, mismatch, unexpected, refused
    }

    struct Item {
        let nonce: String

        init?(_ nonce: String) {
            guard let uuid = UUID(uuidString: nonce), uuid.uuidString.lowercased() == nonce,
                  nonce.utf8.count == 36, nonce[nonce.index(nonce.startIndex, offsetBy: 14)] == "4",
                  "89ab".contains(nonce[nonce.index(nonce.startIndex, offsetBy: 19)]) else { return nil }
            self.nonce = nonce
        }

        var value: Data { Data(("pack synthetic record, no secret|" + nonce).utf8) }
        var selector: [String: Any] {
            let context = LAContext()
            context.interactionNotAllowed = true
            return [kSecClass as String: kSecClassGenericPassword,
             kSecAttrService as String: PackKeychainProbe.scope + nonce,
             kSecAttrAccount as String: "synthetic-" + nonce,
             kSecAttrSynchronizable as String: false,
             kSecUseDataProtectionKeychain as String: true,
             kSecUseAuthenticationContext as String: context]
        }
    }

    static func invocation(arguments: [String], environment: [String: String], bundleID: String?,
                           revision: String?) -> (Step, Item)? {
        guard arguments.count == 3, arguments[0] == argument,
              environment["PACK_SYNTHETIC_KEYCHAIN_CI"] == "1",
              environment["GITHUB_ACTIONS"] == "true",
              environment["RUNNER_ENVIRONMENT"] == "github-hosted",
              environment["RUNNER_OS"] == "macOS",
              bundleID == trialBundleID,
              let revision, revision.utf8.count == 40,
              revision.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let step = Step(rawValue: arguments[1]), let item = Item(arguments[2]) else { return nil }
        return (step, item)
    }

    static func runIfRequested(arguments: [String], environment: [String: String]) -> Int32? {
        guard arguments.contains(argument) else { return nil }
        let revision = Bundle.main.object(forInfoDictionaryKey: "PackTrialRevision") as? String
        guard let (step, item) = invocation(arguments: arguments, environment: environment,
                                           bundleID: Bundle.main.bundleIdentifier, revision: revision),
              isValidSignature() else {
            print("PACK_SYNTHETIC_KEYCHAIN_PROBE=refused")
            return 64
        }
        let result = execute(step, item: item, io: .system)
        print("PACK_SYNTHETIC_KEYCHAIN_PROBE=" + result.rawValue)
        return 0
    }

    private static func isValidSignature() -> Bool {
        var code: SecCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code else { return false }
        return SecCodeCheckValidity(code, flags, nil) == errSecSuccess
    }

    struct IO {
        var add: ([String: Any]) -> OSStatus
        var read: ([String: Any]) -> (OSStatus, Data?)
        var remove: ([String: Any]) -> OSStatus

        static let system = Self(add: { SecItemAdd($0 as CFDictionary, nil) },
            read: { attributes in
                var item: CFTypeRef?
                let status = SecItemCopyMatching(attributes as CFDictionary, &item)
                return (status, item as? Data)
            }, remove: { SecItemDelete($0 as CFDictionary) })
    }

    static func execute(_ step: Step, item: Item, io: IO) -> Result {
        switch step {
        case .create:
            var attributes = item.selector
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            attributes[kSecValueData as String] = item.value
            let result = io.add(attributes)
            return result == errSecSuccess ? .created : classify(result)
        case .check, .remove:
            var attributes = item.selector
            attributes[kSecReturnData as String] = true
            attributes[kSecMatchLimit as String] = kSecMatchLimitOne
            let (status, data) = io.read(attributes)
            guard status == errSecSuccess else { return classify(status) }
            guard data == item.value else { return .mismatch }
            if step == .check { return .verified }
            // An entry of unknown provenance is never removed. Only this
            // nonce's exact service and account are in the selector.
            let result = io.remove(item.selector)
            return result == errSecSuccess ? .removed : classify(result)
        }
    }

    private static func classify(_ value: OSStatus) -> Result {
        switch value {
        case errSecMissingEntitlement: return .missingEntitlement
        case errSecInteractionNotAllowed, errSecUserCanceled: return .interactionBlocked
        case errSecAuthFailed: return .authenticationBlocked
        case errSecNotAvailable, errSecNoSuchKeychain: return .keychainUnavailable
        case errSecItemNotFound: return .absent
        case errSecDuplicateItem: return .occupied
        default: return .unexpected
        }
    }
}


/// Compiled as a one-use diagnostic executable by the hosted test. This
/// file is not in the Package.swift application target or in the trial ZIP.
@main
enum SyntheticProbeMain {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--synthetic-probe-self-test"] {
            Self.checkScope()
            print("PACK_SYNTHETIC_KEYCHAIN_SELFTEST=VERIFIED")
            return
        }
        let result = PackKeychainProbe.runIfRequested(arguments: arguments,
                                                       environment: ProcessInfo.processInfo.environment)
        Darwin.exit(result ?? 64)
    }

    private static func checkScope() {
        let nonce = "00112233-4455-4677-8899-aabbccddeeff"
        let other = "33221100-5544-4766-a998-bbcceeddff01"
        let ci = ["PACK_SYNTHETIC_KEYCHAIN_CI": "1", "GITHUB_ACTIONS": "true",
                  "RUNNER_ENVIRONMENT": "github-hosted", "RUNNER_OS": "macOS"]
        let bundleID = PackKeychainProbe.trialBundleID
        let revision = String(repeating: "a", count: 40)
        let steps = [PackKeychainProbe.argument, "create", nonce]
        precondition(PackKeychainProbe.invocation(arguments: steps, environment: ci,
                                                  bundleID: bundleID, revision: revision) != nil)
        precondition(PackKeychainProbe.invocation(arguments: steps, environment: [:],
                                                  bundleID: bundleID, revision: revision) == nil)
        precondition(PackKeychainProbe.invocation(arguments: steps, environment: ci,
                                                  bundleID: "com.cyou.pack", revision: revision) == nil)
        precondition(PackKeychainProbe.invocation(arguments: steps + ["--pack-trial-workspace", "/ignore"],
                                                  environment: ci, bundleID: bundleID, revision: revision) == nil)
        guard let item = PackKeychainProbe.Item(nonce), let distinct = PackKeychainProbe.Item(other) else {
            preconditionFailure("invalid synthetic fixture")
        }
        let service = kSecAttrService as String
        let account = kSecAttrAccount as String
        precondition((item.selector[service] as? String)?.hasSuffix(nonce) == true)
        precondition((item.selector[service] as? String) != (distinct.selector[service] as? String))
        precondition((item.selector[account] as? String) != (distinct.selector[account] as? String))
        precondition(item.selector[kSecAttrSynchronizable as String] as? Bool == false)
        precondition(item.selector[kSecUseDataProtectionKeychain as String] as? Bool == true)
        precondition((item.selector[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)

        var value: Data?
        var locked = false
        var deletions = 0
        var addStatus = errSecMissingEntitlement
        let io = PackKeychainProbe.IO(add: { attributes in
            precondition((attributes[kSecAttrAccessible as String] as? String)
                         == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            if addStatus == errSecSuccess { value = attributes[kSecValueData as String] as? Data }
            return addStatus
        }, read: { _ in
            if locked { return (errSecInteractionNotAllowed, nil) }
            if let value { return (errSecSuccess, value) }
            return (errSecItemNotFound, nil)
        }, remove: { attributes in
            precondition((attributes[service] as? String) == (item.selector[service] as? String))
            precondition((attributes[account] as? String) == (item.selector[account] as? String))
            value = nil
            deletions += 1
            return errSecSuccess
        })
        precondition(PackKeychainProbe.execute(.create, item: item, io: io) == .missingEntitlement)
        addStatus = errSecSuccess
        precondition(PackKeychainProbe.execute(.create, item: item, io: io) == .created)
        let original = value
        locked = true
        precondition(PackKeychainProbe.execute(.remove, item: item, io: io) == .interactionBlocked)
        locked = false
        value = Data("wrong synthetic witness".utf8)
        precondition(PackKeychainProbe.execute(.remove, item: item, io: io) == .mismatch)
        precondition(deletions == 0)
        value = original
        precondition(PackKeychainProbe.execute(.check, item: item, io: io) == .verified)
        precondition(PackKeychainProbe.execute(.remove, item: item, io: io) == .removed)
        precondition(PackKeychainProbe.execute(.check, item: item, io: io) == .absent)
        precondition(deletions == 1)
    }
}
