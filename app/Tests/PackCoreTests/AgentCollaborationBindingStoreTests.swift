import Foundation
import XCTest
@testable import PackCore

final class AgentCollaborationBindingStoreTests: XCTestCase {
    private let hub = "http://127.0.0.1:8794/mcp"

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackCollaboration-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    private func plan() -> AgentHubCollaborationPlan {
        .init(hubURL: hub, runID: UUID(), roomID: 10, sourceMessageID: 20, ownerID: 1,
              maxCalls: 2, deadline: Date().addingTimeInterval(300),
              steps: [
                .init(key: "work-0", taskID: 40, memberID: 2, role: "worker", after: []),
                .init(key: "synthesis", taskID: 41, memberID: 3, role: "synthesis",
                      after: ["work-0"])
              ])
    }

    private func members() -> [AgentHubMemberBinding] {
        [.init(profileID: UUID(), hubURL: hub, memberID: 2, memberName: "agent-a"),
         .init(profileID: UUID(), hubURL: hub, memberID: 3, memberName: "agent-b")]
    }

    func testStableIDsAndFenceSurviveRestartWithoutResultContent() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = plan(), bindings = members()
        let store = try AgentCollaborationBindingStore(directory: dir)
        let first = try await store.prepare(p, maxRunMicrosUSD: 500_000,
                                            memberBindings: bindings,
                                            grants: ["synthesis": ["work-0"]])
        let step = try XCTUnwrap(first.steps.first { $0.key == "work-0" })
        let fence = String(repeating: "a", count: 32)
        try await store.recordClaim(hubURL: hub, runID: p.runID, stepKey: step.key,
                                    executionID: step.executionID, fence: fence)
        let reopened = try AgentCollaborationBindingStore(directory: dir)
        let replay = try await reopened.prepare(p, maxRunMicrosUSD: 500_000,
                                                memberBindings: bindings,
                                                grants: ["synthesis": ["work-0"]])
        XCTAssertEqual(replay.executorID, first.executorID)
        XCTAssertEqual(replay.budgetScopeID, first.budgetScopeID)
        XCTAssertEqual(replay.executionIDs, first.executionIDs)
        XCTAssertEqual(replay.steps.first { $0.key == step.key }?.fence, fence)
        XCTAssertEqual(replay.steps.first { $0.key == "synthesis" }?.allowedDependencyOutputs,
                       ["work-0"])
        let file = dir.appendingPathComponent("agent-collaboration-bindings.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let stored = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(stored.contains("apiKey"))
        XCTAssertFalse(stored.contains("response"))
        XCTAssertFalse(stored.contains("messages"))
        XCTAssertTrue(replay.executionIDs.values.allSatisfy { $0.count == 32 })
    }

    func testChangedGrantBudgetProfileAndFenceFailClosed() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = plan(), bindings = members()
        let store = try AgentCollaborationBindingStore(directory: dir)
        let first = try await store.prepare(p, maxRunMicrosUSD: 500_000, memberBindings: bindings)
        do {
            _ = try await store.prepare(p, maxRunMicrosUSD: 500_000, memberBindings: bindings,
                                        grants: ["synthesis": ["work-0"]])
            XCTFail("new disclosure requires a new approved run")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .conflict) }
        do {
            _ = try await store.prepare(p, maxRunMicrosUSD: 500_001, memberBindings: bindings)
            XCTFail("budget changed")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .conflict) }
        do {
            _ = try await store.prepare(p, maxRunMicrosUSD: 500_000, memberBindings: members())
            XCTFail("profile changed")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .conflict) }
        let step = try XCTUnwrap(first.steps.first)
        try await store.recordClaim(hubURL: hub, runID: p.runID, stepKey: step.key,
                                    executionID: step.executionID, fence: String(repeating: "a", count: 32))
        do {
            try await store.recordClaim(hubURL: hub, runID: p.runID, stepKey: step.key,
                                        executionID: step.executionID, fence: String(repeating: "b", count: 32))
            XCTFail("fence changed")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .conflict) }
    }

    func testRequestApprovalPinsExactContentModelAndProfileAcrossRestart() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = plan(), bindings = members()
        let original = AgentChatRequest(messages: [.init(role: .user, text: "private approval fixture")])
        let changed = AgentChatRequest(messages: [.init(role: .user, text: "changed fixture")])
        let approvals = try Dictionary(uniqueKeysWithValues: p.steps.map { step in
            let member = bindings.first { $0.memberID == step.memberID }!
            return (step.key, try AgentCollaborationRequestApproval(
                profileID: member.profileID, providerID: "openai", modelID: "fixture",
                request: original))
        })
        let store = try AgentCollaborationBindingStore(directory: dir)
        let first = try await store.prepare(p, maxRunMicrosUSD: 500_000,
                                            memberBindings: bindings, requestApprovals: approvals)
        let reopened = try AgentCollaborationBindingStore(directory: dir)
        let restored = try await reopened.prepare(p, maxRunMicrosUSD: 500_000,
                                                  memberBindings: bindings, requestApprovals: approvals)
        XCTAssertEqual(first, restored)
        let approval = try XCTUnwrap(restored.steps.first?.requestApproval)
        XCTAssertTrue(try approval.matches(original, profileID: approval.profileID,
                                           providerID: "openai", modelID: "fixture"))
        XCTAssertFalse(try approval.matches(changed, profileID: approval.profileID,
                                            providerID: "openai", modelID: "fixture"))
        XCTAssertFalse(try approval.matches(original, profileID: approval.profileID,
                                            providerID: "openai", modelID: "changed"))
        var modified = approvals
        let key = restored.steps[0].key
        modified[key] = try AgentCollaborationRequestApproval(
            profileID: approval.profileID, providerID: "openai", modelID: "fixture", request: changed)
        do {
            _ = try await reopened.prepare(p, maxRunMicrosUSD: 500_000,
                                            memberBindings: bindings, requestApprovals: modified)
            XCTFail("changed request requires a new approval")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .conflict) }
        let stored = try String(contentsOf: dir.appendingPathComponent(
            "agent-collaboration-bindings.json"), encoding: .utf8)
        XCTAssertFalse(stored.contains("private approval fixture"))
    }

    func testMissingBindingAndUnauthorizedGrantFailBeforePersistence() async throws {
        let dir = try directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = plan()
        let store = try AgentCollaborationBindingStore(directory: dir)
        do {
            _ = try await store.prepare(p, maxRunMicrosUSD: 500_000, memberBindings: [])
            XCTFail("unbound member")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .missingMemberBinding) }
        do {
            _ = try await store.prepare(p, maxRunMicrosUSD: 500_000, memberBindings: members(),
                                        grants: ["work-0": ["synthesis"]])
            XCTFail("non-dependency grant")
        } catch { XCTAssertEqual(error as? AgentCollaborationBindingError, .invalidPlan) }
        XCTAssertFalse(FileManager.default.fileExists(atPath:
            dir.appendingPathComponent("agent-collaboration-bindings.json").path))
    }
}
