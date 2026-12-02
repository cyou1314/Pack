#if DEBUG
import Foundation
import XCTest
@testable import PackCore

private actor DesktopFixtureSecrets: AgentSecretBackend {
    private var values: [String: Data] = [:]
    func insert(account: String, secret: Data) async throws { values[account] = secret }
    func read(account: String) async throws -> Data {
        guard let data = values[account] else { throw AgentVaultError.missing }
        return data
    }
    func replace(account: String, secret: Data) async throws { values[account] = secret }
    func remove(account: String) async throws { values.removeValue(forKey: account) }
}

final class AgentDesktopHandoffTests: XCTestCase {
    private func fixture(enabled: Bool) async throws -> (AgentDesktopHandoffResolver, AgentDesktopClaimReceipt) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let provider = AgentProvider(id: "openai", displayName: "Fixture", modes: [.officialAPI],
            capabilitiesByMode: enabled ? [.officialAPI: [.chat, .computerUse]] : [:])
        let registry = try AgentRegistryStore(directory: dir, providers: [provider])
        let bindings = try AgentHubMemberBindingStore(directory: dir)
        let vault = AgentHubMemberTokenVault(backend: DesktopFixtureSecrets())
        let id = UUID()
        let profile = AgentProfile(id: id, providerID: "openai", displayName: "Synthetic",
            mode: .officialAPI, credentialReference: .forProfile(id: id, mode: .officialAPI),
            contextBoundary: .packWorkspace, memoryBoundary: .packManaged,
            enabledCapabilities: [.chat, .computerUse])
        try await registry.insert(profile)
        let binding = AgentHubMemberBinding(profileID: id, hubURL: "http://127.0.0.1:8794/mcp",
            memberID: 42, memberName: "desktop-fixture")
        try await bindings.insert(binding, profile: profile)
        try await vault.insert("pk-mem-synthetic-fixture-token", for: binding)
        return (.init(registry: registry, bindings: bindings, vault: vault),
            .init(profileID: id, hubURL: binding.hubURL, memberID: 42,
                  memberName: binding.memberName, taskID: 19, claimToken: "synthetic_claim"))
    }

    func testExactBindingProducesOnlyPrivateWireFields() async throws {
        let (resolver, receipt) = try await fixture(enabled: true)
        let handoff = try await resolver.resolve(receipt)
        let data = try JSONEncoder().encode(handoff)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["profileId", "hubURL", "member", "mode",
            "taskId", "claimToken", "memberToken"]))
        XCTAssertEqual(object["profileId"] as? String, receipt.profileID.uuidString.lowercased())
        XCTAssertEqual(object["taskId"] as? Int, receipt.taskID)
    }

    func testProviderWithoutDesktopSupportCannotResolve() async throws {
        let (resolver, receipt) = try await fixture(enabled: false)
        do { _ = try await resolver.resolve(receipt); XCTFail("unsupported provider authorized") }
        catch is AgentDesktopHandoffError {}
    }

    func testWrongMemberAndRemoteHubCannotResolve() async throws {
        let (resolver, receipt) = try await fixture(enabled: true)
        for (hub, member) in [(receipt.hubURL, 43), ("https://fixture.pinggy-free.link/mcp", 42)] {
            let wrong = AgentDesktopClaimReceipt(profileID: receipt.profileID,
                hubURL: hub, memberID: member, memberName: receipt.memberName,
                taskID: receipt.taskID, claimToken: receipt.claimToken)
            do { _ = try await resolver.resolve(wrong); XCTFail("wrong binding authorized") }
            catch is AgentDesktopHandoffError {}
        }
    }
}
#endif
