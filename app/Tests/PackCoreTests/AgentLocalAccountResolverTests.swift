import Foundation
import XCTest
@testable import PackCore

private actor ResolverSecretBackend: AgentSecretBackend {
    private var values: [String: Data] = [:]

    func insert(account: String, secret: Data) async throws {
        guard values[account] == nil else { throw AgentVaultError.duplicate }
        values[account] = secret
    }

    func read(account: String) async throws -> Data {
        guard let data = values[account] else { throw AgentVaultError.missing }
        return data
    }

    func replace(account: String, secret: Data) async throws {
        guard values[account] != nil else { throw AgentVaultError.missing }
        values[account] = secret
    }

    func remove(account: String) async throws {
        guard values.removeValue(forKey: account) != nil else { throw AgentVaultError.missing }
    }
}

private actor MutatingResolverSecretBackend: AgentSecretBackend {
    private let registry: AgentRegistryStore
    private let profile: AgentProfile
    private var values: [String: Data] = [:]
    private var mutated = false

    init(registry: AgentRegistryStore, profile: AgentProfile) {
        self.registry = registry
        self.profile = profile
    }

    func insert(account: String, secret: Data) async throws {
        guard values[account] == nil else { throw AgentVaultError.duplicate }
        values[account] = secret
    }

    func read(account: String) async throws -> Data {
        guard let data = values[account] else { throw AgentVaultError.missing }
        if !mutated {
            var changed = profile
            changed.displayName += " changed during lookup"
            try await registry.update(changed)
            mutated = true
        }
        return data
    }

    func replace(account: String, secret: Data) async throws {
        guard values[account] != nil else { throw AgentVaultError.missing }
        values[account] = secret
    }

    func remove(account: String) async throws {
        guard values.removeValue(forKey: account) != nil else { throw AgentVaultError.missing }
    }
}

final class AgentLocalAccountResolverTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func profile(
        provider: String,
        mode: AgentConnectionMode,
        capabilities: Set<AgentCapability> = [.chat]
    ) -> AgentProfile {
        let id = UUID()
        return AgentProfile(
            id: id,
            providerID: provider,
            displayName: provider,
            mode: mode,
            modelID: mode == .officialAPI ? "resolver-test-model" : nil,
            credentialReference: .forProfile(id: id, mode: mode),
            contextBoundary: mode == .officialAPI ? .packWorkspace : .providerAccount,
            memoryBoundary: mode == .officialAPI ? .packManaged : .providerManaged,
            enabledCapabilities: capabilities)
    }

    func testAPIResolutionChecksLocalPresenceButDoesNotClaimUpstreamValidity() async throws {
        let registry = try AgentRegistryStore(directory: directory())
        let vault = AgentCredentialVault(backend: ResolverSecretBackend())
        let api = profile(provider: "openai", mode: .officialAPI)
        try await registry.insert(api)
        let destination = AgentExecutionDestination(
            accountRef: api.id.uuidString.lowercased(),
            provider: "openai",
            accessKind: "api")
        let resolver = AgentLocalAccountResolver(registry: registry, vault: vault)

        do {
            _ = try await resolver.resolve(destination)
            XCTFail("missing credential accepted")
        } catch {
            XCTAssertEqual(error as? AgentVaultError, .missing)
        }

        try await vault.insert("fixture-key", for: api)
        let apiResolution = try await resolver.resolve(destination)
        XCTAssertEqual(apiResolution, .apiCredentialPresent(profileID: api.id))

        // Removal must follow the explicit disconnect -> verify absence path.
        try await vault.remove(for: api)
        try await registry.removeDisconnectedAPIProfile(id: api.id, vault: vault)
        do {
            _ = try await resolver.resolve(destination)
            XCTFail("removed profile accepted")
        } catch {
            XCTAssertEqual(error as? AgentRegistryError, .unknownProfile)
        }
    }

    func testNativeResolutionRequiresSeparateBrowserVerificationAndRejectsCrossProvider() async throws {
        let registry = try AgentRegistryStore(directory: directory())
        let native = profile(provider: "chatgpt", mode: .nativeAccount)
        try await registry.insert(native)
        let resolver = AgentLocalAccountResolver(
            registry: registry,
            vault: AgentCredentialVault(backend: ResolverSecretBackend()))
        let id = native.id.uuidString.lowercased()

        let nativeResolution = try await resolver.resolve(
            .init(accountRef: id, provider: "chatgpt", accessKind: "native"))
        XCTAssertEqual(nativeResolution, .nativeSessionRequired(profileID: native.id))

        for destination in [
            AgentExecutionDestination(accountRef: id, provider: "gemini", accessKind: "native"),
            AgentExecutionDestination(accountRef: id, provider: "chatgpt", accessKind: "api"),
            AgentExecutionDestination(accountRef: id, provider: "chatgpt", accessKind: "unknown")
        ] {
            do {
                _ = try await resolver.resolve(destination)
                XCTFail("mismatched binding accepted")
            } catch {
                XCTAssertEqual(error as? AgentAccountResolutionError, .identityMismatch)
            }
        }
    }

    func testInvalidAndNonCanonicalReferencesAreRejected() async throws {
        let registry = try AgentRegistryStore(directory: directory())
        let resolver = AgentLocalAccountResolver(registry: registry)
        for reference in ["", "not-a-uuid", UUID().uuidString] {
            do {
                _ = try await resolver.resolve(.init(
                    accountRef: reference, provider: "openai", accessKind: "api"))
                XCTFail("invalid reference accepted: \(reference)")
            } catch {
                XCTAssertEqual(error as? AgentAccountResolutionError, .invalidReference)
            }
        }
    }

    func testDisabledChatCapabilityIsRejected() async throws {
        let registry = try AgentRegistryStore(directory: directory())
        let api = profile(provider: "openai", mode: .officialAPI, capabilities: [])
        try await registry.insert(api)
        let resolver = AgentLocalAccountResolver(registry: registry)
        do {
            _ = try await resolver.resolve(.init(
                accountRef: api.id.uuidString.lowercased(), provider: "openai", accessKind: "api"))
            XCTFail("profile without chat capability accepted")
        } catch {
            XCTAssertEqual(error as? AgentAccountResolutionError, .chatUnavailable)
        }
    }

    func testProfileChangeDuringKeychainLookupIsRejected() async throws {
        let registry = try AgentRegistryStore(directory: directory())
        let api = profile(provider: "openai", mode: .officialAPI)
        try await registry.insert(api)
        let backend = MutatingResolverSecretBackend(registry: registry, profile: api)
        let vault = AgentCredentialVault(backend: backend)
        try await vault.insert("fixture-key", for: api)
        let resolver = AgentLocalAccountResolver(registry: registry, vault: vault)

        do {
            _ = try await resolver.resolve(.init(
                accountRef: api.id.uuidString.lowercased(), provider: "openai", accessKind: "api"))
            XCTFail("profile changed during vault lookup was accepted")
        } catch {
            XCTAssertEqual(error as? AgentAccountResolutionError, .identityMismatch)
        }
    }
}
