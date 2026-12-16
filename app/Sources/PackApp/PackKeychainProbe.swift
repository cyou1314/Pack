import Foundation
import LocalAuthentication
import Security

/// A pre-GUI, CI-only diagnostic, not the Google vault. Its keys are scoped
/// to one random synthetic probe. Nothing ever reads or changes an account,
/// workspace preference, legacy keychain item or stored login credential.
enum PackKeychainProbe {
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
              bundleID == PackTrialLaunch.bundleID,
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
