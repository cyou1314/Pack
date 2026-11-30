import Foundation
import XCTest
@testable import PackCore

private actor BindingSecretBackend: AgentSecretBackend {
    private var values: [String: Data] = [:]

    func insert(account: String, secret: Data) async throws {
        guard values[account] == nil else { throw AgentVaultError.duplicate }
        values[account] = secret
    }

    func read(account: String) async throws -> Data {
        guard let value = values[account] else { throw AgentVaultError.missing }
        return value
    }

    func replace(account: String, secret: Data) async throws {
        guard values[account] != nil else { throw AgentVaultError.missing }
        values[account] = secret
    }

    func remove(account: String) async throws {
        guard values.removeValue(forKey: account) != nil else {
            throw AgentVaultError.missing
        }
    }
}

final class AgentHubMemberBindingTests: XCTestCase {
    private let hubURL = "http://127.0.0.1:8794/mcp"

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func profile(
        mode: AgentConnectionMode = .officialAPI,
        capabilities: Set<AgentCapability> = [.chat],
        providerID: String? = nil
    ) -> AgentProfile {
        let id = UUID()
        let native = mode == .nativeAccount
        return AgentProfile(
            id: id,
            providerID: providerID ?? (native ? "chatgpt" : "openai"),
            displayName: "Binding test",
            mode: mode,
            modelID: native ? nil : "test-model",
            credentialReference: .forProfile(id: id, mode: mode),
            contextBoundary: native ? .providerAccount : .packWorkspace,
            memoryBoundary: native ? .providerManaged : .packManaged,
            enabledCapabilities: capabilities)
    }

    private func binding(
        _ profile: AgentProfile,
        memberID: Int = 42,
        memberName: String = "pack-agent-12345678",
        hubURL: String? = nil
    ) -> AgentHubMemberBinding {
        AgentHubMemberBinding(
            profileID: profile.id,
            hubURL: hubURL ?? self.hubURL,
            memberID: memberID,
            memberName: memberName,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    func testBindingPersistsAndEnforcesOneToOneHubIdentity() async throws {
        let folder = try directory()
        let store = try AgentHubMemberBindingStore(directory: folder)
        let firstProfile = profile()
        let first = binding(firstProfile)

        try await store.insert(first, profile: firstProfile)
        let found = try await store.binding(profileID: firstProfile.id, hubURL: hubURL)
        XCTAssertEqual(found, first)
        let aliasLookup = try await store.binding(
            profileID: firstProfile.id, hubURL: "http://localhost:8794/mcp")
        XCTAssertEqual(aliasLookup, first)

        let reloaded = try AgentHubMemberBindingStore(directory: folder)
        let values = await reloaded.list()
        XCTAssertEqual(values, [first])

        let duplicateProfile = binding(firstProfile, memberID: 43,
                                        memberName: "pack-agent-87654321")
        do {
            try await store.insert(duplicateProfile, profile: firstProfile)
            XCTFail("same profile was bound twice to one Hub")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .duplicateProfile)
        }

        let secondProfile = profile()
        let duplicateMember = binding(secondProfile)
        do {
            try await store.insert(duplicateMember, profile: secondProfile)
            XCTFail("same Hub member was bound to two profiles")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .duplicateMember)
        }

        let otherHub = binding(firstProfile, memberID: 44,
                               memberName: "pack-agent-abcdef12",
                               hubURL: "https://pack-test.pinggy-free.link/mcp")
        try await store.insert(otherHub, profile: firstProfile)
        let allBindings = await store.list()
        XCTAssertEqual(allBindings.count, 2)
    }

    func testOnlyChatEnabledOfficialAPIProfilesCanBeBound() async throws {
        let store = try AgentHubMemberBindingStore(directory: directory())
        let native = profile(mode: .nativeAccount)
        do {
            try await store.insert(binding(native), profile: native)
            XCTFail("native account was made dispatchable through an API binding")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .unsupportedProfile)
        }

        let noChat = profile(capabilities: [])
        do {
            try await store.insert(binding(noChat), profile: noChat)
            XCTFail("profile without chat capability was bound")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .unsupportedProfile)
        }

        let unsupportedProvider = profile(providerID: "unknown-provider")
        do {
            try await store.insert(binding(unsupportedProvider), profile: unsupportedProvider)
            XCTFail("unsupported API provider was bound")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .unsupportedProfile)
        }
    }

    func testInvalidHubAndMemberIdentifiersAreRejected() async throws {
        let store = try AgentHubMemberBindingStore(directory: directory())
        let api = profile()
        let invalidHub = binding(api, hubURL: "https://example.com/mcp")
        do {
            try await store.insert(invalidHub, profile: api)
            XCTFail("untrusted Hub URL was accepted")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .invalidHubURL)
        }

        let invalidName = binding(api, memberName: "agent with spaces")
        do {
            try await store.insert(invalidName, profile: api)
            XCTFail("invalid Hub member name was accepted")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .invalidMemberName)
        }

        let invalidID = binding(api, memberID: 0)
        do {
            try await store.insert(invalidID, profile: api)
            XCTFail("invalid Hub member ID was accepted")
        } catch {
            XCTAssertEqual(error as? AgentHubBindingError, .invalidMemberID)
        }
    }

    func testRemoveReturnsBindingAndPersistsRemoval() async throws {
        let folder = try directory()
        let store = try AgentHubMemberBindingStore(directory: folder)
        let api = profile()
        let value = binding(api)
        try await store.insert(value, profile: api)

        let removed = try await store.remove(profileID: api.id, hubURL: hubURL)
        XCTAssertEqual(removed, value)
        let values = await store.list()
        XCTAssertTrue(values.isEmpty)

        let reloaded = try AgentHubMemberBindingStore(directory: folder)
        let reloadedBindings = await reloaded.list()
        XCTAssertTrue(reloadedBindings.isEmpty)
    }

    func testHubTokenVaultIsScopedAndNeverWrittenToBindingFile() async throws {
        let folder = try directory()
        let store = try AgentHubMemberBindingStore(directory: folder)
        let api = profile()
        let value = binding(api)
        try await store.insert(value, profile: api)

        let backend = BindingSecretBackend()
        let vault = AgentHubMemberTokenVault(backend: backend)
        let token = "pk-mem-test-token-0123456789abcdef"
        try await vault.insert(token, for: value)
        let storedToken = try await vault.read(for: value)
        XCTAssertEqual(storedToken, token)

        let otherHub = binding(api, memberID: 42, memberName: value.memberName,
                               hubURL: "https://pack-test.pinggy-free.link/mcp")
        do {
            _ = try await vault.read(for: otherHub)
            XCTFail("token crossed Hub boundary")
        } catch {
            XCTAssertEqual(error as? AgentVaultError, .missing)
        }

        let file = folder.appendingPathComponent("agent-hub-bindings.json")
        let contents = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(contents.contains(token))
        XCTAssertFalse(contents.contains("api-key"))
        try await vault.remove(for: value)
        do {
            _ = try await vault.read(for: value)
            XCTFail("deleted token remained readable")
        } catch {
            XCTAssertEqual(error as? AgentVaultError, .missing)
        }
    }

    func testInvalidHubTokenIsRejectedBeforeStorage() async throws {
        let api = profile()
        let value = binding(api)
        let vault = AgentHubMemberTokenVault(backend: BindingSecretBackend())
        do {
            try await vault.insert("not-a-hub-token", for: value)
            XCTFail("invalid Hub token was stored")
        } catch {
            XCTAssertEqual(error as? AgentVaultError, .invalidSecret)
        }
    }
    func testPendingRegistrationSurvivesRestartAndCanBeReconciled() async throws {
        let folder = try directory()
        let store = try AgentHubMemberBindingStore(directory: folder)
        let api = profile()
        let pending = AgentHubPendingRegistration(
            profileID: api.id,
            hubURL: hubURL,
            memberName: "pack-agent-openai-0123456789abcdef0123456789abcdef-12345678",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000))

        try await store.beginRegistration(pending, profile: api)
        try await store.recordPendingMemberID(
            profileID: api.id, hubURL: hubURL, memberID: 42)
        let recorded = AgentHubPendingRegistration(
            profileID: api.id, hubURL: hubURL, memberName: pending.memberName,
            memberID: 42, createdAt: pending.createdAt)
        let found = try await store.pendingRegistration(
            profileID: api.id, hubURL: hubURL)
        XCTAssertEqual(found, recorded)

        let reloaded = try AgentHubMemberBindingStore(directory: folder)
        let persisted = try await reloaded.pendingRegistrations()
        XCTAssertEqual(persisted, [recorded])

        do {
            try await reloaded.beginRegistration(pending, profile: api)
            XCTFail("duplicate pending registration was accepted")
        } catch {
            XCTAssertEqual(
                error as? AgentHubBindingError, .duplicatePendingRegistration)
        }

        try await reloaded.clearPendingRegistration(
            profileID: api.id, hubURL: hubURL)
        let remaining = try await reloaded.pendingRegistrations()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPersistedBindingSupersedesItsPendingRegistration() async throws {
        let folder = try directory()
        let store = try AgentHubMemberBindingStore(directory: folder)
        let api = profile()
        let pending = AgentHubPendingRegistration(
            profileID: api.id,
            hubURL: hubURL,
            memberName: "pack-agent-openai-0123456789abcdef0123456789abcdef-12345678")
        try await store.beginRegistration(pending, profile: api)
        try await store.recordPendingMemberID(
            profileID: api.id, hubURL: hubURL, memberID: 42)

        let binding = AgentHubMemberBinding(
            profileID: api.id,
            hubURL: hubURL,
            memberID: 42,
            memberName: pending.memberName)
        try await store.insert(binding, profile: api)

        let pendingLookup = try await store.pendingRegistration(
            profileID: api.id, hubURL: hubURL)
        XCTAssertNil(pendingLookup)
        let visiblePending = try await store.pendingRegistrations()
        XCTAssertTrue(visiblePending.isEmpty)

        let reloaded = try AgentHubMemberBindingStore(directory: folder)
        let bindings = await reloaded.list()
        XCTAssertEqual(bindings, [binding])
    }

}
