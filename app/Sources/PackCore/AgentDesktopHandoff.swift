#if DEBUG
import Foundation

/// A receipt captured by trusted local task orchestration, never a model or
/// room-message payload. The Hub independently verifies this claim on every
/// desktop operation. No claim is acquired or renewed by this resolver.
package struct AgentDesktopClaimReceipt: Sendable {
    package let profileID: UUID
    package let hubURL: String
    package let memberID: Int
    package let memberName: String
    package let taskID: Int
    package let claimToken: String

    package init(profileID: UUID, hubURL: String, memberID: Int, memberName: String,
                 taskID: Int, claimToken: String) {
        self.profileID = profileID
        self.hubURL = hubURL
        self.memberID = memberID
        self.memberName = memberName
        self.taskID = taskID
        self.claimToken = claimToken
    }
}

package enum AgentDesktopHandoffError: Error {
    case denied
}

/// Only the trusted App resolver can construct this private-pipe envelope.
/// Deliberately not Decodable, persisted, or exposed as an Agent tool.
package struct AgentDesktopHandoff: Encodable, Sendable {
    private let profileId: String
    private let hubURL: String
    private let member: String
    private let mode: String
    private let taskId: Int
    private let claimToken: String
    private let memberToken: String

    fileprivate init(receipt: AgentDesktopClaimReceipt, token: String) {
        profileId = receipt.profileID.uuidString.lowercased()
        hubURL = receipt.hubURL
        member = receipt.memberName
        mode = AgentConnectionMode.officialAPI.rawValue
        taskId = receipt.taskID
        claimToken = receipt.claimToken
        memberToken = token
    }
}

/// Debug-only, loopback fixture boundary. Production catalog entries do not
/// declare desktop support. No API key or native account cookie is read.
package struct AgentDesktopHandoffResolver: Sendable {
    package let registry: AgentRegistryStore
    package let bindings: AgentHubMemberBindingStore
    package let vault: AgentHubMemberTokenVault

    package init(registry: AgentRegistryStore, bindings: AgentHubMemberBindingStore,
                 vault: AgentHubMemberTokenVault) {
        self.registry = registry
        self.bindings = bindings
        self.vault = vault
    }

    package func resolve(_ receipt: AgentDesktopClaimReceipt) async throws -> AgentDesktopHandoff {
        do {
            try Task.checkCancellation()
            guard receipt.hubURL == "http://127.0.0.1:8794/mcp",
                  receipt.memberID > 0, receipt.taskID > 0,
                  receipt.taskID <= 9_007_199_254_740_991,
                  receipt.claimToken.range(of: "^[A-Za-z0-9_-]{1,128}$",
                                           options: .regularExpression) != nil else {
                throw AgentDesktopHandoffError.denied
            }
            let declaration = try await registry.computerUseDeclaration(profileID: receipt.profileID)
            guard declaration.mode == .officialAPI, declaration.providerSupportsComputerUse,
                  declaration.profileDeclaresComputerUse,
                  let binding = try await bindings.binding(profileID: receipt.profileID, hubURL: receipt.hubURL),
                  binding.memberID == receipt.memberID, binding.memberName == receipt.memberName else {
                throw AgentDesktopHandoffError.denied
            }
            let token = try await vault.read(for: binding)
            try Task.checkCancellation()
            let current = try await registry.computerUseDeclaration(profileID: receipt.profileID)
            let currentBinding = try await bindings.binding(profileID: receipt.profileID, hubURL: receipt.hubURL)
            guard current == declaration, currentBinding == binding else {
                throw AgentDesktopHandoffError.denied
            }
            return AgentDesktopHandoff(receipt: receipt, token: token)
        } catch {
            // No claim, credential, raw network response or account details.
            throw AgentDesktopHandoffError.denied
        }
    }
}
#endif
