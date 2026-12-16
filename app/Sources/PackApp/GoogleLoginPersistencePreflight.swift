import Foundation
import Security

/// Only checks the running app's code-signing entitlements, not a Keychain
/// item or OAuth account. An eligible signing profile is not proof that the
/// Keychain is unlocked or that the current Google grant can be renewed.
enum GoogleLoginPersistencePreflight: Equatable {
    case eligible, missingEntitlement, unavailable

    static let current: Self = {
        guard let task = SecTaskCreateFromSelf(nil), let bundleID = Bundle.main.bundleIdentifier else {
            return .unavailable
        }
        // macOS uses com.apple.application-identifier. A Keychain access
        // group may also give the program a valid default generic group.
        let appID = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String
        let groups = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) as? [String]
        return evaluate(bundleID: bundleID, appID: appID, groups: groups ?? [])
    }()

    static func evaluate(bundleID: String, appID: String?, groups: [String]) -> Self {
        guard !bundleID.isEmpty else { return .unavailable }

        func qualifiedName(_ id: String) -> String? {
            let parts = id.split(separator: ".", maxSplits: 1)
            guard parts.count == 2, parts[0].utf8.count == 10,
                  parts[0].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
                  !parts[1].isEmpty, parts[1].utf8.count <= 255,
                  parts[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else { return nil }
            return String(parts[1])
        }

        if let appID, qualifiedName(appID) == bundleID { return .eligible }
        // Common system access groups (for example com.apple.token) are
        // not sufficient to hold our device-only generic password item.
        return groups.contains(where: { qualifiedName($0) != nil }) ? .eligible : .missingEntitlement
    }

    var allowsSelection: Bool { self == .eligible }

    func requestOfflineConsent(userOptedIn: Bool) -> Bool {
        userOptedIn && allowsSelection
    }

    var detail: String {
        switch self {
        case .eligible:
            return "保存在本机钥匙串；能否续签还需 Google 授权和钥匙串可用。保持登录不等于开启自动备份。"
        case .missingEntitlement:
            return "此版本缺少保持登录所需的钥匙串签名权限。可尝试仅本次会话登录；退出 Pack 后需要重新登录，不会改存续签凭据。"
        case .unavailable:
            return "未能核对本机钥匙串的签名权限。可尝试仅本次会话登录，不会改存续签凭据。"
        }
    }
}
