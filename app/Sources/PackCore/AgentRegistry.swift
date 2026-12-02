import Foundation

/// Provider catalog. A listed mode does not imply that a complete adapter exists.
public struct AgentProvider: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let modes: Set<AgentConnectionMode>
    public let capabilitiesByMode: [AgentConnectionMode: Set<AgentCapability>]

    public init(id: String, displayName: String, modes: Set<AgentConnectionMode>,
                capabilitiesByMode: [AgentConnectionMode: Set<AgentCapability>] = [:]) {
        self.id = id
        self.displayName = displayName
        self.modes = modes
        self.capabilitiesByMode = capabilitiesByMode
    }
}

/// Metadata safe to hand to the trusted local capability broker.
/// A declaration carries no grant, credential reference or provider context.
public struct AgentComputerUseDeclaration: Encodable, Equatable, Sendable {
    public let profileId: UUID
    public let mode: AgentConnectionMode
    public let providerSupportsComputerUse: Bool
    public let profileDeclaresComputerUse: Bool
}

public enum AgentProviderCatalog {
    public static let candidates: [AgentProvider] = [
        .init(id: "muse", displayName: "Muse", modes: [.nativeAccount]),
        .init(id: "chatgpt", displayName: "ChatGPT", modes: [.nativeAccount]),
        .init(id: "openai", displayName: "OpenAI API", modes: [.officialAPI]),
        .init(id: "gemini", displayName: "Gemini", modes: [.nativeAccount]),
        .init(id: "gemini-api", displayName: "Gemini API", modes: [.officialAPI]),
        .init(id: "doubao", displayName: "豆包", modes: [.nativeAccount]),
        .init(id: "volcengine", displayName: "火山引擎 API", modes: [.officialAPI])
    ]
}

public enum AgentRegistryError: Error, Equatable {
    case unknownProvider
    case unsupportedMode
    case duplicateProfile
    case credentialAlreadyInUse
    case immutableIdentity
    case unknownProfile
    case unsupportedSchema
    case unsafeStorage
}

/// A validated collection. Profile identity and credential reference cannot
/// change in place; create a new profile when switching accounts or modes.
public struct AgentRegistry: Sendable {
    private var records: [UUID: AgentProfile] = [:]
    public let providers: [AgentProvider]
    public var profiles: [AgentProfile] {
        records.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public init(providers: [AgentProvider] = AgentProviderCatalog.candidates) {
        self.providers = providers
    }

    private func validate(_ profile: AgentProfile) throws {
        try profile.validate()
        guard let provider = providers.first(where: { $0.id == profile.providerID }) else {
            throw AgentRegistryError.unknownProvider
        }
        guard provider.modes.contains(profile.mode) else {
            throw AgentRegistryError.unsupportedMode
        }
        // Vault keys must be unique across the registry, not merely per provider.
        if records.values.contains(where: {
            $0.id != profile.id && $0.credentialReference?.vaultKey == profile.credentialReference?.vaultKey
        }) {
            throw AgentRegistryError.credentialAlreadyInUse
        }
    }

    public mutating func insert(_ profile: AgentProfile) throws {
        guard records[profile.id] == nil else { throw AgentRegistryError.duplicateProfile }
        try validate(profile)
        records[profile.id] = profile
    }

    public mutating func update(_ profile: AgentProfile) throws {
        guard let old = records[profile.id] else { throw AgentRegistryError.unknownProfile }
        guard old.providerID == profile.providerID, old.mode == profile.mode,
              old.credentialReference == profile.credentialReference else {
            throw AgentRegistryError.immutableIdentity
        }
        try validate(profile)
        records[profile.id] = profile
    }

    /// Removes metadata only. Vault deletion and native session cleanup are
    /// separate operations requiring an explicit user decision.
    public mutating func remove(id: UUID) throws {
        guard records.removeValue(forKey: id) != nil else { throw AgentRegistryError.unknownProfile }
    }

    public func computerUseDeclaration(profileID: UUID) throws -> AgentComputerUseDeclaration {
        guard let profile = records[profileID] else { throw AgentRegistryError.unknownProfile }
        let provider = providers.first { $0.id == profile.providerID }
        return AgentComputerUseDeclaration(
            profileId: profile.id, mode: profile.mode,
            providerSupportsComputerUse: provider?.capabilitiesByMode[profile.mode]?.contains(.computerUse) == true,
            profileDeclaresComputerUse: profile.enabledCapabilities.contains(.computerUse)
        )
    }

    /// Directory name only; callers must enforce private storage and one writer.
    public func nativeSessionDirectoryName(id: UUID) throws -> String {
        guard let profile = records[id] else { throw AgentRegistryError.unknownProfile }
        guard profile.mode == .nativeAccount else { throw AgentRegistryError.unsupportedMode }
        return id.uuidString.lowercased()
    }

    private struct Snapshot: Codable {
        let schemaVersion: Int
        let profiles: [AgentProfile]
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Snapshot(schemaVersion: 1, profiles: profiles))
    }

    public static func decode(_ data: Data, providers: [AgentProvider] = AgentProviderCatalog.candidates) throws -> AgentRegistry {
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.schemaVersion == 1 else { throw AgentRegistryError.unsupportedSchema }
        var registry = AgentRegistry(providers: providers)
        for profile in snapshot.profiles { try registry.insert(profile) }
        return registry
    }
}

public enum AgentProvisioningError: Error, Equatable {
    case operationInProgress
    case credentialStillPresent
    case orphanRecoveryNotApplicable
    case recoveryCredentialMismatch
    case recoveryIdentityMismatch
    case recoveryPending(profileID: UUID)
    case recoveryJournalCleanupRequired(profileID: UUID)
    /// Metadata was not committed and credential cleanup failed.
    /// Retain the profile identity for explicit recovery; never retry blindly.
    case credentialCleanupRequired(profileID: UUID)
}

/// Local credential availability, not provider authentication or connectivity.
public enum AgentCredentialAvailability: Equatable, Sendable {
    case available
    case missing
}

/// A creation intent contains only canonical identity, never an API key.
public struct AgentProvisioningIntent: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let operationID: UUID
    public let providerID: String
    public let profileID: UUID

    fileprivate init(profile: AgentProfile) {
        schemaVersion = 1
        operationID = UUID()
        providerID = profile.providerID
        profileID = profile.id
    }

    fileprivate var probeProfile: AgentProfile {
        AgentProfile(id: profileID, providerID: providerID, displayName: providerID,
                     mode: .officialAPI,
                     credentialReference: .forProfile(id: profileID, mode: .officialAPI),
                     contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
    }
}

public enum AgentProvisioningRecoveryState: Equatable, Sendable {
    case credentialAbsent
    case orphanCredentialPresent
    case registeredCredentialAvailable
    case registeredCredentialMissing
    case identityConflict
}

/// Explicit user-selected resolution of a verified orphan. No default action.
public enum AgentOrphanResolution: Sendable {
    case adopt(AgentProfile)
    case discard
}

/// Single-process metadata store. No secret material is written deliberately;
/// callers must provide opaque vault references, not raw credential strings.
public actor AgentRegistryStore {
    private let file: URL
    private let journalFile: URL
    private var pending: AgentProvisioningIntent?
    private var registry: AgentRegistry
    private var provisioning = false

    private static func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    /// Caller supplies a dedicated, already-created private directory.
    /// Never creates or modifies existing application data on initialization.
    public init(directory: URL, providers: [AgentProvider] = AgentProviderCatalog.candidates) throws {
        guard directory.isFileURL else { throw AgentRegistryError.unsafeStorage }
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: directory.path)
        guard attrs[.type] as? FileAttributeType == .typeDirectory,
              let mode = attrs[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0 else { throw AgentRegistryError.unsafeStorage }
        let target = directory.appendingPathComponent("agent-registry.json", isDirectory: false)
        self.file = target
        let journal = directory.appendingPathComponent("agent-provisioning.json", isDirectory: false)
        self.journalFile = journal
        if let attrs = try Self.attributesIfPresent(journal) {
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let size = attrs[.size] as? NSNumber, size.intValue <= 4096 else {
                throw AgentRegistryError.unsafeStorage
            }
            let intent = try JSONDecoder().decode(AgentProvisioningIntent.self, from: Data(contentsOf: journal))
            guard intent.schemaVersion == 1 else { throw AgentRegistryError.unsupportedSchema }
            guard AgentProviderCatalog.candidates.contains(where: {
                $0.id == intent.providerID && $0.modes.contains(.officialAPI)
            }) else { throw AgentRegistryError.unknownProvider }
            self.pending = intent
        } else {
            self.pending = nil
        }
        if let attrs = try Self.attributesIfPresent(target) {
            guard attrs[.type] as? FileAttributeType == .typeRegular else {
                throw AgentRegistryError.unsafeStorage
            }
            self.registry = try AgentRegistry.decode(Data(contentsOf: target), providers: providers)
        } else {
            self.registry = AgentRegistry(providers: providers)
        }
    }

    public func list() -> [AgentProfile] { registry.profiles }

    package func computerUseDeclaration(profileID: UUID) throws -> AgentComputerUseDeclaration {
        try registry.computerUseDeclaration(profileID: profileID)
    }

    private func persist(_ next: AgentRegistry) throws {
        if let attrs = try Self.attributesIfPresent(file),
           attrs[.type] as? FileAttributeType != .typeRegular {
            throw AgentRegistryError.unsafeStorage
        }
        try next.encoded().write(to: file, options: .atomic)
        registry = next
    }

    private func beginJournal(_ profile: AgentProfile) throws {
        if let pending { throw AgentProvisioningError.recoveryPending(profileID: pending.profileID) }
        guard profile.credentialReference == .forProfile(id: profile.id, mode: .officialAPI) else {
            throw AgentVaultError.invalidReference
        }
        guard AgentProviderCatalog.candidates.contains(where: {
            $0.id == profile.providerID && $0.modes.contains(.officialAPI)
        }) else { throw AgentVaultError.unsupportedProvider }
        guard try Self.attributesIfPresent(journalFile) == nil else {
            throw AgentRegistryError.unsafeStorage
        }
        let intent = AgentProvisioningIntent(profile: profile)
        try JSONEncoder().encode(intent).write(to: journalFile, options: .atomic)
        pending = intent
    }

    private func clearJournal() throws {
        guard let intent = pending else { return }
        do {
            if let attrs = try Self.attributesIfPresent(journalFile) {
                guard attrs[.type] as? FileAttributeType == .typeRegular else {
                    throw AgentRegistryError.unsafeStorage
                }
                try FileManager.default.removeItem(at: journalFile)
            }
            pending = nil
        } catch {
            throw AgentProvisioningError.recoveryJournalCleanupRequired(profileID: intent.profileID)
        }
    }

    public func pendingProvisioningIntent() -> AgentProvisioningIntent? { pending }

    private func recoveryState(_ intent: AgentProvisioningIntent,
                               vault: AgentCredentialVault) async throws -> AgentProvisioningRecoveryState {
        let registered = registry.profiles.first(where: { $0.id == intent.profileID })
        if let registered {
            guard registered.mode == .officialAPI,
                  registered.providerID == intent.providerID,
                  registered.credentialReference == intent.probeProfile.credentialReference else {
                return .identityConflict
            }
        }
        if registry.profiles.contains(where: {
            $0.id != intent.profileID && $0.credentialReference?.vaultKey == intent.probeProfile.credentialReference?.vaultKey
        }) { return .identityConflict }
        do {
            _ = try await vault.read(for: intent.probeProfile)
            return registered == nil ? .orphanCredentialPresent : .registeredCredentialAvailable
        } catch AgentVaultError.missing {
            return registered == nil ? .credentialAbsent : .registeredCredentialMissing
        }
    }

    /// Inspect only the recorded identity. No automatic credential deletion or adoption.
    public func inspectPendingProvisioning(vault: AgentCredentialVault) async throws -> AgentProvisioningRecoveryState? {
        try ensureIdle()
        guard let intent = pending else { return nil }
        provisioning = true
        defer { provisioning = false }
        try Task.checkCancellation()
        return try await recoveryState(intent, vault: vault)
    }

    /// Clear a resolved intent after rechecking the current state.
    /// Orphaned credentials and identity conflicts require explicit later recovery.
    public func acknowledgeResolvedProvisioning(operationID: UUID,
                                                  vault: AgentCredentialVault) async throws {
        try ensureIdle()
        guard let intent = pending, intent.operationID == operationID else {
            throw AgentRegistryError.unknownProfile
        }
        provisioning = true
        defer { provisioning = false }
        try Task.checkCancellation()
        let state = try await recoveryState(intent, vault: vault)
        switch state {
        case .credentialAbsent, .registeredCredentialAvailable, .registeredCredentialMissing:
            try Task.checkCancellation()
            try clearJournal()
        case .orphanCredentialPresent, .identityConflict:
            throw AgentProvisioningError.recoveryPending(profileID: intent.profileID)
        }
    }

    /// Resolve an orphan only after the user selects an action and supplies the
    /// matching API key. The journal alone does not prove credential ownership.
    /// Callers must obtain explicit confirmation for discard; no remote calls.
    public func resolveOrphanedProvisioning(operationID: UUID, apiKey: String,
                                            resolution: AgentOrphanResolution,
                                            vault: AgentCredentialVault) async throws {
        try ensureIdle()
        guard let intent = pending, intent.operationID == operationID else {
            throw AgentRegistryError.unknownProfile
        }
        provisioning = true
        defer { provisioning = false }

        try Task.checkCancellation()
        guard try await recoveryState(intent, vault: vault) == .orphanCredentialPresent else {
            throw AgentProvisioningError.orphanRecoveryNotApplicable
        }
        // Never return, log, or persist either secret. Exact byte comparison
        // avoids Unicode normalization; API keys are restricted to ASCII.
        let existing = try await vault.read(for: intent.probeProfile)
        guard existing.utf8.elementsEqual(apiKey.utf8) else {
            throw AgentProvisioningError.recoveryCredentialMismatch
        }
        try Task.checkCancellation()

        switch resolution {
        case .adopt(let profile):
            guard profile.id == intent.profileID,
                  profile.providerID == intent.providerID,
                  profile.mode == .officialAPI,
                  profile.credentialReference == intent.probeProfile.credentialReference else {
                throw AgentProvisioningError.recoveryIdentityMismatch
            }
            var next = registry
            try next.insert(profile)
            // Failure leaves both the credential and journal intact.
            try persist(next)
        case .discard:
            // Explicit discard only; a failed removal preserves the journal.
            do {
                try await vault.remove(for: intent.probeProfile)
            } catch AgentVaultError.missing {
                // The requested local absence already holds.
            }
        }
        // Once adoption/deletion succeeds, do not undo it on cleanup failure.
        try clearJournal()
    }

    /// Creates a profile with a durable non-secret intent and compensated rollback.
    /// The store must have a single owner for its directory. The intent detects
    /// interrupted creation but does not prove ownership of a discovered credential.
    public func provisionAPIProfile(_ profile: AgentProfile, apiKey: String,
                                    vault: AgentCredentialVault) async throws {
        try ensureIdle()
        guard profile.mode == .officialAPI else { throw AgentRegistryError.unsupportedMode }
        var next = registry
        try next.insert(profile)
        provisioning = true
        defer { provisioning = false }

        try Task.checkCancellation()
        try beginJournal(profile)
        // A duplicate or definite validation failure is not ours to remove.
        // An ambiguous backend failure leaves the intent for inspection.
        do {
            try await vault.insert(apiKey, for: profile)
        } catch let error as AgentVaultError {
            switch error {
            case .duplicate, .invalidSecret, .invalidReference, .unsupportedProvider:
                try clearJournal()
            default: break
            }
            throw error
        }
        do {
            try Task.checkCancellation()
            try persist(next)
        } catch {
            let provisioningError = error
            do {
                try await vault.remove(for: profile)
            } catch AgentVaultError.missing {
                // The desired rollback state already holds.
            } catch {
                throw AgentProvisioningError.credentialCleanupRequired(profileID: profile.id)
            }
            try clearJournal()
            throw provisioningError
        }
        // Metadata is committed. A failed journal cleanup must not undo it.
        try clearJournal()
    }

    /// Replaces an existing API credential for a registered profile.
    /// Does not create a missing secret or change profile identity.
    /// Once the backend succeeds, cancellation cannot undo the replacement.
    public func rotateAPICredential(id: UUID, apiKey: String,
                                    vault: AgentCredentialVault) async throws {
        try ensureIdle()
        try guardPendingIdentity(id)
        let profile = try registeredAPIProfile(id: id)
        provisioning = true
        defer { provisioning = false }

        try Task.checkCancellation()
        try await vault.replace(apiKey, for: profile)
    }

    private func registeredAPIProfile(id: UUID) throws -> AgentProfile {
        guard let profile = registry.profiles.first(where: { $0.id == id }) else {
            throw AgentRegistryError.unknownProfile
        }
        guard profile.mode == .officialAPI else {
            throw AgentRegistryError.unsupportedMode
        }
        return profile
    }

    /// Does not expose the secret or imply that it is accepted by the provider.
    /// Only a definite missing-item result means missing; all other errors propagate.
    public func apiCredentialAvailability(id: UUID,
                                          vault: AgentCredentialVault) async throws -> AgentCredentialAvailability {
        try ensureIdle()
        let profile = try registeredAPIProfile(id: id)
        provisioning = true
        defer { provisioning = false }
        try Task.checkCancellation()
        do {
            _ = try await vault.read(for: profile)
            return .available
        } catch AgentVaultError.missing {
            return .missing
        }
    }

    /// Explicit local disconnect. Keep the metadata and identity for later repair.
    /// An already absent credential is a successful disconnect.
    /// Does not revoke provider-side keys or cancel already-running API requests.
    public func disconnectAPICredential(id: UUID,
                                        vault: AgentCredentialVault) async throws {
        try ensureIdle()
        try guardPendingIdentity(id)
        let profile = try registeredAPIProfile(id: id)
        provisioning = true
        defer { provisioning = false }
        try Task.checkCancellation()
        do {
            try await vault.remove(for: profile)
        } catch AgentVaultError.missing {
            // Idempotent only for a definite missing-item result.
        }
    }

    /// Restore a missing credential without overwriting an existing one.
    /// Use rotateAPICredential for an explicitly requested replacement.
    public func restoreAPICredential(id: UUID, apiKey: String,
                                     vault: AgentCredentialVault) async throws {
        try ensureIdle()
        try guardPendingIdentity(id)
        let profile = try registeredAPIProfile(id: id)
        provisioning = true
        defer { provisioning = false }
        try Task.checkCancellation()
        try await vault.insert(apiKey, for: profile)
    }

    /// Permanently remove only a disconnected API profile's metadata.
    /// Never deletes a secret implicitly; the caller must explicitly disconnect first.
    /// A locked or unavailable vault is not proof that the credential is absent.
    public func removeDisconnectedAPIProfile(id: UUID,
                                             vault: AgentCredentialVault) async throws {
        try ensureIdle()
        try guardPendingIdentity(id)
        let profile = try registeredAPIProfile(id: id)
        var next = registry
        try next.remove(id: id)
        provisioning = true
        defer { provisioning = false }

        try Task.checkCancellation()
        do {
            _ = try await vault.read(for: profile)
            throw AgentProvisioningError.credentialStillPresent
        } catch AgentVaultError.missing {
            // Only confirmed absence permits metadata deletion.
        }
        try Task.checkCancellation()
        try persist(next)
    }

    private func guardPendingIdentity(_ id: UUID) throws {
        if let pending, pending.profileID == id {
            throw AgentProvisioningError.recoveryPending(profileID: id)
        }
    }

    private func ensureIdle() throws {
        guard !provisioning else { throw AgentProvisioningError.operationInProgress }
    }

    /// Metadata-only insertion retained for legacy/import callers.
    /// New API profiles should use provisionAPIProfile.
    public func insert(_ profile: AgentProfile) throws {
        try ensureIdle()
        try guardPendingIdentity(profile.id)
        if let pending, profile.credentialReference?.vaultKey == pending.profileID.uuidString.lowercased() {
            throw AgentProvisioningError.recoveryPending(profileID: pending.profileID)
        }
        var next = registry
        try next.insert(profile)
        try persist(next)
    }

    public func update(_ profile: AgentProfile) throws {
        try ensureIdle()
        try guardPendingIdentity(profile.id)
        if let pending, profile.credentialReference?.vaultKey == pending.profileID.uuidString.lowercased() {
            throw AgentProvisioningError.recoveryPending(profileID: pending.profileID)
        }
        var next = registry
        try next.update(profile)
        try persist(next)
    }

    /// Legacy metadata-only removal; new API UI must use removeDisconnectedAPIProfile.
    public func remove(id: UUID) throws {
        try ensureIdle()
        try guardPendingIdentity(id)
        var next = registry
        try next.remove(id: id)
        try persist(next)
    }
}
