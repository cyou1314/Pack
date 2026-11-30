import Foundation

/// Shared opaque reference to a device-local Agent profile. It is not a
/// credential, Hub member token, or proof that the upstream account is valid.
public struct AgentExecutionDestination: Codable, Equatable, Sendable {
    public let accountRef: String
    public let provider: String
    public let accessKind: String

    public init(accountRef: String, provider: String, accessKind: String) {
        self.accountRef = accountRef
        self.provider = provider
        self.accessKind = accessKind
    }

    private enum CodingKeys: String, CodingKey {
        case accountRef = "account_ref"
        case provider
        case accessKind = "access_kind"
    }
}

public enum AgentLocalAccountResolution: Equatable, Sendable {
    /// A valid API key exists locally. Its upstream validity is still unknown.
    case apiCredentialPresent(profileID: UUID)
    /// The profile exists; a separate native browser-session check is required.
    case nativeSessionRequired(profileID: UUID)
}

public enum AgentAccountResolutionError: Error, Equatable {
    case invalidReference
    case identityMismatch
    case chatUnavailable
}

/// Resolves only an existing profile whose UUID, provider and access mode all
/// match the requested destination. It never creates profiles, exports keys,
/// reads browser cookies, or treats local credential presence as login proof.
public struct AgentLocalAccountResolver: Sendable {
    private let registry: AgentRegistryStore
    private let vault: AgentCredentialVault

    public init(registry: AgentRegistryStore, vault: AgentCredentialVault = .init()) {
        self.registry = registry
        self.vault = vault
    }

    public func resolve(_ destination: AgentExecutionDestination) async throws
        -> AgentLocalAccountResolution {
        guard let id = UUID(uuidString: destination.accountRef),
              id.uuidString.lowercased() == destination.accountRef else {
            throw AgentAccountResolutionError.invalidReference
        }

        let profiles = await registry.list()
        guard let profile = profiles.first(where: { $0.id == id }) else {
            throw AgentRegistryError.unknownProfile
        }
        let expectedMode: AgentConnectionMode
        switch destination.accessKind {
        case "native": expectedMode = .nativeAccount
        case "api": expectedMode = .officialAPI
        default: throw AgentAccountResolutionError.identityMismatch
        }

        guard profile.providerID == destination.provider,
              profile.mode == expectedMode,
              profile.credentialReference == AgentCredentialReference.forProfile(id: id, mode: expectedMode) else {
            throw AgentAccountResolutionError.identityMismatch
        }
        try profile.validate()
        guard profile.enabledCapabilities.contains(.chat) else {
            throw AgentAccountResolutionError.chatUnavailable
        }

        switch expectedMode {
        case .officialAPI:
            // Check device-local presence only; never return secret bytes.
            _ = try await vault.read(for: profile)
            // Recheck after the async Keychain lookup to reject metadata
            // removal or identity changes during the lookup.
            let currentProfiles = await registry.list()
            guard currentProfiles.first(where: { $0.id == id }) == profile else {
                throw AgentAccountResolutionError.identityMismatch
            }
            return .apiCredentialPresent(profileID: id)

        case .nativeAccount:
            // Browser-session identity must be verified by the native host.
            return .nativeSessionRequired(profileID: id)
        }
    }
}
