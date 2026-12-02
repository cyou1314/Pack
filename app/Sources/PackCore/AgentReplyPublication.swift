import Foundation

public enum AgentReplyPublicationError: Error, Equatable {
    case emptyReply
    case invalidSource
    case messageTooLarge
}

/// An immutable, user-reviewed quote, not a server-authenticated Agent identity.
/// Never include a credential reference, account label, request ID or prompt.
public struct AgentReplyPublication: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let body: String
    public static let maximumBodyScalars = 20_000

    public init(profile: AgentProfile, reply: String, actualModelID: String? = nil) throws {
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentReplyPublicationError.emptyReply
        }
        let label = profile.displayName
        let provider = profile.providerID
        let model = profile.mode == .officialAPI ? actualModelID : nil
        let fields = [label, provider] + (model.map { [$0] } ?? [])
        guard fields.allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.unicodeScalars.count <= 256 &&
            $0.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0) &&
                !CharacterSet.newlines.contains($0)
            }
        }) else { throw AgentReplyPublicationError.invalidSource }

        let mode = profile.mode == .nativeAccount ? "原生账号" : "官方 API"
        let modelLabel = model.map { " · \($0)" } ?? ""
        let body = """
        【群主转发的 Agent 回复】
        来源：\(label)（\(provider) · \(mode)\(modelLabel)）

        \(reply)

        —— Agent 转发结束 ——
        """
        guard body.unicodeScalars.count <= Self.maximumBodyScalars else {
            throw AgentReplyPublicationError.messageTooLarge
        }
        self.id = UUID()
        self.body = body
    }
}
