import Foundation

public enum NativeAgentWebActionError: Error, Equatable {
    case unsupportedProvider
    case providerOriginMismatch
    case invalidURL
    case emptyPrompt
    case promptTooLarge
    case replyTooLarge
    case promptContainsControlCharacters
}

/// Policy for the first user-confirmed, text-only native-account web action.
/// This is deliberately not an Agent capability or a background dispatch API.
public enum NativeAgentWebActionPolicy {
    public static let maximumPromptBytes = 16 * 1024
    public static let maximumReplyBytes = 64 * 1024

    public static func supports(providerID: String) -> Bool {
        providerID == "chatgpt" || providerID == "gemini"
    }

    public static func permitsAutomation(providerID: String, url: URL?) -> Bool {
        guard supports(providerID: providerID),
              let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443 else {
            return false
        }

        switch providerID {
        case "chatgpt":
            return components.host?.lowercased() == "chatgpt.com"
        case "gemini":
            return components.host?.lowercased() == "gemini.google.com"
        default:
            return false
        }
    }

    public static func validate(prompt: String) throws {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw NativeAgentWebActionError.emptyPrompt }
        guard trimmed.utf8.count <= maximumPromptBytes else {
            throw NativeAgentWebActionError.promptTooLarge
        }
        let allowedWhitespaceControls = CharacterSet(charactersIn: "\\t\\n\\r")
        let forbiddenControls = CharacterSet.controlCharacters.subtracting(allowedWhitespaceControls)
        guard trimmed.unicodeScalars.allSatisfy({ !forbiddenControls.contains($0) }) else {
            throw NativeAgentWebActionError.promptContainsControlCharacters
        }
    }

    public static func boundedReply(_ reply: String) throws -> String {
        guard reply.utf8.count <= maximumReplyBytes else {
            throw NativeAgentWebActionError.replyTooLarge
        }
        return reply
    }
}
