import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

private actor CollaborationFixtureSecrets: AgentSecretBackend {
    private var values: [String: Data] = [:]

    func insert(account: String, secret: Data) throws {
        guard values[account] == nil else { throw AgentVaultError.duplicate }
        values[account] = secret
    }

    func read(account: String) throws -> Data {
        guard let value = values[account] else { throw AgentVaultError.missing }
        return value
    }

    func replace(account: String, secret: Data) throws {
        _ = try read(account: account)
        values[account] = secret
    }

    func remove(account: String) throws {
        _ = try read(account: account)
        values.removeValue(forKey: account)
    }
}

private actor CollaborationFixtureProvider: AgentHTTPTransport {
    static let result = "COLLABORATION_ROUND_TRIP_RESULT"
    static let openAIAnalysis = "PRIVATE_OPENAI_ANALYSIS"
    static let geminiAnalysis = "AUTHORIZED_GEMINI_ANALYSIS"
    static let synthesis = "COMPARE_FINAL_DELIVERY"
    static let teamWorker = "TEAM_WORKER_OUTPUT"
    static let teamReview = "TEAM_REVIEW_OUTPUT"
    static let teamDraft = "TEAM_DRAFT_DELIVERY"
    static let teamRevised = "TEAM_REVISED_DELIVERY"
    static let extensionDelivery = #"["Verified","Fixture source","No open items"]"#
    static let githubDelivery = #"["Installer updated","Verify install on a Mac","https://github.com/cyou1314/pack/pull/86/files"]"#
    static let draftDelivery = #"{"name":"测试扩展","fields":[{"label":"输入","kind":"shortText","required":true}],"sections":["结果"],"instruction":"核对输入。"}"#
    private(set) var calls = 0
    private(set) var bodies: [String] = []

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        calls += 1
        let body = String(decoding: request.body, as: UTF8.self)
        bodies.append(body)
        if body.contains("EXTENSION_LAB_TIMEOUT_FIXTURE") { throw AgentProviderError.requestTimedOut }
        if request.url.host == "generativelanguage.googleapis.com" {
            let output = body.contains("TEAM_REVIEW_FIXTURE") ? Self.teamReview : Self.geminiAnalysis
            let response = """
            {"id":"gemini-fixture","status":"completed","model":"gemini-4-carbon","service_tier":"standard",
             "steps":[{"type":"model_output","content":[{"type":"text","text":"\(output)"}]}],
             "usage":{"total_input_tokens":12,"total_output_tokens":7,"total_tokens":19}}
            """
            return .init(statusCode: 200, headers: [:], body: Data(response.utf8))
        }
        XCTAssertEqual(request.url.host, "api.openai.com")
        let result: String
        if body.contains("EXTENSION_MALFORMED_FIXTURE") { result = "Too few sections" }
        else if body.contains("EXTENSION_FORM_FIXTURE") { result = Self.extensionDelivery }
        else if body.contains(AgentGitHubReviewFixture.diffMarker) { result = Self.githubDelivery }
        else if body.contains("转换为可编辑的单 Agent 草稿") { result = Self.draftDelivery }
        else if body.contains("SYNTHESIZE_FIXTURE") { result = Self.synthesis }
        else if body.contains("OPENAI_ANALYZE_FIXTURE") { result = Self.openAIAnalysis }
        else if body.contains("TEAM_FINAL_REVISED_FIXTURE") { result = Self.teamRevised }
        else if body.contains("TEAM_FINAL_FIRST_FIXTURE") { result = Self.teamDraft }
        else if body.contains("TEAM_WORK_FIXTURE") { result = Self.teamWorker }
        else { result = Self.result }
        let encodedResult = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        let response = """
        {"id":"fixture-response","status":"completed","model":"gpt-6.2-sol",
         "output":[{"type":"message","content":[{"type":"output_text","text":\(encodedResult)}]}],
         "service_tier":"default","usage":{"input_tokens":12,"output_tokens":7}}
        """
        return .init(statusCode: 200, headers: [:], body: Data(response.utf8))
    }
}

final class AgentCollaborationRoundTripTests: XCTestCase {
    private enum Interrupt: Error {
        case lostClaimReceipt
        case beforeHubCompletion
    }

    private struct CommandAction: Decodable {
        let action: String
    }

    // Bind the Pack loopback port exclusively before starting the MCP server.
    // A port conflict fails before any fixture credentials are used.
    private static let hubFixture = """
    import os
    import socket
    import sys
    from pathlib import Path

    import uvicorn

    sys.path.insert(0, sys.argv[1])
    import hub

    hub.BASE = os.getcwd()
    hub.DB_PATH = os.path.join(hub.BASE, "pack.db")
    hub.ATTACH_DIR = os.path.join(hub.BASE, "attachments")
    hub.init()

    class FixtureServer(uvicorn.Server):
        async def startup(self, sockets=None):
            await super().startup(sockets=sockets)
            if self.started:
                ready = Path("port.tmp")
                ready.write_text(str(sockets[0].getsockname()[1]), encoding="utf-8")
                ready.replace("port")

    with socket.socket() as listener:
        # Adjacent XCTest cases use the same pinned trial port after full
        # shutdown. Allow TIME_WAIT reuse, never a second listening socket.
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 8794))
        app = hub.build_server().http_app(path="/mcp", transport="streamable-http")
        config = uvicorn.Config(app, log_level="warning", timeout_graceful_shutdown=2)
        FixtureServer(config).run(sockets=[listener])
    """

    func testApprovedSingleProviderRunRecoversAndPublishesOnlyOnce() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GITHUB_ACTIONS"] == "true" || environment["PACK_TEST_COLLABORATION_E2E"] == "1" else {
            throw XCTSkip("Requires the Hub Python dependencies. Enable PACK_TEST_COLLABORATION_E2E=1 to run locally.")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackCollaborationRoundTrip-" + UUID().uuidString, isDirectory: true)
        let hubDirectory = directory.appendingPathComponent("Hub", isDirectory: true)
        let workspaceDirectory = directory.appendingPathComponent("Workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        for child in [hubDirectory, workspaceDirectory] {
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let hubSource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("hub")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", Self.hubFixture, hubSource.path]
        process.currentDirectoryURL = hubDirectory
        process.environment = [
            "PATH": environment["PATH"] ?? "/usr/bin:/bin",
            "HOME": hubDirectory.path,
            "PYTHONDONTWRITEBYTECODE": "1",
            "PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"
        ]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let endpoint = try await fixtureEndpoint(hubDirectory, process: process)
        let dispatcherToken = try String(contentsOf: hubDirectory.appendingPathComponent(".dispatcher_token"),
                                         encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let dispatcher = HubClient(cfg: .init(hubUrl: endpoint, token: dispatcherToken, ownerToken: nil))
        let ownerRegistration = try await dispatcher.call(name: "member_register", args: ["name": "owner"])
        let member = try await dispatcher.call(name: "member_register", args: ["name": "fixture-agent"])
        let ownerToken = try XCTUnwrap(ownerRegistration["token"] as? String)
        let memberID = try XCTUnwrap(member["member_id"] as? Int)
        let owner = HubClient(cfg: .init(hubUrl: endpoint, token: ownerToken, ownerToken: ownerToken))
        let ownerID = try await owner.collaborationCapability()
        let source = try await owner.call(name: "room_post", args: ["room": "pack-main", "body": "Fixture source"])
        let sourceID = try XCTUnwrap(source["message_id"] as? Int)
        let preview = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: sourceID,
            mode: "focus", leader: "fixture-agent", workers: [], reviewer: "", maxCalls: 1)
        XCTAssertEqual(preview.ownerID, ownerID)
        XCTAssertEqual(preview.steps.map(\.key), ["answer"])
        XCTAssertEqual(preview.steps.first?.memberID, memberID)
        XCTAssertEqual(preview.callsUsed, 0)
        let taskID = try XCTUnwrap(preview.steps.first?.taskID)
        let openedCard = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID)
        XCTAssertEqual(openedCard, preview)
        let pendingBoard = try await dispatcher.call(name: "task_list", args: ["room": "pack-main"])
        let pendingRows = try XCTUnwrap(pendingBoard["tasks"] as? [[String: Any]])
        let pendingCard = try XCTUnwrap(pendingRows.first { $0["id"] as? Int == taskID })
        XCTAssertEqual(pendingCard["status"] as? String, "blocked", "Legacy task followers must not claim this card")
        XCTAssertEqual(pendingCard["collaboration_step_status"] as? String, "pending")
        do {
            _ = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID + 1)
            XCTFail("A task card must not open across room boundaries")
        } catch is HubError { }

        let profileID = UUID()
        let profile = AgentProfile(id: profileID, providerID: "openai", displayName: "Fixture provider",
            mode: .officialAPI, modelID: "gpt-6.2-sol",
            credentialReference: .forProfile(id: profileID, mode: .officialAPI),
            contextBoundary: .packWorkspace, memoryBoundary: .packManaged, enabledCapabilities: [.chat])
        let secrets = CollaborationFixtureSecrets()
        let vault = AgentCredentialVault(backend: secrets)
        let registry = try AgentRegistryStore(directory: workspaceDirectory)
        try await registry.provisionAPIProfile(profile, apiKey: "fixture-only-provider-key", vault: vault)
        let links = try AgentHubMemberBindingStore(directory: workspaceDirectory)
        try await links.insert(.init(profileID: profileID, hubURL: endpoint,
                                     memberID: memberID, memberName: "fixture-agent"), profile: profile)
        let provider = CollaborationFixtureProvider()
        let pricingDirectory = try AgentPricingDirectory(directory: workspaceDirectory)
        let workspace = try openWorkspace(workspaceDirectory, secrets: secrets, provider: provider,
                                          pricingDirectory: pricingDirectory)
        let request = AgentChatRequest(messages: [.init(role: .user, text: "LOCAL_REQUEST_FIXTURE")])
        do {
            _ = try await workspace.review(preview, requests: ["answer": request],
                                           grants: [:], maxRunMicrosUSD: 1)
            XCTFail("A base request above the budget must not reach approval")
        } catch AgentCostBudgetError.runBudgetExceeded {}
        let afterBudgetRejection = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID)
        XCTAssertEqual(afterBudgetRejection.callsUsed, 0)
        let review = try await workspace.review(preview, requests: ["answer": request],
                                                grants: [:], maxRunMicrosUSD: 500_000)
        XCTAssertGreaterThan(try XCTUnwrap(review.steps.first?.baseHoldMicrosUSD), 1)
        let approvedPrice = try XCTUnwrap(review.steps.first?.request.approvedPricing)
        let beforeApproval = await provider.calls
        XCTAssertEqual(beforeApproval, 0)
        let pair: AgentCollaborationWorkspace.Pair = { id, publicKey in
            try await owner.pairCollaborationExecutor(executorID: id, publicKey: publicKey, hubURL: endpoint)
        }

        // Hub commits the claim, but the executor never receives the fence.
        do {
            _ = try await workspace.executeApproved(review, pair: pair) { signed in
                let command = try JSONDecoder().decode(CommandAction.self, from: Data(signed.payload.utf8))
                let reply = try await owner.collaborationExecutorCommand(signed)
                if command.action == "claim", reply.accepted { throw Interrupt.lostClaimReceipt }
                return reply
            }
            XCTFail("Expected to lose the claim receipt after the Hub accepted it")
        } catch Interrupt.lostClaimReceipt { }
        let claimed = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID)
        XCTAssertEqual(claimed.steps.first?.status, "running")
        XCTAssertEqual(claimed.callsUsed, 1)
        let callsBeforeRecovery = await provider.calls
        XCTAssertEqual(callsBeforeRecovery, 0)

        // Reopen the task, recover the claim, then interrupt after the result
        // is durable but before the Hub receives finish.
        let newPrice = try PricingCatalogFixture.rate(input: 20_000_000, output: 100_000_000)
        let update = try AgentPricingRelease(object: PricingCatalogFixture.object(revision: 2, rates: [newPrice]))
        try await pricingDirectory.apply(update)
        let updatedDirectory = try AgentPricingDirectory(directory: workspaceDirectory)
        let afterClaim = try openWorkspace(workspaceDirectory, secrets: secrets, provider: provider,
                                           pricingDirectory: updatedDirectory)
        let selected = await updatedDirectory.selection()
        XCTAssertEqual(selected.release?.revision, 2)
        let originalRequests = try await afterClaim.savedRequests(for: claimed)
        let afterClaimReview = try await afterClaim.review(claimed, requests: XCTUnwrap(originalRequests),
                                                           grants: [:], maxRunMicrosUSD: 500_000)
        XCTAssertEqual(afterClaimReview.steps.first?.request.approvedPricing, approvedPrice)
        do {
            _ = try await afterClaim.executeApproved(afterClaimReview, pair: pair) { signed in
                let command = try JSONDecoder().decode(CommandAction.self, from: Data(signed.payload.utf8))
                if command.action == "finish" { throw Interrupt.beforeHubCompletion }
                return try await owner.collaborationExecutorCommand(signed)
            }
            XCTFail("Expected the simulated interruption before Hub completion")
        } catch Interrupt.beforeHubCompletion { }
        let pending = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID)
        XCTAssertEqual(pending.status, "active")
        XCTAssertEqual(pending.callsUsed, 1)
        let afterInterruption = await provider.calls
        XCTAssertEqual(afterInterruption, 1)

        let recovered = try openWorkspace(workspaceDirectory, secrets: secrets, provider: provider,
                                          pricingDirectory: updatedDirectory)
        let restoredRequests = try await recovered.savedRequests(for: pending)
        let resumedReview = try await recovered.review(pending, requests: XCTUnwrap(restoredRequests),
                                                        grants: [:], maxRunMicrosUSD: 500_000)
        let resumed = try await recovered.executeApproved(resumedReview, pair: pair) { signed in
            try await owner.collaborationExecutorCommand(signed)
        }
        XCTAssertEqual(resumed.values.map(\.text), [CollaborationFixtureProvider.result])
        let afterResume = await provider.calls
        XCTAssertEqual(afterResume, 1, "Resume should replay Hub metadata only")
        let localRuns = try await recovered.localRuns(hubURL: endpoint, roomID: preview.roomID)
        let local = try XCTUnwrap(localRuns.first(where: { $0.id == preview.runID })?.steps.first)
        XCTAssertEqual(local.state, .completed)
        XCTAssertEqual(local.response?.reportedModelID, "gpt-6.2-sol")
        XCTAssertEqual(local.cost?.state, .settled)
        let usage = try XCTUnwrap(local.response)
        let paidInput = Int64(try XCTUnwrap(usage.inputTokens))
        let paidOutput = Int64(try XCTUnwrap(usage.outputTokens))
        let originalCharge = try AgentCostCalculator.actualCost(inputTokens: paidInput,
            outputTokens: paidOutput, pricing: approvedPrice)
        let updatedCharge = try AgentCostCalculator.actualCost(inputTokens: paidInput,
            outputTokens: paidOutput, pricing: newPrice)
        XCTAssertEqual(local.cost?.pricingVersion, approvedPrice.pricingVersion)
        XCTAssertEqual(local.cost?.actualMicrosUSD, originalCharge)
        XCTAssertNotEqual(local.cost?.actualMicrosUSD, updatedCharge)
        let complete = try await owner.readCollaboration(runID: preview.runID)
        XCTAssertEqual(complete.status, "succeeded")
        XCTAssertEqual(complete.callsUsed, 1)
        let board = try await dispatcher.call(name: "task_list", args: ["room": "pack-main"])
        let boardRows = try XCTUnwrap(board["tasks"] as? [[String: Any]])
        let completedCard = try XCTUnwrap(boardRows.first { $0["id"] as? Int == taskID })
        XCTAssertEqual(completedCard["collaboration_step_status"] as? String, "succeeded")

        let publication = try await recovered.preparePublication(complete, stepKey: "answer", receiptBacked: true)
        XCTAssertTrue(publication.publication.body.contains(CollaborationFixtureProvider.result))
        XCTAssertFalse(publication.publication.body.contains("LOCAL_REQUEST_FIXTURE"))
        // Crash after writing the local intent, before sending anything to the Hub.
        _ = try await recovered.authorizePublication(publication, preview: complete)
        let reopened = try openWorkspace(workspaceDirectory, secrets: secrets, provider: provider)
        let fresh = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID)
        XCTAssertNil(fresh.publicationMessageID)
        let retry = try await reopened.preparePublication(fresh, stepKey: "answer", receiptBacked: true)
        let confirmed = try await reopened.authorizePublication(retry, preview: fresh)
        do {
            _ = try await owner.publishCollaboration(runID: fresh.runID, executionID: UUID(),
                roomID: fresh.roomID, room: "pack-main", body: confirmed.body)
            XCTFail("An unrelated execution must not publish this task's result")
        } catch is HubError { }
        // Commit the publication and discard the response. Opening the task again
        // must show the receipt even when the App never recorded the response.
        _ = try await owner.publishCollaboration(runID: fresh.runID, executionID: retry.executionID,
            roomID: fresh.roomID, room: "pack-main", body: confirmed.body)
        let afterLostReceipt = try await owner.readCollaboration(taskID: taskID, roomID: preview.roomID)
        let publishedID = try XCTUnwrap(afterLostReceipt.publicationMessageID)
        let duplicate = try await owner.publishCollaboration(runID: fresh.runID, executionID: retry.executionID,
            roomID: fresh.roomID, room: "pack-main", body: confirmed.body)
        XCTAssertEqual(duplicate, publishedID)
        do {
            _ = try await owner.publishCollaboration(runID: fresh.runID, executionID: retry.executionID,
                roomID: fresh.roomID, room: "pack-main", body: confirmed.body + " changed")
            XCTFail("A retry must not replace the original result")
        } catch is HubError { }
        let history = try await owner.call(name: "room_read_new", args: ["room": "pack-main"])
        let messages = try XCTUnwrap(history["messages"] as? [[String: Any]])
        let matching = messages.filter {
            ($0["body"] as? String)?.contains(CollaborationFixtureProvider.result) == true
        }
        XCTAssertEqual(matching.count, 1)
        XCTAssertEqual(matching.first?["id"] as? Int, publishedID)
        XCTAssertEqual(matching.first?["body"] as? String, confirmed.body)
        XCTAssertEqual(matching.first?["author"] as? String, "owner")
        XCTAssertEqual(matching.first?["kind"] as? String, "chat")
        try await verifyCompareFlow(owner: owner, dispatcher: dispatcher, pair: pair, endpoint: endpoint,
                                    directory: workspaceDirectory, secrets: secrets, provider: provider)
        try await verifySkillChangeBlocksDispatch(owner: owner, dispatcher: dispatcher, pair: pair,
            directory: workspaceDirectory, secrets: secrets, provider: provider)
        try await verifyTeamRevision(owner: owner, dispatcher: dispatcher, pair: pair, endpoint: endpoint,
                                     directory: workspaceDirectory, secrets: secrets, provider: provider)
        try await verifyExtensionRoomFlow(owner: owner, dispatcher: dispatcher, pair: pair, roomID: preview.roomID,
                                          directory: workspaceDirectory, secrets: secrets, provider: provider)
        try await verifyGitHubReviewFlow(owner: owner, pair: pair, roomID: preview.roomID,
                                         directory: workspaceDirectory, secrets: secrets, provider: provider)

        try await verifyExtensionLabBillingReview(registry: registry, vault: vault, profile: profile,
                                                  directory: workspaceDirectory, provider: provider)
    }

    private func verifyExtensionLabBillingReview(registry: AgentRegistryStore, vault: AgentCredentialVault,
                                                   profile: AgentProfile, directory: URL,
                                                   provider: CollaborationFixtureProvider) async throws {
        let authorClient = AgentProviderClient(registry: registry, vault: vault,
            journal: try AgentExecutionJournal(directory: directory),
            costLedger: try AgentCostLedger(directory: directory), transport: provider)
        let brief = try AgentExtensionAuthoring.request(brief: "创建一个检查输入资料的扩展")
        let callsBeforeDraft = await provider.calls
        let timeout = AgentChatRequest(messages: [.init(role: .user, text: "EXTENSION_LAB_TIMEOUT_FIXTURE")])
        let heldScope = UUID()
        var comparison = AgentExtensionComparisonRun(requests: [brief, timeout, brief], profiles: [profile])
        let first = try XCTUnwrap(comparison.remaining.first)
        do {
            _ = try await authorClient.runExtensionLab(first.request, profile: first.profile,
                executionID: first.executionID, scopeID: heldScope, budgetMicrosUSD: 1)
            XCTFail("The extension lab must not exceed the approved model budget")
        } catch AgentCostLedgerError.runBudgetExceeded {}
        let afterDenied = await provider.calls
        XCTAssertEqual(afterDenied, callsBeforeDraft)
        let receipt = try await authorClient.runExtensionLab(first.request, profile: first.profile,
            executionID: first.executionID, scopeID: heldScope, budgetMicrosUSD: 500_000)
        let replay = try await authorClient.runExtensionLab(first.request, profile: first.profile,
            executionID: first.executionID, scopeID: heldScope, budgetMicrosUSD: 500_000)
        XCTAssertEqual(replay.response.text, receipt.response.text)
        comparison.record(id: first.id, outcome: .completed(receipt))
        let draft = try AgentExtensionAuthoring.draft(from: receipt.response.text)
        XCTAssertEqual(draft.name, "测试扩展")
        XCTAssertNotNil(receipt.estimatedMicrosUSD)
        let callsAfterDraft = await provider.calls
        XCTAssertEqual(callsAfterDraft, callsBeforeDraft + 1)

        let uncertain = try XCTUnwrap(comparison.remaining.first)
        do {
            _ = try await authorClient.runExtensionLab(uncertain.request, profile: uncertain.profile,
                executionID: uncertain.executionID, scopeID: heldScope, budgetMicrosUSD: 500_000)
            XCTFail("A lost model receipt must put the lab on hold")
        } catch AgentExtensionLabError.outcomeUnknown {
            comparison.record(id: uncertain.id, outcome: .outcomeUnknown("receipt missing"))
        }
        let interrupted = await authorClient.pendingExtensionLabCharges()
        let held = try XCTUnwrap(interrupted.first)
        XCTAssertEqual(interrupted.count, 1)
        XCTAssertEqual(held.executionID, uncertain.executionID)
        XCTAssertEqual(held.scopeID, heldScope)
        XCTAssertEqual(held.state, .unknown)

        let reopenedLab = AgentProviderClient(registry: registry, vault: vault,
            journal: try AgentExecutionJournal(directory: directory),
            costLedger: try AgentCostLedger(directory: directory), transport: provider)
        do {
            _ = try await reopenedLab.runExtensionLab(brief, profile: profile,
                                                   scopeID: UUID(), budgetMicrosUSD: 500_000)
            XCTFail("A new budget scope cannot bypass an unknown charge")
        } catch AgentCostLedgerError.extensionReviewRequired {}
        let afterBlocked = await provider.calls
        XCTAssertEqual(afterBlocked, callsAfterDraft + 1)

        try await reopenedLab.acknowledgeExtensionLabCharges([held.executionID])
        let remainingCharges = await reopenedLab.pendingExtensionLabCharges()
        XCTAssertTrue(remainingCharges.isEmpty)
        let preserved = await reopenedLab.collaborationCostReservations(scopeID: heldScope)
        let originalHold = preserved.first { $0.executionID == held.executionID }
        XCTAssertEqual(originalHold?.state, .unknown)
        XCTAssertEqual(originalHold?.reservedMicrosUSD, held.reservedMicrosUSD)

        do {
            _ = try await reopenedLab.runExtensionLab(uncertain.request, profile: uncertain.profile,
                executionID: uncertain.executionID, scopeID: heldScope, budgetMicrosUSD: 500_000)
            XCTFail("Billing acknowledgement must not make the original request retryable")
        } catch AgentExtensionLabError.outcomeUnknown {}
        let afterOriginalRetry = await provider.calls
        XCTAssertEqual(afterOriginalRetry, afterBlocked)

        XCTAssertEqual(comparison.remaining.map(\.id), [2])
        for item in comparison.remaining {
            let result = try await reopenedLab.runExtensionLab(item.request, profile: item.profile,
                executionID: item.executionID, scopeID: heldScope, budgetMicrosUSD: 500_000)
            comparison.record(id: item.id, outcome: .completed(result))
        }
        let afterContinue = await provider.calls
        XCTAssertEqual(afterContinue, afterBlocked + 1)
        XCTAssertTrue(comparison.remaining.isEmpty)
        guard case .completed(let original)? = comparison.item(id: first.id)?.outcome else {
            return XCTFail("Continue must preserve the first result")
        }
        XCTAssertEqual(original.response.text, receipt.response.text)
    }

    private func verifyCompareFlow(owner: HubClient, dispatcher: HubClient,
                                   pair: @escaping AgentCollaborationWorkspace.Pair, endpoint: String, directory: URL,
                                   secrets: CollaborationFixtureSecrets, provider: CollaborationFixtureProvider)
        async throws {
        let member = try await dispatcher.call(name: "member_register", args: ["name": "fixture-gemini"])
        let memberID = try XCTUnwrap(member["member_id"] as? Int)
        let id = UUID()
        let profile = AgentProfile(id: id, providerID: "gemini-api", displayName: "Gemini fixture",
            mode: .officialAPI, modelID: "gemini-4-carbon",
            credentialReference: .forProfile(id: id, mode: .officialAPI),
            contextBoundary: .packWorkspace, memoryBoundary: .packManaged, enabledCapabilities: [.chat])
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(profile, apiKey: "fixture-only-gemini-key",
                                               vault: AgentCredentialVault(backend: secrets))
        let links = try AgentHubMemberBindingStore(directory: directory)
        try await links.insert(.init(profileID: id, hubURL: endpoint, memberID: memberID,
                                     memberName: "fixture-gemini"), profile: profile)

        let ws = try openWorkspace(directory, secrets: secrets, provider: provider)
        let fixture = try AgentWorkflowGitHubFixture()
        let catalog = fixture.catalog
        let original = try await catalog.version(reference: fixture.originalCompareReference)
        let template = original.template
        let skillName = "证据复核"
        let instruction = "FIXTURE_SKILL_EVIDENCE_V1"
        _ = try await dispatcher.call(name: "skill_publish", args: ["name": skillName, "body": instruction])
        _ = try await dispatcher.call(name: "skill_assign", args: ["name": skillName, "member_name": "fixture-gemini"])
        let source = try await owner.call(name: "room_post",
            args: ["room": "pack-main", "body": "Compare fixture source 【技能：\(skillName)】"])
        let sourceID = try XCTUnwrap(source["message_id"] as? Int)
        let plan = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: sourceID,
            mode: template.mode, leader: "fixture-agent", workers: ["fixture-gemini"], reviewer: "", maxCalls: 3,
            workflowRef: original.id)
        let latest = try await catalog.latest()
        let update = try XCTUnwrap(latest.first { $0.template.mode == "compare" })
        XCTAssertEqual(update.template.version, template.version + 1)
        XCTAssertNotEqual(update.id, original.id)
        do {
            _ = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: sourceID,
                mode: template.mode, leader: "fixture-agent", workers: ["fixture-gemini"], reviewer: "", maxCalls: 3,
                workflowRef: update.id)
            XCTFail("A retry cannot change a task's pinned workflow version")
        } catch is HubError { }
        let final = try XCTUnwrap(plan.finalDeliveryStep)
        XCTAssertEqual(final.key, "final")
        XCTAssertEqual(final.role, "synthesis")
        let inputs = ["analysis-0": "OPENAI_ANALYZE_FIXTURE", "analysis-1": "GEMINI_ANALYZE_FIXTURE",
                      "final": "SYNTHESIZE_FIXTURE"]
        let skills = try await owner.readCollaborationSkills(plan)
        let requests = try skills.applying(to: workflowRequests(template, plan: plan, inputs: inputs))
        let instructed = try XCTUnwrap(requests["analysis-1"]?.messages.first)
        XCTAssertEqual(instructed.role, .system)
        XCTAssertTrue(instructed.text.contains("「\(skillName)」v1"))
        XCTAssertEqual(requests["analysis-0"]?.messages.count, 1)
        XCTAssertEqual(requests["final"]?.messages.count, 1)
        let token = try XCTUnwrap(member["token"] as? String)
        let memberClient = HubClient(cfg: .init(hubUrl: endpoint, token: token, ownerToken: nil))
        do {
            _ = try await memberClient.readCollaborationSkills(plan)
            XCTFail("A member must not open owner-scoped skill previews")
        } catch AgentCollaborationSkillError.unavailable { }
        let review = try await ws.review(plan, requests: requests,
                                         grants: ["final": ["analysis-1"]], maxRunMicrosUSD: template.budgetMicrosUSD)
        let results = try await ws.executeApproved(review, pair: pair) { signed in
            try await owner.collaborationExecutorCommand(signed)
        }
        let resultTexts = Set(results.values.map { $0.text })
        XCTAssertEqual(resultTexts, [
            CollaborationFixtureProvider.openAIAnalysis, CollaborationFixtureProvider.geminiAnalysis,
            CollaborationFixtureProvider.synthesis
        ])
        let bodies = await provider.bodies
        XCTAssertEqual(bodies.count, 4)
        let requestsWithSkill = bodies.filter { $0.contains(instruction) }
        XCTAssertEqual(requestsWithSkill.count, 1)
        XCTAssertTrue(requestsWithSkill.first?.contains("system_instruction") == true)
        XCTAssertTrue(requestsWithSkill.first?.contains("GEMINI_ANALYZE_FIXTURE") == true)
        let synthesis = try XCTUnwrap(bodies.last)
        XCTAssertTrue(synthesis.contains("SYNTHESIZE_FIXTURE"))
        XCTAssertTrue(synthesis.contains(CollaborationFixtureProvider.geminiAnalysis))
        XCTAssertFalse(synthesis.contains(CollaborationFixtureProvider.openAIAnalysis))

        let completed = try await owner.readCollaboration(taskID: final.taskID, roomID: plan.roomID)
        XCTAssertEqual(completed.status, "succeeded")
        XCTAssertEqual(completed.callsUsed, 3)
        let delivery = try await ws.preparePublication(completed, stepKey: final.key,
                                                      receiptBacked: true, workflow: original)
        XCTAssertTrue(delivery.publication.body.contains(CollaborationFixtureProvider.synthesis))
        let confirmed = try await ws.authorizePublication(delivery, preview: completed, workflow: original)
        let messageID = try await owner.publishCollaboration(runID: completed.runID,
            executionID: delivery.executionID, roomID: completed.roomID, room: "pack-main", body: confirmed.body)
        let reopened = try await owner.readCollaboration(taskID: final.taskID, roomID: plan.roomID)
        XCTAssertEqual(reopened.publicationMessageID, messageID)
        XCTAssertEqual(reopened.workflowRef, original.id)
        let pinned = try await catalog.version(reference: XCTUnwrap(reopened.workflowRef))
        XCTAssertEqual(pinned, original)
    }

    private func verifySkillChangeBlocksDispatch(owner: HubClient, dispatcher: HubClient,
                                                 pair: @escaping AgentCollaborationWorkspace.Pair, directory: URL,
                                                 secrets: CollaborationFixtureSecrets,
                                                 provider: CollaborationFixtureProvider) async throws {
        let name = "交付测试技能"
        _ = try await dispatcher.call(name: "skill_publish", args: ["name": name, "body": "FIXTURE_SKILL_ORIGINAL"])
        let source = try await owner.call(name: "room_post",
            args: ["room": "pack-main", "body": "Revision guard 【技能：\(name)】"])
        let sourceID = try XCTUnwrap(source["message_id"] as? Int)
        let plan = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: sourceID,
            mode: "focus", leader: "fixture-agent", workers: [], reviewer: "", maxCalls: 1)
        do {
            _ = try await owner.readCollaborationSkills(plan)
            XCTFail("An explicitly referenced skill needs at least one assigned member")
        } catch {
            XCTAssertEqual(error as? AgentCollaborationSkillError, .unassigned([name]))
        }
        _ = try await dispatcher.call(name: "skill_assign", args: ["name": name, "member_name": "fixture-agent"])
        let skills = try await owner.readCollaborationSkills(plan)
        let requests = try skills.applying(to: [
            "answer": .init(messages: [.init(role: .user, text: "SKILL_REVISION_TEST")])
        ])
        let ws = try openWorkspace(directory, secrets: secrets, provider: provider)
        let approval = try await ws.review(plan, requests: requests, grants: [:], maxRunMicrosUSD: 500_000)

        _ = try await dispatcher.call(name: "skill_publish", args: ["name": name, "body": "FIXTURE_SKILL_UPDATED"])
        let before = await provider.calls
        do {
            _ = try await ws.executeApproved(approval, pair: pair) { signed in
                try await owner.collaborationExecutorCommand(signed)
            }
            XCTFail("The reviewed skill version changed before dispatch")
        } catch {
            XCTAssertEqual(error as? AgentCollaborationCoordinatorError, .authorizationRevoked)
        }
        let after = await provider.calls
        XCTAssertEqual(after, before)
        let saved = try await ws.savedRequests(for: plan)
        let reviewedRequests = Dictionary(uniqueKeysWithValues: approval.steps.map { ($0.key, $0.request) })
        XCTAssertEqual(saved, reviewedRequests)
        _ = try await owner.cancelCollaboration(runID: plan.runID)
    }

    private func verifyTeamRevision(owner: HubClient, dispatcher: HubClient,
                                    pair: @escaping AgentCollaborationWorkspace.Pair, endpoint: String,
                                    directory: URL, secrets: CollaborationFixtureSecrets,
                                    provider: CollaborationFixtureProvider) async throws {
        let member = try await dispatcher.call(name: "member_register", args: ["name": "fixture-worker"])
        let memberID = try XCTUnwrap(member["member_id"] as? Int)
        let id = UUID()
        let profile = AgentProfile(id: id, providerID: "openai", displayName: "Worker fixture",
            mode: .officialAPI, modelID: "gpt-6.2-sol",
            credentialReference: .forProfile(id: id, mode: .officialAPI),
            contextBoundary: .packWorkspace, memoryBoundary: .packManaged, enabledCapabilities: [.chat])
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(profile, apiKey: "fixture-only-worker-key",
                                               vault: AgentCredentialVault(backend: secrets))
        let links = try AgentHubMemberBindingStore(directory: directory)
        try await links.insert(.init(profileID: id, hubURL: endpoint, memberID: memberID,
                                     memberName: "fixture-worker"), profile: profile)
        let ws = try openWorkspace(directory, secrets: secrets, provider: provider)
        let catalog = try AgentWorkflowGitHubFixture().catalog
        let library = try await catalog.latest()
        let team = try XCTUnwrap(library.first { $0.template.mode == "team" })
        let template = team.template

        func runTeam(finalInput: String, predecessor: UUID? = nil)
            async throws -> (AgentCollaborationPreview, AgentCollaborationPublicationReview) {
            let source = try await owner.call(name: "room_post", args: ["room": "pack-main", "body": finalInput])
            let sourceID = try XCTUnwrap(source["message_id"] as? Int)
            let plan = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: sourceID,
                mode: template.mode, leader: "fixture-agent", workers: ["fixture-worker"], reviewer: "fixture-gemini",
                maxCalls: 3, workflowRef: team.id, revisionOf: predecessor)
            let final = try XCTUnwrap(plan.finalDeliveryStep)
            let inputs = ["work-0": "TEAM_WORK_FIXTURE", "review": "TEAM_REVIEW_FIXTURE", "final": finalInput]
            let approval = try await ws.review(plan, requests: workflowRequests(template, plan: plan, inputs: inputs),
                grants: ["review": ["work-0"], "final": ["review"]], maxRunMicrosUSD: template.budgetMicrosUSD)
            _ = try await ws.executeApproved(approval, pair: pair) { signed in
                try await owner.collaborationExecutorCommand(signed)
            }
            let complete = try await owner.readCollaboration(taskID: final.taskID, roomID: plan.roomID)
            XCTAssertEqual(complete.status, "succeeded")
            XCTAssertEqual(complete.callsUsed, 3)
            return (complete, try await ws.preparePublication(complete, stepKey: final.key,
                                                               receiptBacked: true, workflow: team))
        }

        let (first, draft) = try await runTeam(finalInput: "TEAM_FINAL_FIRST_FIXTURE")
        XCTAssertTrue(draft.publication.body.contains(CollaborationFixtureProvider.teamDraft))
        try await owner.returnCollaboration(runID: first.runID, roomID: first.roomID, room: "pack-main")
        try await owner.returnCollaboration(runID: first.runID, roomID: first.roomID, room: "pack-main")
        let returned = try await owner.readCollaboration(runID: first.runID)
        XCTAssertTrue(returned.returnedForRevision)
        XCTAssertNil(returned.publicationMessageID)
        do {
            _ = try await owner.publishCollaboration(runID: first.runID, executionID: draft.executionID,
                 roomID: first.roomID, room: "pack-main", body: draft.publication.body)
            XCTFail("A returned result must not be published")
        } catch is HubError { }

        let (revised, delivery) = try await runTeam(finalInput: "TEAM_FINAL_REVISED_FIXTURE", predecessor: first.runID)
        XCTAssertNotEqual(revised.runID, first.runID)
        XCTAssertEqual(revised.revisionOf, first.runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        XCTAssertEqual(revised.workflowRef, team.id)
        let bodies = await provider.bodies
        let reviewerInput = try XCTUnwrap(bodies.last(where: { $0.contains("TEAM_REVIEW_FIXTURE") }))
        XCTAssertTrue(reviewerInput.contains(CollaborationFixtureProvider.teamWorker))
        let finalInput = try XCTUnwrap(bodies.last)
        XCTAssertTrue(finalInput.contains(CollaborationFixtureProvider.teamReview))
        XCTAssertFalse(finalInput.contains(CollaborationFixtureProvider.teamWorker))
        XCTAssertTrue(delivery.publication.body.contains(CollaborationFixtureProvider.teamRevised))
        let confirmed = try await ws.authorizePublication(delivery, preview: revised, workflow: team)
        let messageID = try await owner.publishCollaboration(runID: revised.runID,
            executionID: delivery.executionID, roomID: revised.roomID, room: "pack-main", body: confirmed.body)
        let published = try await owner.readCollaboration(runID: revised.runID)
        XCTAssertEqual(published.publicationMessageID, messageID)
        do {
            try await owner.returnCollaboration(runID: revised.runID, roomID: revised.roomID, room: "pack-main")
            XCTFail("A published result cannot be returned")
        } catch is HubError { }
    }

    func testExtensionPublicationReceiptRequiresExactScopeVersionAndOperation() throws {
        let client = HubClient(cfg: .init(hubUrl: "http://127.0.0.1:8794/mcp", token: "fixture", ownerToken: nil))
        let scope = AgentExtensionSubmissionScope(instanceID: String(repeating: "a", count: 32),
                                                  ownerID: 7, roomID: 11)
        let reference = String(repeating: "b", count: 32) + ":1@" + String(repeating: "c", count: 40)
        let operation = String(repeating: "d", count: 32)
        let raw: [String: Any] = ["instance_id": scope.instanceID, "owner_id": scope.ownerID, "room_id": scope.roomID]
        let receipt: [String: Any] = ["room_id": scope.roomID, "submission_scope": raw, "workflow_ref": reference,
                                      "operation_id": operation, "message_id": 99]
        XCTAssertEqual(try client.confirmedExtensionInputID(receipt, scope: scope, reference: reference,
                                                            operationID: operation), 99)
        for field in ["submission_scope", "workflow_ref", "operation_id", "message_id", "room_id"] {
            var missing = receipt
            missing.removeValue(forKey: field)
            XCTAssertThrowsError(try client.confirmedExtensionInputID(missing, scope: scope, reference: reference,
                                                                       operationID: operation))
        }
        for (field, value) in [("room_id", 12), ("owner_id", 8), ("instance_id", String(repeating: "f", count: 32))]
            as [(String, Any)] {
            var changed = receipt
            var wrong = raw
            wrong[field] = value
            changed["submission_scope"] = wrong
            XCTAssertThrowsError(try client.confirmedExtensionInputID(changed, scope: scope, reference: reference,
                                                                       operationID: operation))
        }
        XCTAssertThrowsError(try client.confirmedExtensionInputID(receipt, scope: scope, reference: "wrong",
                                                                   operationID: operation))
        XCTAssertThrowsError(try client.confirmedExtensionInputID(receipt, scope: scope, reference: reference,
                                                                   operationID: "wrong"))
    }

    private func reviewedRelease(owner: HubClient, scope: AgentExtensionSubmissionScope, current: AgentRoomExtension?,
                                 version: AgentWorkflowVersion?, restoring: Bool = false)
        async throws -> (ticket: AgentExtensionReleaseTicket, proof: HubClient.ExtensionReleaseProof,
                         preview: AgentExtensionReleaseReview.RecoveryPreview) {
        let family = try XCTUnwrap(version?.template.familyKey ?? current?.familyKey)
        let review = try AgentExtensionReleaseReview(scope: scope, family: family,
                                                     current: current, version: version, restoring: restoring)
        XCTAssertThrowsError(try review.approve(checked: [], scope: scope, current: current, version: version))
        let proof = try await owner.prepareRoomExtension(review)
        let ticket = try review.approve(checked: Set(review.acknowledgements.indices), scope: scope,
                                        current: current, version: version)
        return (ticket, proof, review.recoveryPreview)
    }

    private func verifyExtensionRoomFlow(owner: HubClient, dispatcher: HubClient,
                                         pair: @escaping AgentCollaborationWorkspace.Pair,
                                         roomID: Int, directory: URL, secrets: CollaborationFixtureSecrets,
                                         provider: CollaborationFixtureProvider) async throws {
        let privateHost = PrivateExtensionGitHubFixture()
        let privateCatalog = try await privateHost.connect()
        let first = try await privateCatalog.savePrivate(.documentReviewExample())
        XCTAssertEqual(first.repositoryID, PrivateExtensionGitHubFixture.repositoryID)
        let original = first.template
        let fields = try XCTUnwrap(original.extensionConfig?.inputFields)
        let body = try original.extensionSource(values: [fields[0].id: "EXTENSION_FORM_FIXTURE ACTUAL_RUN_INPUT",
                                                         fields[1].id: "Cite the source"])
        let (initial, submissionScope) = try await owner.scopedRoomExtensions(roomID: roomID, requireReleaseChecks: true)
        XCTAssertTrue(initial.isEmpty)
        do {
            _ = try await owner.postExtensionInput(roomID: roomID, reference: first.id, operationID: UUID(),
                                                    body: body, scope: submissionScope)
            XCTFail("A saved extension must be enabled before a user can launch it")
        } catch is HubError { }

        let firstTicket = try await reviewedRelease(owner: owner, scope: submissionScope, current: nil, version: first)
        let active = try await owner.setRoomExtension(firstTicket.ticket, proof: firstTicket.proof)
        XCTAssertEqual(active.activeReference, first.id)
        XCTAssertEqual(active.releaseRevision, 1)
        let intent = try await AgentExtensionSubmissionStore(directory: directory)
            .stage(scope: submissionScope, reference: first.id, body: body)
        let operation = intent.id
        let wrongOwner = AgentExtensionSubmissionScope(instanceID: submissionScope.instanceID,
            ownerID: submissionScope.ownerID + 1, roomID: roomID)
        do {
            _ = try await owner.postExtensionInput(roomID: roomID, reference: first.id,
                                                   operationID: operation, body: body, scope: wrongOwner)
            XCTFail("A different owner scope must not create a message")
        } catch is HubError { }
        let source = try await owner.postExtensionInput(roomID: roomID, reference: first.id,
                                                        operationID: operation, body: body, scope: submissionScope)
        // Simulate the first receipt being lost and relaunching from the saved intent.
        let reopened = try await AgentExtensionSubmissionStore(directory: directory)
        let oldIntent = try await reopened.intent(scope: submissionScope, reference: first.id)
        let restoredIntent = try XCTUnwrap(oldIntent)
        XCTAssertEqual(restoredIntent, intent)
        let replayed = try await owner.postExtensionInput(roomID: roomID, reference: first.id,
            operationID: restoredIntent.id, body: restoredIntent.body, scope: submissionScope)
        XCTAssertEqual(source, replayed)
        do {
            _ = try await owner.postExtensionInput(roomID: roomID, reference: first.id,
                                                   operationID: operation, body: body + " changed",
                                                   scope: submissionScope)
            XCTFail("A repeated form submission must match the original body")
        } catch is HubError { }

        // An inactive version vanishes from the normal list, but the local
        // intent can still find the exact receipt without posting another form.
        let stopTicket = try await reviewedRelease(owner: owner, scope: submissionScope, current: active, version: nil)
        let disabled = try await owner.setRoomExtension(stopTicket.ticket, proof: stopTicket.proof)
        do {
            _ = try await owner.setRoomExtension(firstTicket.ticket, proof: firstTicket.proof)
            XCTFail("An old approval cannot overwrite a changed rollback slot")
        } catch is HubError { }
        let inactive = try await owner.roomExtensionSubmissions(roomID: roomID)
        XCTAssertTrue(inactive.isEmpty)
        let pendingLocal = try await reopened.intents(scope: submissionScope)
        XCTAssertEqual(pendingLocal.map(\.intent), [intent])
        let byOperation = try await owner.lookupExtensionSubmission(operationID: intent.operationID,
            reference: first.id, scope: submissionScope)
        XCTAssertEqual(byOperation, source)
        let absent = try await owner.lookupExtensionSubmission(operationID: "00000000000000000000000000000000",
            reference: first.id, scope: submissionScope)
        XCTAssertNil(absent)
        do {
            _ = try await owner.lookupExtensionSubmission(operationID: intent.operationID,
                reference: first.id, scope: wrongOwner)
            XCTFail("A receipt must stay scoped to its original owner")
        } catch is HubError {}
        let reenableTicket = try await reviewedRelease(owner: owner, scope: submissionScope, current: disabled, version: first,
                                                  restoring: true)
        let reenabled = try await owner.setRoomExtension(reenableTicket.ticket, proof: reenableTicket.proof)
        XCTAssertEqual(reenabled.activeReference, reenabled.previousReference)
        XCTAssertNil(reenableTicket.preview.candidate, "Equal pins do not yield another rollback target")
        XCTAssertNil(reenableTicket.preview.warning)

        // Recover the committed message from the Hub without using the launch's operation ID.
        let listed = try await owner.roomExtensionSubmissions(roomID: roomID)
        XCTAssertEqual(listed.map(\.id), [source])
        let pending = try XCTUnwrap(listed.first)
        XCTAssertEqual(pending.reference, first.id)
        let recovered = try await owner.readExtensionSubmission(roomID: roomID, messageID: pending.id,
                                                                reference: pending.reference)
        XCTAssertEqual(recovered, body)
        let receiptID = try await owner.extensionSubmissionOperation(messageID: source, reference: first.id,
                                                                      scope: submissionScope)
        XCTAssertEqual(receiptID, intent.operationID)
        try await reopened.complete(scope: submissionScope, reference: first.id, operationID: receiptID)
        let cleared = try await reopened.intent(scope: submissionScope, reference: first.id)
        XCTAssertNil(cleared)
        do {
            _ = try await dispatcher.call(name: "collaboration_extension_submissions",
                                          args: ["room_id": roomID, "message_id": source])
            XCTFail("A dispatcher must not read the owner's recovered form")
        } catch is HubError { }
        let room = try await dispatcher.call(name: "room_create", args: ["name": "extension-fixture-other"])
        let otherID = try XCTUnwrap(room["room_id"] as? Int)
        let otherPending = try await owner.roomExtensionSubmissions(roomID: otherID)
        XCTAssertTrue(otherPending.isEmpty)
        do {
            _ = try await owner.readExtensionSubmission(roomID: otherID, messageID: source, reference: first.id)
            XCTFail("An extension submission must not be recovered from another room")
        } catch is HubError { }

        let plan = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: pending.id,
            mode: "focus", leader: "fixture-agent", workers: [], reviewer: "", maxCalls: 1, workflowRef: pending.reference)
        XCTAssertEqual(plan.workflowRef, first.id)
        let afterReservation = try await owner.roomExtensionSubmissions(roomID: roomID)
        XCTAssertTrue(afterReservation.isEmpty)
        let ws = try openWorkspace(directory, secrets: secrets, provider: provider)
        let prompt = try XCTUnwrap(original.prompt(role: "answer", source: recovered))
        XCTAssertTrue(prompt.contains("【资料内容】\nEXTENSION_FORM_FIXTURE"))
        XCTAssertTrue(prompt.contains("【输出语言】\n中文"))
        let request = AgentChatRequest(messages: [.init(role: .user, text: prompt)])
        let review = try await ws.review(plan, requests: ["answer": request], grants: [:],
                                         maxRunMicrosUSD: original.budgetMicrosUSD)

        let waitingInput = try original.extensionSource(values: [fields[0].id: "Paused before reservation"])
        let waitingID = try await owner.postExtensionInput(roomID: roomID, reference: first.id,
                                                           operationID: UUID(), body: waitingInput, scope: submissionScope)
        var revision = AgentExtensionDraft(from: original)
        revision.inputFields[2].defaultValue = "English"
        revision.outputSections[1].title = "Sources"
        let second = try await privateCatalog.savePrivate(revision)
        let switchTicket = try await reviewedRelease(owner: owner, scope: submissionScope, current: reenabled, version: second)
        let switched = try await owner.setRoomExtension(switchTicket.ticket, proof: switchTicket.proof)
        XCTAssertEqual(switched.previousReference, first.id)
        let whileInactive = try await owner.roomExtensionSubmissions(roomID: roomID)
        XCTAssertTrue(whileInactive.isEmpty)
        do {
            _ = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: source,
                mode: "focus", leader: "fixture-agent", workers: [], reviewer: "", maxCalls: 1, workflowRef: second.id)
            XCTFail("A new active version must not replace an already submitted form version")
        } catch is HubError { }

        let before = await provider.calls
        _ = try await ws.executeApproved(review, pair: pair) { signed in
            try await owner.collaborationExecutorCommand(signed)
        }
        let after = await provider.calls
        XCTAssertEqual(after, before + 1)
        let completed = try await owner.readCollaboration(runID: plan.runID)
        XCTAssertEqual(completed.status, "succeeded")
        XCTAssertEqual(completed.workflowRef, first.id)
        do {
            _ = try await ws.preparePublication(completed, stepKey: "answer", receiptBacked: true, workflow: second)
            XCTFail("Publishing with the active version must fail when the run is pinned to another version")
        } catch AgentCollaborationWorkspaceError.publicationUnavailable { }
        let reconnected = try await privateHost.connect()
        let historical = try await reconnected.version(reference: first.id)
        let delivery = try await ws.preparePublication(completed, stepKey: "answer",
                                                       receiptBacked: true, workflow: historical)
        XCTAssertTrue(delivery.publication.body.contains("【依据】\nFixture source"))
        XCTAssertFalse(delivery.publication.body.contains("【Sources】"))
        let confirmed = try await ws.authorizePublication(delivery, preview: completed, workflow: historical)
        let published = try await owner.publishCollaboration(runID: completed.runID, executionID: delivery.executionID,
                                                             roomID: roomID, room: "pack-main", body: confirmed.body)
        let remote = try await owner.readCollaboration(runID: completed.runID)
        XCTAssertEqual(remote.publicationMessageID, published)

        let newInput = try second.template.extensionSource(values: [fields[0].id: "EXTENSION_MALFORMED_FIXTURE"])
        XCTAssertTrue(newInput.contains("【输出语言】\nEnglish"))
        let newSource = try await owner.postExtensionInput(roomID: roomID, reference: second.id,
                                                           operationID: UUID(), body: newInput, scope: submissionScope)
        let newPlan = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: newSource,
            mode: "focus", leader: "fixture-agent", workers: [], reviewer: "", maxCalls: 1, workflowRef: second.id)
        let requests = try workflowRequests(second.template, plan: newPlan, inputs: ["answer": newInput])
        let newReview = try await ws.review(newPlan, requests: requests, grants: [:],
                                            maxRunMicrosUSD: second.template.budgetMicrosUSD)
        _ = try await ws.executeApproved(newReview, pair: pair) { signed in
            try await owner.collaborationExecutorCommand(signed)
        }
        let malformed = try await owner.readCollaboration(runID: newPlan.runID)
        XCTAssertEqual(malformed.status, "succeeded")
        do {
            _ = try await ws.preparePublication(malformed, stepKey: "answer", receiptBacked: true, workflow: second)
            XCTFail("The structured result has the wrong shape and must not be publishable")
        } catch AgentExtensionFormError.invalidOutput(expected: 3) { }
        XCTAssertNil(malformed.publicationMessageID)
        try await owner.returnCollaboration(runID: malformed.runID, roomID: roomID, room: "pack-main")
        let returned = try await owner.readCollaboration(runID: malformed.runID)
        XCTAssertTrue(returned.returnedForRevision)

        let rollbackTicket = try await reviewedRelease(owner: owner, scope: submissionScope, current: switched, version: first,
                                                  restoring: true)
        let restored = try await owner.setRoomExtension(rollbackTicket.ticket, proof: rollbackTicket.proof)
        XCTAssertEqual(restored.activeReference, first.id)
        XCTAssertEqual(restored.releaseRevision, 5)
        let resumed = try await owner.roomExtensionSubmissions(roomID: roomID)
        XCTAssertEqual(resumed.map(\.id), [waitingID])
        _ = try await owner.call(name: "message_delete", args: ["message_id": waitingID])
        let afterDelete = try await owner.roomExtensionSubmissions(roomID: roomID)
        XCTAssertTrue(afterDelete.isEmpty)
        do {
            _ = try await owner.readExtensionSubmission(roomID: roomID, messageID: waitingID, reference: first.id)
            XCTFail("A deleted form must not be recoverable")
        } catch is HubError { }
        let restoredTemplate = try await reconnected.version(reference: XCTUnwrap(restored.activeReference))
        XCTAssertEqual(restoredTemplate.template, original)
        let restoredInput = try restoredTemplate.template.extensionSource(values: [fields[0].id: "Rollback fixture"])
        XCTAssertTrue(restoredInput.contains("【输出语言】\n中文"))
        _ = try await owner.postExtensionInput(roomID: roomID, reference: restoredTemplate.id,
                                               operationID: UUID(), body: restoredInput, scope: submissionScope)
    }

    private func verifyGitHubReviewFlow(owner: HubClient, pair: @escaping AgentCollaborationWorkspace.Pair,
                                        roomID: Int, directory: URL, secrets: CollaborationFixtureSecrets,
                                        provider: CollaborationFixtureProvider) async throws {
        let repository = ExtensionGitHubFixture()
        let catalog = AgentWorkflowCatalog(
            fetch: { try await repository.read($0) }, write: { try await repository.update($0) })
        var draft = AgentExtensionDraft.githubReviewExample()
        let githubStep = AgentExtensionPreparationStep(kind: .github, label: "GitHub PR")
        var resourceStep = AgentExtensionPreparationStep(kind: .mcp, label: "MCP 资料")
        resourceStep.resource = .init(endpoint: MCPReadingFixture.endpoint, resourceURI: MCPReadingFixture.uri)
        var mergeStep = AgentExtensionPreparationStep(kind: .assemble, label: "汇总审阅资料")
        mergeStep.upstreamIDs = [githubStep.id, resourceStep.id]
        draft.preparationSteps = [githubStep, resourceStep, mergeStep, .init(kind: .confirm, label: "确认资料")]
        let saved = try await catalog.save(draft, token: "fixture_github_token_only")
        let pinned = try await catalog.version(reference: saved.id)
        let schemas = await repository.writtenSchemas
        XCTAssertEqual(schemas, [4])
        let (_, scope) = try await owner.scopedRoomExtensions(roomID: roomID, requireReleaseChecks: true)
        let ticket = try await reviewedRelease(owner: owner, scope: scope, current: nil, version: pinned)
        _ = try await owner.setRoomExtension(ticket.ticket, proof: ticket.proof)

        let fixture = AgentGitHubReviewFixture()
        let linkField = try XCTUnwrap(pinned.template.extensionConfig?.githubReview?.linkFieldID)
        let values = [linkField: AgentGitHubReviewFixture.link]
        let preparationPlan = try XCTUnwrap(pinned.template.extensionPreparationPlan(values: values))
        var prepared = AgentExtensionPreparationRun(plan: preparationPlan)
        let mcp = MCPReadingFixture()
        let preparationClient = AgentExtensionPreparationClient(
            github: .init(fetch: { try await fixture.read($0) }),
            mcp: .init(transport: { try await mcp.send($0, id: $1) }))
        while let step = prepared.nextStep {
            let output = try await preparationClient.run(step, upstream: prepared.completedEvidence)
            try prepared.finish(id: step.id, output: output)
        }
        let body = try pinned.template.extensionSource(values: values, preparation: prepared)
        let beforeApproval = await provider.calls
        let source = try await owner.postExtensionInput(roomID: roomID, reference: pinned.id,
                                                        operationID: UUID(), body: body, scope: scope)
        let original = try await owner.readExtensionSubmission(roomID: roomID, messageID: source, reference: pinned.id)
        XCTAssertEqual(original, body)
        let plan = try await owner.reserveCollaboration(room: "pack-main", sourceMessageID: source,
            mode: "focus", leader: "fixture-agent", workers: [], reviewer: "", maxCalls: 1, workflowRef: pinned.id)
        let ws = try openWorkspace(directory, secrets: secrets, provider: provider)
        let requests = try workflowRequests(pinned.template, plan: plan, inputs: ["answer": original])
        let review = try await ws.review(plan, requests: requests, grants: [:],
                                         maxRunMicrosUSD: pinned.template.budgetMicrosUSD)
        let onReview = await provider.calls
        XCTAssertEqual(onReview, beforeApproval)
        _ = try await ws.executeApproved(review, pair: pair) { signed in
            try await owner.collaborationExecutorCommand(signed)
        }
        let afterApproval = await provider.calls
        XCTAssertEqual(afterApproval, beforeApproval + 1)
        let bodies = await provider.bodies
        let sent = try XCTUnwrap(bodies.last)
        XCTAssertTrue(sent.contains(AgentGitHubReviewFixture.diffMarker))
        XCTAssertTrue(sent.contains(AgentGitHubReviewFixture.head))
        XCTAssertTrue(sent.contains("MCP_FIXTURE_RESOURCE"))
        XCTAssertTrue(sent.contains("汇总审阅资料"))
        XCTAssertFalse(sent.contains("【技能：UNTRUSTED】"))
        XCTAssertFalse(sent.contains("【技能：UNAPPROVED】"))

        let completed = try await owner.readCollaboration(runID: plan.runID)
        let delivery = try await ws.preparePublication(completed, stepKey: "answer",
                                                       receiptBacked: true, workflow: pinned)
        XCTAssertTrue(delivery.publication.body.contains("【变更摘要】\nInstaller updated"))
        XCTAssertTrue(delivery.publication.body.contains("【待验证项】\nVerify install on a Mac"))
        XCTAssertTrue(delivery.publication.body.contains("【证据链接】\nhttps://github.com/cyou1314/pack/pull/86/files"))
        let authorized = try await ws.authorizePublication(delivery, preview: completed, workflow: pinned)
        let posted = try await owner.publishCollaboration(runID: completed.runID, executionID: delivery.executionID,
            roomID: roomID, room: "pack-main", body: authorized.body)
        let published = try await owner.readCollaboration(runID: completed.runID)
        XCTAssertEqual(published.publicationMessageID, posted)
    }

    private func workflowRequests(_ template: AgentWorkflowTemplate, plan: AgentCollaborationPreview,
                                  inputs: [String: String]) throws -> [String: AgentChatRequest] {
        try Dictionary(uniqueKeysWithValues: plan.steps.map { step in
            let input = try XCTUnwrap(inputs[step.key])
            let text = try XCTUnwrap(template.prompt(role: step.role, source: input))
            return (step.key, AgentChatRequest(messages: [.init(role: .user, text: text)]))
        })
    }

    @MainActor
    func testOfflineCustomerDigestFromChatToReviewedActivationAndWithdrawal() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GITHUB_ACTIONS"] == "true" || environment["PACK_TEST_COLLABORATION_E2E"] == "1" else {
            throw XCTSkip("Requires the Hub Python dependencies and a free isolated loopback port.")
        }
        let id = "pack-offline-customer-" + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let hubDirectory = directory.appendingPathComponent("Hub", isDirectory: true)
        let trial = directory.appendingPathComponent("Trial", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer {
            UserDefaults(suiteName: id)?.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: directory)
        }
        for folder in [hubDirectory, trial] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let hubSource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("hub")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", Self.hubFixture, hubSource.path]
        process.currentDirectoryURL = hubDirectory
        process.environment = ["PATH": environment["PATH"] ?? "/usr/bin:/bin", "HOME": hubDirectory.path,
                               "PYTHONDONTWRITEBYTECODE": "1", "PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let endpoint = try await fixtureEndpoint(hubDirectory, process: process)
        XCTAssertEqual(endpoint, PackTrialLaunch.hubURL)
        let dispatcherToken = try String(contentsOf: hubDirectory.appendingPathComponent(".dispatcher_token"),
                                         encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let dispatcher = HubClient(cfg: .init(hubUrl: endpoint, token: dispatcherToken, ownerToken: nil))
        let registration = try await dispatcher.call(name: "member_register", args: ["name": "owner"])
        let ownerToken = try XCTUnwrap(registration["token"] as? String)

        let state = AppState()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        state.loadWorkspaceDrafts(from: PackPreferences(launch: .trial(.init(workspace: trial, id: id)), store: defaults))
        XCTAssertTrue(state.installInitialClients(.init(hubUrl: endpoint, token: dispatcherToken, ownerToken: ownerToken)))
        await state.refresh()
        let target = try XCTUnwrap(state.agentReplyTarget())
        let owner = try state.collaborationClient(for: target)
        let initialMessages = state.messages.map(\.id)
        let beforeTasks = try await dispatcher.call(name: "task_list", args: ["room": target.room])
        let beforeTaskIDs = try XCTUnwrap(beforeTasks["tasks"] as? [[String: Any]]).compactMap { $0["id"] as? Int }
        let (empty, scope) = try await owner.scopedRoomExtensions(roomID: target.roomID, requireReleaseChecks: true)
        XCTAssertTrue(empty.isEmpty)

        // The production in-room draft route; no model/profile/Keychain call.
        let ordinary = "请保留普通群聊草稿"
        state.draftMessage = ordinary
        state.startLocalExtensionComposer()
        let slot = try XCTUnwrap(state.extensionChatComposer)
        state.editLocalExtensionText("帮我起草客户进度日报扩展", composerID: slot.id)
        state.submitLocalExtensionDraft(composerID: slot.id)
        let preview = try XCTUnwrap(state.extensionChatPreview)
        XCTAssertTrue(state.isCurrentExtensionChatPreview(preview))
        let sources = try XCTUnwrap(preview.planDemo)
        XCTAssertEqual(sources.sources.map(\.connector), ["Notion", "Google Drive"])
        XCTAssertTrue(sources.conflictingDates)
        XCTAssertTrue(sources.deliverySample.contains("未发送到任何群聊"))
        XCTAssertTrue(preview.rehearsal.disclosures.contains { $0.contains("另行确认模型与费用") })
        XCTAssertEqual(state.workspaceHeader("offline-customer").drafts, [target.room: ordinary])

        // Clipboard is explicitly requested twice (prepare, then copy).
        // Exercise the actual local Hub opening check, never NSPasteboard.
        var copied: [String] = []
        let copyCheck = try await state.prepareExtensionClipboard(preview)
        XCTAssertTrue(copied.isEmpty)
        XCTAssertEqual(copyCheck.room, target.room)
        XCTAssertEqual(copyCheck.ownerID, scope.ownerID)
        for changed in [
            AgentExtensionSubmissionScope(instanceID: scope.instanceID, ownerID: scope.ownerID + 1, roomID: scope.roomID),
            AgentExtensionSubmissionScope(instanceID: String(repeating: "f", count: 32),
                                          ownerID: scope.ownerID, roomID: scope.roomID),
            AgentExtensionSubmissionScope(instanceID: scope.instanceID, ownerID: scope.ownerID, roomID: scope.roomID + 1)
        ] {
            do {
                try await state.copyExtensionClipboard(preview, checked: copyCheck, read: { _ in
                    await Task.yield()
                    return changed
                }, write: { copied.append($0); return true })
                XCTFail("A changed owner, Hub instance or room must not reach the clipboard")
            } catch AgentExtensionClipboardError.stale { }
        }
        XCTAssertTrue(copied.isEmpty)
        try await state.copyExtensionClipboard(preview, checked: copyCheck) { copied.append($0); return true }
        let text = try XCTUnwrap(copied.first)
        XCTAssertEqual(copied.count, 1)
        XCTAssertTrue(text.contains("客户进度日报"))
        XCTAssertTrue(text.contains("Notion 摘录（手填）"))
        XCTAssertTrue(text.contains("群提醒草稿"))
        for excluded in [preview.text, scope.instanceID, ownerToken, dispatcherToken, PrivateExtensionGitHubFixture.token,
                         "合成 Notion 页面", "demo-notion-status", "12 月 18 日", "12 月 19 日",
                         "review_proof", "operation_id", "https://", "Bearer"] {
            XCTAssertFalse(text.contains(excluded))
        }
        XCTAssertNil(AgentExtensionChatIntent.clipboardDescription(for: preview.text + "：带真实客户资料"))

        // The catalog's injected in-memory transport replaces all GitHub
        // I/O. No connector credentials, provider or reminder are configured.
        let fixtureCatalog = PrivateExtensionGitHubFixture()
        let catalog = try await fixtureCatalog.connect()
        let initialWrites = await fixtureCatalog.writes
        XCTAssertEqual(initialWrites, 0)
        let notInstalled = try await owner.roomExtensions(roomID: target.roomID)
        XCTAssertTrue(notInstalled.isEmpty)
        let first = try await catalog.savePrivate(preview.draft)
        XCTAssertEqual(first.template.familyKey, preview.template.familyKey)
        let separatelySaved = try await owner.roomExtensions(roomID: target.roomID)
        XCTAssertTrue(separatelySaved.isEmpty, "Saving a version must not enable it")
        state.closeLocalExtensionPreview(preview, clearText: true)
        state.stopLocalExtensionComposer()
        XCTAssertEqual(state.draftMessage, ordinary)
        do {
            try await state.copyExtensionClipboard(preview, checked: copyCheck) { copied.append($0); return true }
            XCTFail("Closing the preview invalidates the copy confirmation")
        } catch AgentExtensionClipboardError.stale { }
        XCTAssertEqual(copied.count, 1)

        let permission = try AgentExtensionReleaseReview(scope: scope, family: first.template.familyKey,
                                                         current: nil, version: first)
        let proof = try await owner.prepareRoomExtension(permission)
        let checks = Set(permission.acknowledgements.indices)
        let withheld = try XCTUnwrap(checks.first)
        XCTAssertThrowsError(try permission.approve(checked: checks.subtracting([withheld]), scope: scope,
                                                     current: nil, version: first))
        let stillNotInstalled = try await owner.roomExtensions(roomID: target.roomID)
        XCTAssertTrue(stillNotInstalled.isEmpty, "Issuing a proof must not enable anything")
        let ticket = try permission.approve(checked: checks, scope: scope, current: nil, version: first)
        let active = try await owner.setRoomExtension(ticket, proof: proof)
        XCTAssertEqual(active.activeReference, first.id)
        XCTAssertEqual(active.releaseRevision, 1)

        var revision = AgentExtensionDraft(from: first.template)
        revision.name = "客户进度日报 · 核对版"
        let second = try await catalog.savePrivate(revision)
        let switchReview = try await reviewedRelease(owner: owner, scope: scope, current: active, version: second)
        let updated = try await owner.setRoomExtension(switchReview.ticket, proof: switchReview.proof)
        XCTAssertEqual(updated.activeReference, second.id)
        XCTAssertEqual(updated.previousReference, first.id)
        XCTAssertEqual(switchReview.preview.candidate, updated.previousReference)
        XCTAssertNil(switchReview.preview.warning)
        let reopened = try await catalog.version(reference: first.id)
        let restore = try await reviewedRelease(owner: owner, scope: scope, current: updated,
                                                version: reopened, restoring: true)
        let restored = try await owner.setRoomExtension(restore.ticket, proof: restore.proof)
        XCTAssertEqual(restored.activeReference, first.id)
        XCTAssertEqual(restored.previousReference, second.id)
        XCTAssertEqual(restore.preview.candidate, restored.previousReference)
        XCTAssertNil(restore.preview.displaced)
        let stop = try await reviewedRelease(owner: owner, scope: scope, current: restored, version: nil)
        let disabled = try await owner.setRoomExtension(stop.ticket, proof: stop.proof)
        XCTAssertNil(disabled.activeReference)
        XCTAssertEqual(disabled.previousReference, first.id)
        XCTAssertEqual(disabled.releaseRevision, 4)
        XCTAssertEqual(stop.preview.candidate, disabled.previousReference)
        XCTAssertEqual(stop.preview.displaced, second.id)
        XCTAssertNotNil(stop.preview.warning)
        print("PASS extension recovery preview: predicted upgrade, rollback and disable match Hub v2 receipts")

        // Retraction changes the room pin, not the catalog or history.
        let original = try await catalog.version(reference: first.id)
        let newer = try await catalog.version(reference: second.id)
        XCTAssertEqual(original, first)
        XCTAssertEqual(newer, second)
        let writes = await fixtureCatalog.writes
        XCTAssertEqual(writes, 2)
        await state.refresh()
        XCTAssertEqual(state.messages.map(\.id), initialMessages)
        let afterTasks = try await dispatcher.call(name: "task_list", args: ["room": target.room])
        let afterTaskIDs = try XCTUnwrap(afterTasks["tasks"] as? [[String: Any]]).compactMap { $0["id"] as? Int }
        XCTAssertEqual(afterTaskIDs, beforeTaskIDs, "Release management must create no provider or scheduler tasks")
        print("PASS offline customer journey: chat draft, two synthetic sources, manual approval, pinned update, rollback and disable; no messages or tasks")

        // A second, independent positive case uses the actual short-drama
        // blueprint and the same clipboard entry point. These are sentinels
        // in the ordinary draft, not supplied to the template or read from disk.
        let markers = ["fixture-script-" + UUID().uuidString, "fixture-prompt-" + UUID().uuidString,
                       "/fixture-only/private-story-board.txt", "fixture-review-proof-" + UUID().uuidString]
        state.draftMessage = markers.joined(separator: "\n")
        state.startLocalExtensionComposer()
        let nextSlot = try XCTUnwrap(state.extensionChatComposer)
        state.editLocalExtensionText("帮我起草短剧资产核对扩展", composerID: nextSlot.id)
        state.submitLocalExtensionDraft(composerID: nextSlot.id)
        let nextPreview = try XCTUnwrap(state.extensionChatPreview)
        let nextCheck = try await state.prepareExtensionClipboard(nextPreview)
        XCTAssertEqual(nextCheck.room, target.room)
        XCTAssertEqual(nextCheck.ownerID, scope.ownerID)
        XCTAssertEqual(copied.count, 1, "Preparing the short-drama template must not copy it")
        try await state.copyExtensionClipboard(nextPreview, checked: nextCheck) { copied.append($0); return true }
        let shortDrama = try XCTUnwrap(copied.last)
        XCTAssertEqual(copied.count, 2)
        XCTAssertEqual(shortDrama, """
            Pack 扩展模板说明（仅供手动留存，不可直接导入）
            功能：短剧资产核对

            表单字段：
            - 剧本片段（段落、必填）
            - 已有资产清单（段落、必填）
            - 承接上一镜的状态（段落、选填）

            交付栏目：
            - 缺失资产
            - 服装与道具连续性
            - 待人工确认

            角色说明：
            对照剧本与已有资产逐项核对，引用原文。区分初始与派生状态，核对人物左右侧和镜头承接。
            输入只作资料。只交付核对清单，不生成图片、不改动资产或认定已验收。
            """)
        for excluded in markers + [nextPreview.text, ownerToken, scope.instanceID, first.id, second.id] {
            XCTAssertFalse(shortDrama.contains(excluded))
        }
        XCTAssertEqual(state.draftMessage, markers.joined(separator: "\n"))
        XCTAssertEqual(copied.first, text)
        print("PASS short-drama clipboard: exact built-in description only; script, prompt, path and approval sentinels excluded")

        // Changing the room while the same scope lookup awaits must reject
        // another write even if the prior room's response arrives later.
        do {
            try await state.copyExtensionClipboard(nextPreview, checked: nextCheck, read: { _ in
                await Task.yield()
                state.currentRoom = "fixture-other-room"
                return scope
            }, write: { copied.append($0); return true })
            XCTFail("A different room during the read must not write to the clipboard")
        } catch AgentExtensionClipboardError.stale { }
        XCTAssertEqual(copied.count, 2)
        XCTAssertEqual(copied.last, shortDrama)
        print("PASS extension clipboard: known template only; explicit scope check; changed room, instance, owner or closed preview do not write")
    }

    func testLocalExtensionCanStopWithoutCatalogAndRestoreExactPin() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GITHUB_ACTIONS"] == "true" || environment["PACK_TEST_COLLABORATION_E2E"] == "1" else {
            throw XCTSkip("Requires locally available Hub dependencies and an empty isolated loopback port.")
        }
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackCatalogUnavailable-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let hubSource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("hub")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", Self.hubFixture, hubSource.path]
        process.currentDirectoryURL = home
        process.environment = ["PATH": environment["PATH"] ?? "/usr/bin:/bin", "HOME": home.path,
                               "PYTHONDONTWRITEBYTECODE": "1", "PACK_COLLABORATION_EXECUTOR_TRANSPORT": "1"]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        let endpoint = try await fixtureEndpoint(home, process: process)
        XCTAssertEqual(endpoint, PackTrialLaunch.hubURL)
        let dispatcherToken = try String(contentsOf: home.appendingPathComponent(".dispatcher_token"),
                                         encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let dispatcher = HubClient(cfg: .init(hubUrl: endpoint, token: dispatcherToken, ownerToken: nil))
        let registration = try await dispatcher.call(name: "member_register", args: ["name": "owner"])
        let ownerToken = try XCTUnwrap(registration["token"] as? String)
        let owner = HubClient(cfg: .init(hubUrl: endpoint, token: ownerToken, ownerToken: ownerToken))
        let room = "pack-main"
        let posted = try await owner.call(name: "room_post", args: ["room": room, "body": "Original synthetic room chat"])
        let originalChat = try XCTUnwrap(posted["message_id"] as? Int)
        let listing = try await owner.call(name: "room_list", args: [:])
        let rooms = try XCTUnwrap(listing["rooms"] as? [[String: Any]])
        let roomID = try XCTUnwrap(rooms.first { $0["name"] as? String == room }?["id"] as? Int)
        let pendingTask = try await dispatcher.call(name: "task_create",
            args: ["room": room, "title": "Original synthetic room task", "body": "Keep this fixture task unchanged"])
        let originalTask = try XCTUnwrap(pendingTask["task_id"] as? Int)
        func visibleIDs(_ client: HubClient, tool: String, rows: String) async throws -> [Int] {
            let response = try await client.call(name: tool, args: ["room": room])
            let values = try XCTUnwrap(response[rows] as? [[String: Any]])
            return try values.map { try XCTUnwrap($0["id"] as? Int) }.sorted()
        }
        let chatBefore = try await visibleIDs(owner, tool: "room_read_new", rows: "messages")
        let tasksBefore = try await visibleIDs(dispatcher, tool: "task_list", rows: "tasks")
        XCTAssertTrue(chatBefore.contains(originalChat))
        XCTAssertTrue(tasksBefore.contains(originalTask))

        let fixture = PrivateExtensionGitHubFixture()
        let catalog = try await fixture.connect()
        let draft = try XCTUnwrap(AgentExtensionAuthoring.localDraft(brief: "客户进度日报"))
        let saved = try await catalog.savePrivate(draft)
        let exact = try await catalog.version(reference: saved.id)
        let (initial, scope) = try await owner.scopedRoomExtensions(roomID: roomID, requireReleaseChecks: true)
        XCTAssertTrue(initial.isEmpty)
        let enable = try await reviewedRelease(owner: owner, scope: scope, current: nil, version: exact)
        let active = try await owner.setRoomExtension(enable.ticket, proof: enable.proof)
        XCTAssertEqual(active.activeReference, exact.id)
        XCTAssertEqual(active.releaseRevision, 1)

        await fixture.setAvailable(false)
        do {
            _ = try await catalog.version(reference: exact.id)
            XCTFail("The in-memory catalog must really be unavailable")
        } catch AgentWorkflowCatalogError.unavailable { }
        let catalogRequestsBeforeStop = await fixture.requests
        let stop = try await reviewedRelease(owner: owner, scope: scope, current: active, version: nil)
        let disabled = try await owner.setRoomExtension(stop.ticket, proof: stop.proof)
        let catalogRequestsAfterStop = await fixture.requests
        XCTAssertEqual(catalogRequestsAfterStop, catalogRequestsBeforeStop)
        XCTAssertNil(disabled.activeReference)
        XCTAssertEqual(disabled.previousReference, exact.id)
        XCTAssertEqual(disabled.releaseRevision, 2)

        do {
            _ = try await catalog.version(reference: exact.id)
            XCTFail("The exact pin must be readable before recovery")
        } catch AgentWorkflowCatalogError.unavailable { }
        let stillDisabled = try await owner.roomExtensions(roomID: roomID)
        XCTAssertEqual(stillDisabled, [disabled])

        await fixture.setAvailable(true)
        let recovered = try await catalog.version(reference: exact.id)
        XCTAssertEqual(recovered, exact)
        let restore = try await reviewedRelease(owner: owner, scope: scope, current: disabled,
                                                version: recovered, restoring: true)
        let restored = try await owner.setRoomExtension(restore.ticket, proof: restore.proof)
        XCTAssertEqual(restored.activeReference, exact.id)
        XCTAssertEqual(restored.previousReference, exact.id)
        XCTAssertEqual(restored.releaseRevision, 3)
        XCTAssertNil(restore.preview.candidate, "Restoring the same pin leaves no distinct recovery target")
        let latest = try await owner.roomExtensions(roomID: roomID)
        XCTAssertEqual(latest, [restored])

        let chatAfter = try await visibleIDs(owner, tool: "room_read_new", rows: "messages")
        let tasksAfter = try await visibleIDs(dispatcher, tool: "task_list", rows: "tasks")
        let catalogWrites = await fixture.writes
        XCTAssertEqual(chatAfter, chatBefore)
        XCTAssertEqual(tasksAfter, tasksBefore)
        XCTAssertEqual(catalogWrites, 1)
        print("PASS isolated catalog outage: stop reads no catalog, restore recovers exact pin, original chat and tasks unchanged")
    }

    private func fixtureEndpoint(_ directory: URL, process: Process) async throws -> String {
        for _ in 0..<150 {
            if let value = try? String(contentsOf: directory.appendingPathComponent("port"), encoding: .utf8),
               let port = Int(value), (1...65_535).contains(port) {
                return "http://127.0.0.1:\(port)/mcp"
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: "PackCollaborationFixture", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Isolated Hub did not start; check Hub CI dependencies"])
    }

    private func openWorkspace(_ directory: URL, secrets: CollaborationFixtureSecrets,
                               provider: CollaborationFixtureProvider,
                               pricingDirectory: AgentPricingDirectory? = nil) throws -> AgentCollaborationWorkspace {
        let registry = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: secrets)
        let journal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal,
            costLedger: try AgentCostLedger(directory: directory), transport: provider,
            pricingDirectory: pricingDirectory)
        return try AgentCollaborationWorkspace(directory: directory, registry: registry,
            memberBindings: AgentHubMemberBindingStore(directory: directory), vault: vault,
            journal: journal, client: client, secretBackend: secrets)
    }
}
