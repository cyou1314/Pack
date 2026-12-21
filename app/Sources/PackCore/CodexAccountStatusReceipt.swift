import Foundation

/// Proposed private producer-to-Pack receipt. No runner currently emits it.
/// This is not a decoder for App Server messages, and is not login readiness.
package enum CodexAccountStatusReceipt: String, CaseIterable, Equatable, Sendable {
    case chatGPTReportedManagementUnverified = "chatgpt_reported_management_unverified"
    case apiKey = "api_key"
    case notSignedIn = "not_signed_in"
    case openAIAccountNotRequired = "openai_account_not_required"
    case otherAccount = "other_account"
    case unsupported = "unsupported"
    case protocolError = "protocol_error"
    case unavailable = "unavailable"

    package static let maximumBytes = 96
    private static let prefix = Array("pack-codex-account-status-v1 ".utf8)

    package static func decode(_ bytes: Data) -> Self? {
        guard bytes.count > prefix.count + 1, bytes.count <= maximumBytes,
              bytes.starts(with: prefix), bytes.last == 0x0A else {
            return nil
        }
        let statusBytes = bytes.dropFirst(prefix.count).dropLast()
        guard let rawStatus = String(bytes: statusBytes, encoding: .ascii) else {
            return nil
        }
        return Self(rawValue: rawStatus)
    }
}
