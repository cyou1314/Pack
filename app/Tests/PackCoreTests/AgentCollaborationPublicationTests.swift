import Foundation
import XCTest
@testable import PackCore

final class AgentCollaborationPublicationTests: XCTestCase {
    private let hub = "http://127.0.0.1:8794/mcp"

    private func preview(run: UUID, deadline: Date, owner: Int = 1,
                         status: String = "succeeded") throws -> AgentCollaborationPreview {
        let data = try JSONSerialization.data(withJSONObject: [
            "id": run.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "room_id": 10, "source_message_id": 20, "owner_id": owner,
            "max_calls": 2, "calls_used": 2, "deadline": deadline.timeIntervalSince1970,
            "status": status, "mode": "compare",
            "steps": [
                ["key": "work-0", "task_id": 40, "member_id": 2, "role": "independent-analysis",
                 "after": [], "status": "succeeded"],
                ["key": "synthesis", "task_id": 41, "member_id": 3, "role": "synthesis",
                 "after": ["work-0"], "status": "succeeded"]
            ]
        ] as [String: Any])
        return try AgentCollaborationPreview(hubURL: hub, data: data)
    }

    private func workspace(directory: URL, journal: AgentExecutionJournal) throws -> AgentCollaborationWorkspace {
        let registry = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault()
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal)
        return try AgentCollaborationWorkspace(directory: directory, registry: registry,
            memberBindings: AgentHubMemberBindingStore(directory: directory), vault: vault,
            journal: journal, client: client)
    }

    func testOnlyExactCompletedFinalResultCanBePublishedOnceAcrossRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let run = UUID(), deadline = Date().addingTimeInterval(600)
        let remote = try preview(run: run, deadline: deadline)
        let store = try AgentCollaborationBindingStore(directory: dir)
        let journal = try AgentExecutionJournal(directory: dir)
        let members: [AgentHubMemberBinding] = [
            .init(profileID: UUID(), hubURL: hub, memberID: 2, memberName: "agent-a"),
            .init(profileID: UUID(), hubURL: hub, memberID: 3, memberName: "agent-b")
        ]
        let request = AgentChatRequest(messages: [.init(role: .user, text: "PRIVATE_PROMPT_FIXTURE")])
        let approvals = try Dictionary(uniqueKeysWithValues: remote.plan.steps.map { step in
            (step.key, try AgentCollaborationRequestApproval(
                profileID: XCTUnwrap(members.first { $0.memberID == step.memberID }).profileID,
                providerID: "openai", modelID: "fixture-model", request: request))
        })
        let binding = try await store.prepare(remote.plan, maxRunMicrosUSD: 500_000,
            memberBindings: members, requestApprovals: approvals)
        for step in binding.steps {
            try await store.recordClaim(hubURL: hub, runID: run, stepKey: step.key,
                executionID: step.executionID, fence: String(repeating: "a", count: 32))
            let approval = try XCTUnwrap(step.requestApproval)
            _ = try await journal.prepare(executionID: step.executionID, profileID: step.profileID,
                providerID: approval.providerID, modelID: approval.modelID,
                requestFingerprint: approval.fingerprint, budgetScopeID: binding.budgetScopeID)
            try await journal.markDispatching(step.executionID)
            try await journal.markCompleted(step.executionID, response: .init(
                providerID: "openai", modelID: "actual-model",
                text: step.key == "synthesis" ? "FINAL_RESULT_FIXTURE" : "PRIVATE_WORKER_FIXTURE",
                inputTokens: 10, outputTokens: 5, requestID: "PRIVATE_REQUEST_ID"))
        }
        let ws = try workspace(directory: dir, journal: journal)
        for (snapshot, key) in [
            (remote, "work-0"),
            (try preview(run: run, deadline: deadline, owner: 9), "synthesis"),
            (try preview(run: run, deadline: deadline, status: "active"), "synthesis")
        ] {
            do {
                _ = try await ws.preparePublication(snapshot, stepKey: key)
                XCTFail("ineligible publication accepted")
            } catch { XCTAssertEqual(error as? AgentCollaborationWorkspaceError, .publicationUnavailable) }
        }
        let review = try await ws.preparePublication(remote, stepKey: "synthesis")
        XCTAssertTrue(review.publication.body.contains("FINAL_RESULT_FIXTURE"))
        XCTAssertTrue(review.publication.body.contains("actual-model"))
        XCTAssertFalse(review.publication.body.contains("PRIVATE_"))
        // Merely opening or discarding the review must not consume the attempt.
        let second = try await ws.preparePublication(remote, stepKey: "synthesis")
        XCTAssertEqual(second.publication.body, review.publication.body)
        let forged = AgentCollaborationPublicationReview(runID: review.runID, stepKey: review.stepKey,
            executionID: UUID(), publication: review.publication)
        do {
            _ = try await ws.authorizePublication(forged, preview: remote)
            XCTFail("changed execution identity accepted")
        } catch { XCTAssertEqual(error as? AgentCollaborationWorkspaceError, .publicationUnavailable) }
        let result = try await ws.authorizePublication(review, preview: remote)
        XCTAssertEqual(result, review.publication)
        let reopened = try workspace(directory: dir, journal: journal)
        do {
            _ = try await reopened.preparePublication(remote, stepKey: "synthesis")
            XCTFail("persisted attempt was forgotten")
        } catch { XCTAssertEqual(error as? AgentCollaborationWorkspaceError, .publicationUnavailable) }
        do {
            _ = try await reopened.preparePublication(remote, stepKey: "synthesis", receiptBacked: true)
            XCTFail("An older one-shot publication must not be repeated through the new route")
        } catch { XCTAssertEqual(error as? AgentCollaborationWorkspaceError, .publicationUnavailable) }
        let local = try await reopened.localRuns(hubURL: hub)
        XCTAssertEqual(local.first?.steps.first { $0.id == "synthesis" }?.publicationAttempted, true)
        let persisted = try String(contentsOf: dir.appendingPathComponent("agent-collaboration-bindings.json"),
                                   encoding: .utf8)
        XCTAssertFalse(persisted.contains("FINAL_RESULT_FIXTURE"))
        XCTAssertFalse(persisted.contains("PRIVATE_PROMPT_FIXTURE"))
        XCTAssertFalse(persisted.contains("PRIVATE_REQUEST_ID"))
    }
}
