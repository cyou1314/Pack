import Foundation
import XCTest
@testable import PackCore

private actor MemorySecretBackend: AgentSecretBackend {
    private var values: [String: Data] = [:]
    private let afterInsert: (@Sendable () async -> Void)?
    private let failRemoval: Bool
    private let failRead: Bool

    init(afterInsert: (@Sendable () async -> Void)? = nil, failRemoval: Bool = false,
         failRead: Bool = false) {
        self.afterInsert = afterInsert
        self.failRemoval = failRemoval
        self.failRead = failRead
    }
    func insert(account: String, secret: Data) async throws {
        guard values[account] == nil else { throw AgentVaultError.duplicate }
        values[account] = secret
        await afterInsert?()
    }
    func read(account: String) async throws -> Data {
        if failRead { throw AgentVaultError.keychainFailure(-2) }
        guard let value = values[account] else { throw AgentVaultError.missing }
        return value
    }
    func replace(account: String, secret: Data) async throws {
        guard values[account] != nil else { throw AgentVaultError.missing }
        values[account] = secret
    }
    func remove(account: String) async throws {
        if failRemoval { throw AgentVaultError.keychainFailure(-1) }
        guard values.removeValue(forKey: account) != nil else { throw AgentVaultError.missing }
    }
}

final class AgentCredentialVaultTests: XCTestCase {
    private func profile(_ provider: String = "gemini-api", id: UUID = UUID(),
                         mode: AgentConnectionMode = .officialAPI) -> AgentProfile {
        AgentProfile(id: id, providerID: provider, displayName: provider, mode: mode,
                     credentialReference: .forProfile(id: id, mode: mode),
                     contextBoundary: mode == .officialAPI ? .packWorkspace : .providerAccount,
                     memoryBoundary: mode == .officialAPI ? .packManaged : .providerManaged)
    }

    func testGeminiModesAndMetadataContainsOnlyReference() throws {
        let api = profile()
        let native = profile("gemini", mode: .nativeAccount)
        var registry = AgentRegistry()
        try registry.insert(api)
        try registry.insert(native)
        let restored = try AgentRegistry.decode(registry.encoded())
        XCTAssertEqual(restored.profiles, registry.profiles)
        XCTAssertThrowsError(try registry.insert(profile("gemini")))
        XCTAssertThrowsError(try registry.insert(profile("gemini-api", mode: .nativeAccount)))
        XCTAssertEqual(api.credentialReference?.vaultKey, api.id.uuidString.lowercased())
    }

    func testSecretLifecycleAndCrossProviderIsolation() async throws {
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile(), second = profile("openai", id: api.id)
        let third = profile()
        try await vault.insert("fixture-one", for: api)
        try await vault.insert("fixture-two", for: second)
        try await vault.insert("fixture-three", for: third)
        do {
            try await vault.insert("fixture-overwrite", for: api)
            XCTFail("duplicate insert must fail")
        } catch { XCTAssertEqual(error as? AgentVaultError, .duplicate) }
        try await vault.replace("fixture-rotated", for: api)
        let firstValue = try await vault.read(for: api)
        let secondValue = try await vault.read(for: second)
        XCTAssertEqual(firstValue, "fixture-rotated")
        XCTAssertEqual(secondValue, "fixture-two")
        try await vault.remove(for: api)
        do {
            _ = try await vault.read(for: api)
            XCTFail("removed key must not be readable")
        } catch { XCTAssertEqual(error as? AgentVaultError, .missing) }
        let thirdValue = try await vault.read(for: third)
        XCTAssertEqual(thirdValue, "fixture-three")
    }

    func testRefusesNativeSessionInvalidReferenceAndInvalidSecret() async throws {
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let native = profile("gemini", mode: .nativeAccount)
        do {
            try await vault.insert("fixture", for: native)
            XCTFail("native account must not use API vault")
        } catch { XCTAssertEqual(error as? AgentVaultError, .invalidReference) }
        var invalid = profile()
        invalid.credentialReference = .init(kind: .apiKey, vaultKey: UUID().uuidString)
        do {
            try await vault.insert("fixture", for: invalid)
            XCTFail("arbitrary reference must fail")
        } catch { XCTAssertEqual(error as? AgentVaultError, .invalidReference) }
        do {
            try await vault.insert("bad key", for: profile())
            XCTFail("invalid key must fail")
        } catch { XCTAssertEqual(error as? AgentVaultError, .invalidSecret) }
    }

    private func privateDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    func testProvisionPersistsProfileAndCredentialWithoutSecretInMetadata() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile()
        try await store.provisionAPIProfile(api, apiKey: "fixture-provision", vault: vault)
        let reopened = try AgentRegistryStore(directory: directory)
        let profiles = await reopened.list()
        let key = try await vault.read(for: api)
        XCTAssertEqual(profiles, [api])
        XCTAssertEqual(key, "fixture-provision")
        let metadata = try String(contentsOf: directory.appendingPathComponent("agent-registry.json"),
                                  encoding: .utf8)
        XCTAssertFalse(metadata.contains("fixture-provision"))
        do {
            try await store.provisionAPIProfile(api, apiKey: "fixture-overwrite", vault: vault)
            XCTFail("duplicate profile must fail")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .duplicateProfile) }
        let unchanged = try await vault.read(for: api)
        XCTAssertEqual(unchanged, "fixture-provision")
    }

    func testProvisionRollsBackCredentialOnMetadataFailure() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile()
        // A directory at the registry file path makes persistence fail safely.
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("agent-registry.json"),
            withIntermediateDirectories: false)
        do {
            try await store.provisionAPIProfile(api, apiKey: "fixture-rollback", vault: vault)
            XCTFail("metadata write must fail")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .unsafeStorage) }
        let profiles = await store.list()
        XCTAssertTrue(profiles.isEmpty)
        do {
            _ = try await vault.read(for: api)
            XCTFail("new credential must be rolled back")
        } catch { XCTAssertEqual(error as? AgentVaultError, .missing) }
    }

    func testProvisionDoesNotRemovePreexistingCredential() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile()
        try await vault.insert("fixture-existing", for: api)
        do {
            try await store.provisionAPIProfile(api, apiKey: "fixture-new", vault: vault)
            XCTFail("existing credential must not be overwritten")
        } catch { XCTAssertEqual(error as? AgentVaultError, .duplicate) }
        let key = try await vault.read(for: api)
        let profiles = await store.list()
        XCTAssertEqual(key, "fixture-existing")
        XCTAssertTrue(profiles.isEmpty)
    }

    func testRotationRequiresRegisteredAPIProfileAndExistingCredential() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile(), native = profile("gemini", mode: .nativeAccount)
        let missing = profile("openai")
        try await store.provisionAPIProfile(api, apiKey: "fixture-original", vault: vault)
        try await store.insert(native)
        try await store.insert(missing)
        let before = await store.list()

        try await store.rotateAPICredential(id: api.id, apiKey: "fixture-rotated", vault: vault)
        let rotated = try await vault.read(for: api)
        XCTAssertEqual(rotated, "fixture-rotated")
        do {
            try await store.rotateAPICredential(id: UUID(), apiKey: "fixture", vault: vault)
            XCTFail("unknown profile must fail")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .unknownProfile) }
        do {
            try await store.rotateAPICredential(id: native.id, apiKey: "fixture", vault: vault)
            XCTFail("native profile must fail")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .unsupportedMode) }
        do {
            try await store.rotateAPICredential(id: missing.id, apiKey: "fixture", vault: vault)
            XCTFail("rotation must not insert a missing credential")
        } catch { XCTAssertEqual(error as? AgentVaultError, .missing) }
        do {
            try await store.rotateAPICredential(id: api.id, apiKey: "invalid key", vault: vault)
            XCTFail("invalid rotation must fail")
        } catch { XCTAssertEqual(error as? AgentVaultError, .invalidSecret) }
        let unchanged = try await vault.read(for: api)
        let after = await store.list()
        XCTAssertEqual(unchanged, "fixture-rotated")
        XCTAssertEqual(before, after)
    }

    func testProvisionRejectsReentrantMetadataMutation() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let api = profile(), other = profile("gemini", mode: .nativeAccount)
        let backend = MemorySecretBackend(afterInsert: {
            do {
                try await store.insert(other)
                XCTFail("concurrent metadata insertion must fail")
            } catch { XCTAssertEqual(error as? AgentProvisioningError, .operationInProgress) }
        })
        let vault = AgentCredentialVault(backend: backend)
        try await store.provisionAPIProfile(api, apiKey: "fixture", vault: vault)
        let during = await store.list()
        XCTAssertEqual(during, [api])
        // The operation gate must release on success.
        try await store.insert(other)
        let after = await store.list()
        XCTAssertEqual(Set(after.map { $0.id }), Set([api.id, other.id]))
    }

    func testProvisionReportsFailedRollbackWithoutPublishingMetadata() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend(failRemoval: true))
        let api = profile()
        let path = directory.appendingPathComponent("agent-registry.json")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        do {
            try await store.provisionAPIProfile(api, apiKey: "fixture-orphan", vault: vault)
            XCTFail("failed rollback must be reported")
        } catch {
            XCTAssertEqual(error as? AgentProvisioningError, .credentialCleanupRequired(profileID: api.id))
        }
        let profiles = await store.list()
        let retained = try await vault.read(for: api)
        XCTAssertTrue(profiles.isEmpty)
        XCTAssertEqual(retained, "fixture-orphan")
        // Failed rollback must not permanently lock unrelated metadata operations.
        try FileManager.default.removeItem(at: path)
        try await store.insert(profile("gemini", mode: .nativeAccount))
    }

    func testDisconnectAndRestorePreserveProfileAndOtherCredentials() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile(), other = profile("openai")
        try await store.provisionAPIProfile(api, apiKey: "fixture-first", vault: vault)
        try await store.provisionAPIProfile(other, apiKey: "fixture-other", vault: vault)
        let before = await store.list()
        let initial = try await store.apiCredentialAvailability(id: api.id, vault: vault)
        XCTAssertEqual(initial, .available)

        try await store.disconnectAPICredential(id: api.id, vault: vault)
        try await store.disconnectAPICredential(id: api.id, vault: vault)
        let absent = try await store.apiCredentialAvailability(id: api.id, vault: vault)
        XCTAssertEqual(absent, .missing)
        let reopened = try AgentRegistryStore(directory: directory)
        let persisted = await reopened.list()
        XCTAssertEqual(persisted, before)

        try await store.restoreAPICredential(id: api.id, apiKey: "fixture-restored", vault: vault)
        do {
            try await store.restoreAPICredential(id: api.id, apiKey: "fixture-overwrite", vault: vault)
            XCTFail("restore must not overwrite")
        } catch { XCTAssertEqual(error as? AgentVaultError, .duplicate) }
        let restored = try await vault.read(for: api)
        let unaffected = try await vault.read(for: other)
        let after = await store.list()
        XCTAssertEqual(restored, "fixture-restored")
        XCTAssertEqual(unaffected, "fixture-other")
        XCTAssertEqual(after, before)
    }

    func testCredentialOperationsRejectUnknownAndNativeProfiles() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let native = profile("gemini", mode: .nativeAccount)
        try await store.insert(native)
        for (id, expected) in [(UUID(), AgentRegistryError.unknownProfile),
                               (native.id, AgentRegistryError.unsupportedMode)] {
            do {
                _ = try await store.apiCredentialAvailability(id: id, vault: vault)
                XCTFail("status must reject non-API identity")
            } catch { XCTAssertEqual(error as? AgentRegistryError, expected) }
            do {
                try await store.disconnectAPICredential(id: id, vault: vault)
                XCTFail("disconnect must reject non-API identity")
            } catch { XCTAssertEqual(error as? AgentRegistryError, expected) }
            do {
                try await store.restoreAPICredential(id: id, apiKey: "fixture", vault: vault)
                XCTFail("restore must reject non-API identity")
            } catch { XCTAssertEqual(error as? AgentRegistryError, expected) }
        }
        let remaining = await store.list()
        XCTAssertEqual(remaining, [native])
    }

    func testCredentialBackendFailureIsNotReportedAsMissingOrDisconnected() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend(failRemoval: true, failRead: true))
        let api = profile()
        try await store.provisionAPIProfile(api, apiKey: "fixture", vault: vault)
        do {
            _ = try await store.apiCredentialAvailability(id: api.id, vault: vault)
            XCTFail("read failure must propagate")
        } catch { XCTAssertEqual(error as? AgentVaultError, .keychainFailure(-2)) }
        do {
            try await store.disconnectAPICredential(id: api.id, vault: vault)
            XCTFail("delete failure must propagate")
        } catch { XCTAssertEqual(error as? AgentVaultError, .keychainFailure(-1)) }
        do {
            try await store.restoreAPICredential(id: api.id, apiKey: "fixture-new", vault: vault)
            XCTFail("existing secret must remain")
        } catch { XCTAssertEqual(error as? AgentVaultError, .duplicate) }
        let remaining = await store.list()
        XCTAssertEqual(remaining, [api])
        try await store.insert(profile("gemini", mode: .nativeAccount))
    }

    func testPermanentAPIRemovalRequiresConfirmedMissingCredential() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let api = profile(), other = profile("openai")
        try await store.provisionAPIProfile(api, apiKey: "fixture-first", vault: vault)
        try await store.provisionAPIProfile(other, apiKey: "fixture-other", vault: vault)
        do {
            try await store.removeDisconnectedAPIProfile(id: api.id, vault: vault)
            XCTFail("live credentials must not be orphaned")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .credentialStillPresent) }
        let retained = try await vault.read(for: api)
        XCTAssertEqual(retained, "fixture-first")
        try await store.disconnectAPICredential(id: api.id, vault: vault)
        try await store.removeDisconnectedAPIProfile(id: api.id, vault: vault)
        let reopened = try AgentRegistryStore(directory: directory)
        let remaining = await reopened.list()
        let unaffected = try await vault.read(for: other)
        XCTAssertEqual(remaining, [other])
        XCTAssertEqual(unaffected, "fixture-other")
    }

    func testPermanentAPIRemovalRejectsUnavailableVaultAndNativeProfile() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: MemorySecretBackend(failRead: true))
        let api = profile(), native = profile("gemini", mode: .nativeAccount)
        try await store.insert(api)
        try await store.insert(native)
        let before = await store.list()
        do {
            try await store.removeDisconnectedAPIProfile(id: api.id, vault: vault)
            XCTFail("unavailable vault is not proof of absence")
        } catch { XCTAssertEqual(error as? AgentVaultError, .keychainFailure(-2)) }
        do {
            try await store.removeDisconnectedAPIProfile(id: native.id, vault: vault)
            XCTFail("native session removal requires separate workflow")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .unsupportedMode) }
        let after = await store.list()
        XCTAssertEqual(after, before)
    }

    private func writeIntent(directory: URL, profile: AgentProfile, version: Int = 1) throws -> UUID {
        let operation = UUID()
        let data = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": version,
            "operationID": operation.uuidString,
            "providerID": profile.providerID,
            "profileID": profile.id.uuidString
        ])
        try data.write(to: directory.appendingPathComponent("agent-provisioning.json"))
        return operation
    }

    func testProvisionWritesIntentBeforeKeychainAndClearsAfterCommit() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try AgentRegistryStore(directory: directory)
        let api = profile()
        let journal = directory.appendingPathComponent("agent-provisioning.json")
        let vault = AgentCredentialVault(backend: MemorySecretBackend(afterInsert: {
            do {
                let bytes = try Data(contentsOf: journal)
                let intent = try JSONDecoder().decode(AgentProvisioningIntent.self, from: bytes)
                XCTAssertEqual(intent.profileID, api.id)
                XCTAssertEqual(intent.providerID, api.providerID)
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture-secret"))
            } catch { XCTFail("creation intent must already be persisted: \(error)") }
        }))
        try await store.provisionAPIProfile(api, apiKey: "fixture-secret", vault: vault)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        let pending = await store.pendingProvisioningIntent()
        XCTAssertNil(pending)
    }

    func testInterruptedCreationWithCredentialRequiresManualRecovery() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let api = profile()
        let operation = try writeIntent(directory: directory, profile: api)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        try await vault.insert("fixture-orphan", for: api)
        let store = try AgentRegistryStore(directory: directory)
        let pending = await store.pendingProvisioningIntent()
        XCTAssertEqual(pending?.operationID, operation)
        let state = try await store.inspectPendingProvisioning(vault: vault)
        XCTAssertEqual(state, .orphanCredentialPresent)
        do {
            try await store.acknowledgeResolvedProvisioning(operationID: operation, vault: vault)
            XCTFail("unresolved orphan must retain its intent")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .recoveryPending(profileID: api.id)) }
        do {
            try await store.insert(api)
            XCTFail("metadata-only insertion must not adopt an ambiguous key")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .recoveryPending(profileID: api.id)) }
        do {
            try await store.provisionAPIProfile(profile("openai"), apiKey: "fixture-other", vault: vault)
            XCTFail("new provisioning must not overwrite the pending journal")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .recoveryPending(profileID: api.id)) }
        let retained = try await vault.read(for: api)
        XCTAssertEqual(retained, "fixture-orphan")
        // Simulate explicit external remediation; inspection itself never deletes the secret.
        try await vault.remove(for: api)
        let absent = try await store.inspectPendingProvisioning(vault: vault)
        XCTAssertEqual(absent, .credentialAbsent)
        try await store.acknowledgeResolvedProvisioning(operationID: operation, vault: vault)
        let reopened = try AgentRegistryStore(directory: directory)
        let cleared = await reopened.pendingProvisioningIntent()
        XCTAssertNil(cleared)
    }

    func testInterruptedAfterRegistryCommitCanBeAcknowledgedWithoutDeletingKey() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let api = profile()
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        let initial = try AgentRegistryStore(directory: directory)
        try await initial.provisionAPIProfile(api, apiKey: "fixture-committed", vault: vault)
        let operation = try writeIntent(directory: directory, profile: api)
        let reopened = try AgentRegistryStore(directory: directory)
        let state = try await reopened.inspectPendingProvisioning(vault: vault)
        XCTAssertEqual(state, .registeredCredentialAvailable)
        try await reopened.acknowledgeResolvedProvisioning(operationID: operation, vault: vault)
        let key = try await vault.read(for: api)
        let profiles = await reopened.list()
        XCTAssertEqual(key, "fixture-committed")
        XCTAssertEqual(profiles, [api])
    }

    func testUnknownJournalVersionFailsClosed() throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try writeIntent(directory: directory, profile: profile(), version: 2)
        XCTAssertThrowsError(try AgentRegistryStore(directory: directory)) {
            XCTAssertEqual($0 as? AgentRegistryError, .unsupportedSchema)
        }
    }

    func testOrphanAdoptionRequiresMatchingKeyAndIdentity() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let api = profile()
        let operation = try writeIntent(directory: directory, profile: api)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        try await vault.insert("fixture-existing", for: api)
        let store = try AgentRegistryStore(directory: directory)
        do {
            try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-wrong",
                                                       resolution: .adopt(api), vault: vault)
            XCTFail("wrong key must not adopt")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .recoveryCredentialMismatch) }
        do {
            try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-existing",
                                                       resolution: .adopt(profile("openai")), vault: vault)
            XCTFail("identity must match journal")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .recoveryIdentityMismatch) }
        let pending = await store.pendingProvisioningIntent()
        let before = await store.list()
        XCTAssertEqual(pending?.operationID, operation)
        XCTAssertTrue(before.isEmpty)

        try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-existing",
                                                   resolution: .adopt(api), vault: vault)
        let reopened = try AgentRegistryStore(directory: directory)
        let profiles = await reopened.list()
        let cleared = await reopened.pendingProvisioningIntent()
        let retained = try await vault.read(for: api)
        XCTAssertEqual(profiles, [api])
        XCTAssertNil(cleared)
        XCTAssertEqual(retained, "fixture-existing")
    }

    func testOrphanDiscardRequiresMatchingOperationAndKey() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let api = profile(), other = profile("openai")
        let operation = try writeIntent(directory: directory, profile: api)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        try await vault.insert("fixture-existing", for: api)
        try await vault.insert("fixture-other", for: other)
        let store = try AgentRegistryStore(directory: directory)
        do {
            try await store.resolveOrphanedProvisioning(operationID: UUID(), apiKey: "fixture-existing",
                                                       resolution: .discard, vault: vault)
            XCTFail("wrong operation must fail")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .unknownProfile) }
        do {
            try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-wrong",
                                                       resolution: .discard, vault: vault)
            XCTFail("wrong key must not delete")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .recoveryCredentialMismatch) }
        let retained = try await vault.read(for: api)
        XCTAssertEqual(retained, "fixture-existing")
        try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-existing",
                                                   resolution: .discard, vault: vault)
        let cleared = await store.pendingProvisioningIntent()
        let unaffected = try await vault.read(for: other)
        XCTAssertNil(cleared)
        XCTAssertEqual(unaffected, "fixture-other")
        do {
            _ = try await vault.read(for: api)
            XCTFail("explicit discard must remove only the verified orphan")
        } catch { XCTAssertEqual(error as? AgentVaultError, .missing) }
    }

    func testOrphanResolutionRejectsRegisteredProfileAndPreservesJournalOnWriteFailure() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let api = profile()
        let operation = try writeIntent(directory: directory, profile: api)
        let vault = AgentCredentialVault(backend: MemorySecretBackend())
        try await vault.insert("fixture-existing", for: api)
        let store = try AgentRegistryStore(directory: directory)
        let path = directory.appendingPathComponent("agent-registry.json")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        do {
            try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-existing",
                                                       resolution: .adopt(api), vault: vault)
            XCTFail("failed metadata write must not resolve the intent")
        } catch { XCTAssertEqual(error as? AgentRegistryError, .unsafeStorage) }
        let pending = await store.pendingProvisioningIntent()
        let key = try await vault.read(for: api)
        XCTAssertEqual(pending?.operationID, operation)
        XCTAssertEqual(key, "fixture-existing")
        try FileManager.default.removeItem(at: path)
        try await store.resolveOrphanedProvisioning(operationID: operation, apiKey: "fixture-existing",
                                                   resolution: .adopt(api), vault: vault)
        let later = try writeIntent(directory: directory, profile: api)
        let reopened = try AgentRegistryStore(directory: directory)
        do {
            try await reopened.resolveOrphanedProvisioning(operationID: later, apiKey: "fixture-existing",
                                                          resolution: .discard, vault: vault)
            XCTFail("registered credential must not be discarded as orphan")
        } catch { XCTAssertEqual(error as? AgentProvisioningError, .orphanRecoveryNotApplicable) }
        let preserved = try await vault.read(for: api)
        XCTAssertEqual(preserved, "fixture-existing")
    }
}
