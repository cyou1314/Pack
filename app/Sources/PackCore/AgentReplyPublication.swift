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
        try self.init(label: profile.displayName, provider: profile.providerID,
            mode: profile.mode == .nativeAccount ? "原生账号" : "官方 API",
            model: profile.mode == .officialAPI ? actualModelID : nil, reply: reply)
    }

    #if DEBUG
    package init(codexFixtureReply: String, model: String) throws {
        try self.init(label: "Codex 协作合成", provider: "codex", mode: "本机模拟",
                      model: model, reply: codexFixtureReply)
    }
    #endif

    /// Use the recorded provider/model and stable step key, not a mutable
    /// display name, account label or credential from a current profile.
    package init(collaborationStepKey: String, response: AgentExecutionStoredResponse,
                 workflow: AgentWorkflowTemplate? = nil) throws {
        let reply = try workflow?.extensionDelivery(response.text) ?? response.text
        try self.init(label: "协作步骤 " + collaborationStepKey,
            provider: response.providerID, mode: "官方 API", model: response.modelID,
            reply: reply)
    }

    private init(label: String, provider: String, mode: String, model: String?, reply: String) throws {
        guard !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentReplyPublicationError.emptyReply
        }
        let fields = [label, provider] + (model.map { [$0] } ?? [])
        guard fields.allSatisfy({
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.unicodeScalars.count <= 256 &&
            $0.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0) &&
                !CharacterSet.newlines.contains($0)
            }
        }) else { throw AgentReplyPublicationError.invalidSource }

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
