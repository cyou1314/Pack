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
    private func fixture(enabled: Bool, live: LiveReceipt? = nil) async throws -> (AgentDesktopHandoffResolver, AgentDesktopClaimReceipt) {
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
            memberID: live?.memberID ?? 42, memberName: live?.memberName ?? "desktop-fixture")
        try await bindings.insert(binding, profile: profile)
        try await vault.insert(live?.memberToken ?? "pk-mem-synthetic-fixture-token", for: binding)
        return (.init(registry: registry, bindings: bindings, vault: vault),
            .init(profileID: id, hubURL: binding.hubURL, memberID: binding.memberID,
                  memberName: binding.memberName, taskID: live?.taskID ?? 19,
                  claimToken: live?.claimToken ?? "synthetic_claim"))
    }

    private struct LiveReceipt: Decodable {
        let memberID: Int
        let memberName: String
        let taskID: Int
        let claimToken: String
        let memberToken: String
    }

    @MainActor
    private func awaitState(_ model: AgentDesktopFixtureModel, _ stage: String,
                            _ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !predicate() && ContinuousClock.now < deadline && model.phase != "recovery_required" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard predicate() else {
            XCTFail("Authenticated App fixture failed at \(stage), phase=\(model.phase)")
            throw AgentDesktopHandoffError.denied
        }
    }

    /// The isolated Python runner provisions a real Hub and synthetic claim.
    /// Nothing here contacts a user's account or a pre-existing Hub.
    @MainActor
    func testAuthenticatedAppProcessAgainstIsolatedHub() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let rootPath = env["PACK_DESKTOP_LIVE_TEST_ROOT"] else {
            // The dedicated CI step sets this; normal swift test stays offline.
            throw XCTSkip("Requires isolated Hub runner")
        }
        guard let node = env["PACK_DESKTOP_FIXTURE_TEST_NODE"], node.hasPrefix("/"),
              rootPath.hasPrefix("/") else { throw AgentDesktopHandoffError.denied }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        let data = try Data(contentsOf: root.appendingPathComponent("receipt.json"))
        guard data.count <= 4096 else { throw AgentDesktopHandoffError.denied }
        let live = try JSONDecoder().decode(LiveReceipt.self, from: data)
        let (resolver, receipt) = try await fixture(enabled: true, live: live)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let leaseRoot = root.appendingPathComponent("lease", isDirectory: true)
        let model = AgentDesktopFixtureModel(configuration: .init(node: URL(fileURLWithPath: node),
            script: repo.appendingPathComponent("runtime/computer-use/app-fixture.mjs"), root: leaseRoot))
        defer { model.stop() }
        XCTAssertTrue(model.canStart)
        XCTAssertFalse(model.canObserve)
        // No grant or child before explicit confirmation.
        let handoff = try await resolver.resolve(receipt)
        XCTAssertTrue(model.canStart)
        model.startConfirmed(handoff: handoff)
        try await awaitState(model, "authorization") { model.canObserve }
        model.observe()
        try await awaitState(model, "observation") { model.observed && !model.inFlight }
        model.stop()
        XCTAssertFalse(model.canObserve)
        XCTAssertFalse(model.canStart)
        model.observe()
        try await awaitState(model, "confirmed exit") { model.canStart }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: leaseRoot.path).isEmpty)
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
