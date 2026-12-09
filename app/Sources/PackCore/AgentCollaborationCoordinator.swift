import Foundation

package enum AgentCollaborationCoordinatorError: Error, Equatable {
    case approvalMissingOrChanged
    case identityMismatch
    case bindingRejected
    case claimRejected
    case authorizationRevoked
    case completionNotAccepted
    case journalConflict
}

/// Internal, explicitly invoked coordinator. Its caller must supply the exact
/// owner-reviewed base requests and a dedicated authenticated owner transport.
/// It has no room publication method and never regenerates a lost request.
struct AgentCollaborationCoordinator: Sendable {
    typealias Transport = @Sendable (AgentSignedExecutorCommand) async throws -> AgentExecutorCommandReply

    private let store: AgentCollaborationBindingStore
    private let journal: AgentExecutionJournal
    private let client: AgentProviderClient
    private let authenticator: AgentExecutorAuthenticator
    private let transport: Transport

    init(store: AgentCollaborationBindingStore, journal: AgentExecutionJournal,
         client: AgentProviderClient, authenticator: AgentExecutorAuthenticator,
         transport: @escaping Transport) {
        self.store = store
        self.journal = journal
        self.client = client
        self.authenticator = authenticator
        self.transport = transport
    }

    /// Explicit start/resume only. The original requests must be supplied
    /// locally and match the persisted approval fingerprints. No automatic
    /// background recovery or publication is performed.
    func run(hubURL: String, runID: UUID,
             requests: [String: AgentChatRequest]) async throws -> [UUID: AgentChatResponse] {
        let binding = try await store.acquireRun(hubURL: hubURL, runID: runID)
        do {
            let result = try await runOwned(binding, requests: requests)
            await store.releaseRun(hubURL: hubURL, runID: runID)
            return result
        } catch {
            await store.releaseRun(hubURL: hubURL, runID: runID)
            throw error
        }
    }

    private func runOwned(_ binding: AgentLocalCollaborationBinding,
                          requests: [String: AgentChatRequest]) async throws -> [UUID: AgentChatResponse] {
        try Task.checkCancellation()
        guard binding.plan.deadline > Date() else {
            throw AgentLocalDispatchError.deadlineExceeded
        }
        let ids = Dictionary(uniqueKeysWithValues: binding.steps.map { ($0.key, $0.executionID) })
        guard Set(requests.keys) == Set(ids.keys) else {
            throw AgentCollaborationCoordinatorError.approvalMissingOrChanged
        }
        var steps: [AgentLocalDispatchStep] = []
        for step in binding.steps {
            guard let request = requests[step.key], let approval = step.requestApproval,
                  try approval.matches(request, profileID: step.profileID,
                                       providerID: approval.providerID, modelID: approval.modelID),
                  let source = binding.plan.steps.first(where: { $0.key == step.key }) else {
                throw AgentCollaborationCoordinatorError.approvalMissingOrChanged
            }
            steps.append(.init(executionID: step.executionID, profileID: step.profileID,
                               request: request,
                               dependencies: Set(source.after.compactMap { ids[$0] }),
                               allowedDependencyOutputs: Set(step.allowedDependencyOutputs.compactMap { ids[$0] })))
        }
        // Idempotent metadata bind. No provider or prompt data crosses this RPC.
        let bound = try await command(.bind(runID: binding.plan.runID, executionIDs: ids), binding)
        guard bound.accepted else { throw AgentCollaborationCoordinatorError.bindingRejected }

        let dispatcher = AgentLocalDispatcher { request, profileID, executionID, scopeID, ceiling in
            guard let step = binding.steps.first(where: {
                $0.executionID == executionID && $0.profileID == profileID
            }), scopeID == binding.budgetScopeID, ceiling == binding.maxRunMicrosUSD else {
                throw AgentCollaborationCoordinatorError.identityMismatch
            }
            return try await executeStep(request, step: step, binding: binding)
        }
        return try await dispatcher.run(.init(
            scopeID: binding.budgetScopeID, maxRunMicrosUSD: binding.maxRunMicrosUSD,
            maxParallel: 3, deadline: binding.plan.deadline, steps: steps))
    }

    private func executeStep(_ request: AgentChatRequest, step: AgentLocalCollaborationStepBinding,
                             binding: AgentLocalCollaborationBinding) async throws -> AgentChatResponse {
        try Task.checkCancellation()
        guard let approval = step.requestApproval,
              let current = try await store.binding(hubURL: binding.plan.hubURL, runID: binding.plan.runID),
              let saved = current.steps.first(where: { $0.executionID == step.executionID }) else {
            throw AgentCollaborationCoordinatorError.approvalMissingOrChanged
        }
        let runID = binding.plan.runID
        let executionID = step.executionID
        let fingerprint = try AgentProviderClient.requestFingerprint(
            request, providerID: approval.providerID, modelID: approval.modelID)
        let previous = await journal.record(executionID)
        if let previous {
            guard previous.profileID == step.profileID,
                  previous.budgetScopeID == binding.budgetScopeID,
                  previous.providerID == approval.providerID,
                  previous.modelID == approval.modelID,
                  previous.requestFingerprint == fingerprint,
                  saved.fence != nil else {
                throw AgentCollaborationCoordinatorError.journalConflict
            }
        }

        let fence: String
        if let persisted = saved.fence {
            fence = persisted
        } else {
            let claimed = try await command(.claim(runID: runID, stepKey: step.key,
                                                   executionID: executionID), binding)
            let receipt: AgentExecutorCommandReply
            if claimed.accepted {
                receipt = claimed
            } else {
                // Explicit resume may find a claim committed before its reply
                // was saved. The Hub returns the original fence only if no
                // provider dispatch has been authorized.
                receipt = try await command(.recoverClaim(runID: runID, stepKey: step.key,
                                                          executionID: executionID), binding)
            }
            guard receipt.accepted, let value = receipt.fence,
                  AgentExecutorCommand.validFence(value) else {
                throw AgentCollaborationCoordinatorError.claimRejected
            }
            try await store.recordClaim(hubURL: binding.plan.hubURL, runID: runID,
                                        stepKey: step.key, executionID: executionID, fence: value)
            fence = value
        }

        let response: AgentChatResponse
        if let previous, previous.state == .completed, let stored = previous.response {
            // Recovery of a committed local result: resend only the metadata
            // receipt, never the provider request, even after pricing changes.
            response = .init(providerID: stored.providerID, modelID: stored.modelID,
                             text: stored.text,
                             usage: .init(inputTokens: stored.inputTokens, outputTokens: stored.outputTokens),
                             requestID: stored.requestID, reportedModelID: stored.reportedModelID)
        } else {
            do {
                response = try await client.sendApproved(
                    request, profileID: step.profileID, executionID: executionID,
                    budgetScopeID: binding.budgetScopeID,
                    runBudgetLimitMicrosUSD: binding.maxRunMicrosUSD,
                    approvedTarget: approval) {
                        let checked = try await command(.revalidate(
                            runID: runID, stepKey: step.key,
                            executionID: executionID, fence: fence,
                            skillDigest: request.collaborationSkillDigest), binding)
                        guard checked.accepted, binding.plan.deadline > Date() else {
                            throw AgentCollaborationCoordinatorError.authorizationRevoked
                        }
                    }
            } catch {
                // Terminal journal failures cannot be retried. Prepared state
                // may be explicitly resumed after local credentials/permission
                // are fixed; never send a speculative failure receipt.
                if !Task.isCancelled, let record = await journal.record(executionID),
                   [.outcomeUnknown, .rejected, .cancelledBeforeDispatch].contains(record.state) {
                    _ = try? await command(.finish(runID: runID, stepKey: step.key,
                                                   executionID: executionID, fence: fence,
                                                   succeeded: false), binding)
                }
                throw error
            }
        }
        try Task.checkCancellation()
        let finished = try await command(.finish(runID: runID, stepKey: step.key,
                                                executionID: executionID, fence: fence,
                                                succeeded: true), binding)
        guard finished.accepted, finished.stepStatus == "succeeded" else {
            throw AgentCollaborationCoordinatorError.completionNotAccepted
        }
        // Only an authoritative successful step can unlock dependent calls.
        return response
    }

    private func command(_ command: AgentExecutorCommand,
                         _ binding: AgentLocalCollaborationBinding) async throws -> AgentExecutorCommandReply {
        try Task.checkCancellation()
        let signed = try await authenticator.sign(command, ownerID: binding.plan.ownerID)
        guard signed.hubURL == binding.plan.hubURL,
              signed.executorID == AgentLocalCollaborationBinding.wireID(binding.executorID) else {
            throw AgentCollaborationCoordinatorError.identityMismatch
        }
        return try await transport(signed)
    }
}
