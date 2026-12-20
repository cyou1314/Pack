import Foundation

/// Presentation-facing, metadata-only projection. Fences, device keys and
/// provider credentials deliberately stay inside PackCore.
package struct AgentCollaborationPreview: Equatable, Sendable {
    package struct Step: Codable, Equatable, Identifiable, Sendable {
        package let key: String
        package let taskID: Int
        package let memberID: Int
        package let role: String
        package let after: [String]
        package let status: String
        package var id: String { key }
        enum CodingKeys: String, CodingKey {
            case key, taskID = "task_id", memberID = "member_id", role, after, status
        }
    }

    private struct Wire: Decodable {
        let id: String
        let roomID: Int
        let sourceMessageID: Int
        let ownerID: Int
        let maxCalls: Int
        let callsUsed: Int
        let deadline: Double
        let status: String
        let mode: String
        let publicationMessageID: Int?
        let workflowRef: String?
        let returnedForRevision: Bool?
        let revisionOf: String?
        let steps: [Step]
        enum CodingKeys: String, CodingKey {
            case id, roomID = "room_id", sourceMessageID = "source_message_id"
            case ownerID = "owner_id", maxCalls = "max_calls", callsUsed = "calls_used"
            case deadline, status, mode, steps
            case publicationMessageID = "publication_message_id"
            case workflowRef = "workflow_ref"
            case returnedForRevision = "returned_for_revision"
            case revisionOf = "revision_of"
        }
    }

    package let hubURL: String
    package let runID: UUID
    package let roomID: Int
    package let sourceMessageID: Int
    package let ownerID: Int
    package let maxCalls: Int
    package let callsUsed: Int
    package let deadline: Date
    package let status: String
    package let mode: String
    package let publicationMessageID: Int?
    package let workflowRef: String?
    package let returnedForRevision: Bool
    package let revisionOf: String?
    package let steps: [Step]

    package init(hubURL: String, data: Data) throws {
        let wire = try JSONDecoder().decode(Wire.self, from: data)
        let raw = wire.id
        guard raw.utf8.count == 32, raw.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) else { throw AgentCollaborationWorkspaceError.invalidPreview }
        let parts = [8, 4, 4, 4, 12]
        var cursor = raw.startIndex
        let formatted = parts.map { length -> String in
            let end = raw.index(cursor, offsetBy: length)
            defer { cursor = end }
            return String(raw[cursor..<end])
        }.joined(separator: "-")
        guard let uuid = UUID(uuidString: formatted),
              wire.deadline.isFinite, (1...8).contains(wire.maxCalls),
              (0...wire.maxCalls).contains(wire.callsUsed),
              ["active", "succeeded", "failed", "cancelled", "expired"].contains(wire.status),
              ["focus", "compare", "team"].contains(wire.mode),
              wire.steps.allSatisfy({
                  ["pending", "running", "succeeded", "failed", "cancelled"].contains($0.status)
              }) else { throw AgentCollaborationWorkspaceError.invalidPreview }
        self.hubURL = try AgentHubMemberBindingStore.canonicalHubURL(hubURL)
        runID = uuid
        roomID = wire.roomID
        sourceMessageID = wire.sourceMessageID
        ownerID = wire.ownerID
        maxCalls = wire.maxCalls
        callsUsed = wire.callsUsed
        deadline = Date(timeIntervalSince1970: wire.deadline)
        status = wire.status
        mode = wire.mode
        publicationMessageID = wire.publicationMessageID
        guard wire.workflowRef.map(AgentWorkflowVersion.validReference) ?? true else {
            throw AgentCollaborationWorkspaceError.invalidPreview
        }
        workflowRef = wire.workflowRef
        returnedForRevision = wire.returnedForRevision ?? false
        revisionOf = wire.revisionOf
        steps = wire.steps.sorted { $0.key < $1.key }
        guard steps.allSatisfy({ Set($0.after).count == $0.after.count }) else {
            throw AgentCollaborationWorkspaceError.invalidPreview
        }
        try AgentCollaborationBindingStore.validatePlan(plan)
    }

    package var finalDeliveryStep: Step? {
        steps.first { $0.role == "answer" || $0.role == "synthesis" }
    }

    var plan: AgentHubCollaborationPlan {
        .init(hubURL: hubURL, runID: runID, roomID: roomID,
              sourceMessageID: sourceMessageID, ownerID: ownerID,
              maxCalls: maxCalls, deadline: deadline, steps: steps.map {
                  .init(key: $0.key, taskID: $0.taskID, memberID: $0.memberID,
                        role: $0.role, after: Set($0.after))
              }, workflowRef: workflowRef, revisionOf: revisionOf)
    }
}

package enum AgentCollaborationWorkspaceError: Error, Equatable {
    case invalidPreview
    case profileUnavailable
    case requestMissing
    case bindingChanged
    case runNotActive
    case runBusy
    case approvedRequestStorageFull
    case publicationUnavailable
}

package struct AgentCollaborationPublicationReview: Sendable {
    package let runID: UUID
    package let stepKey: String
    package let executionID: UUID
    package let publication: AgentReplyPublication
    package var receiptBacked: Bool = false
}

package struct AgentCollaborationReviewStep: Identifiable, Equatable, Sendable {
    package let key: String
    package let memberID: Int
    package let profileID: UUID
    package let displayName: String
    package let providerID: String
    package let modelID: String
    package let request: AgentChatRequest
    package let allowedDependencyOutputs: Set<String>
    package let baseHoldMicrosUSD: Int64?
    package var id: String { key }
}

package struct AgentCollaborationReview: Equatable, Sendable {
    package let preview: AgentCollaborationPreview
    package let maxRunMicrosUSD: Int64
    package let steps: [AgentCollaborationReviewStep]
}

package struct AgentCollaborationLocalRun: Identifiable, Sendable {
    package let id: UUID
    package let roomID: Int
    package let sourceMessageID: Int
    package let deadline: Date
    package let maxRunMicrosUSD: Int64
    package let steps: [AgentCollaborationLocalStep]
}

package struct AgentCollaborationLocalStep: Identifiable, Sendable {
    package let id: String
    package let profileID: UUID
    package let executionID: UUID
    package let allowedDependencyOutputs: Set<String>
    package let state: AgentExecutionState?
    package let response: AgentExecutionStoredResponse?
    package let requestedModelID: String?
    package let cost: AgentCostReservation?
    package let publicationAttempted: Bool
    package let receiptBackedPublication: Bool
}

package actor AgentCollaborationWorkspace {
    package typealias Pair = @Sendable (UUID, String) async throws -> Void
    package typealias Transport = @Sendable (AgentSignedExecutorCommand) async throws -> AgentExecutorCommandReply

    private let registry: AgentRegistryStore
    private let memberBindings: AgentHubMemberBindingStore
    private let vault: AgentCredentialVault
    private let journal: AgentExecutionJournal
    private let client: AgentProviderClient
    private let store: AgentCollaborationBindingStore
    private let approvedRequests: AgentApprovedRequestStore
    private let secretBackend: any AgentSecretBackend
    private var active = false
    #if PACK_CODEX_BUTTON_OFFLINE_FIXTURE
    private var codexButtonFixture: AgentWorkspaceOfflineCodexFixture?
    func setCodexButtonFixtureForTests(_ fixture: AgentWorkspaceOfflineCodexFixture) {
        codexButtonFixture = fixture
    }
    #endif

    package init(directory: URL, registry: AgentRegistryStore,
                 memberBindings: AgentHubMemberBindingStore, vault: AgentCredentialVault,
                 journal: AgentExecutionJournal, client: AgentProviderClient,
                 secretBackend: any AgentSecretBackend = AgentKeychainBackend()) throws {
        self.registry = registry
        self.memberBindings = memberBindings
        self.vault = vault
        self.journal = journal
        self.client = client
        self.store = try AgentCollaborationBindingStore(directory: directory)
        self.approvedRequests = AgentApprovedRequestStore(directory: directory)
        self.secretBackend = secretBackend
    }

    /// Only restore against the exact owner-scoped live plan; no execution,
    /// pairing, credential access or network calls are performed here.
    package func savedRequests(for preview: AgentCollaborationPreview) async throws
        -> [String: AgentChatRequest]? {
        guard let binding = try await store.binding(hubURL: preview.hubURL, runID: preview.runID)
        else { return nil }
        guard binding.plan == preview.plan else {
            throw AgentCollaborationWorkspaceError.bindingChanged
        }
        return try approvedRequests.read(binding: binding)
    }

    /// No remote mutations or key creation. The returned review is the exact
    /// immutable data the UI must display before asking the owner to approve.
    package func review(_ preview: AgentCollaborationPreview,
                        requests: [String: AgentChatRequest],
                        grants: [String: Set<String>], maxRunMicrosUSD: Int64) async throws
        -> AgentCollaborationReview {
        guard preview.status == "active", preview.deadline > Date() else {
            throw AgentCollaborationWorkspaceError.runNotActive
        }
        guard (1...10_000_000_000).contains(maxRunMicrosUSD),
              !preview.steps.isEmpty,
              Set(preview.steps.map(\.key)).count == preview.steps.count,
              Set(requests.keys) == Set(preview.steps.map(\.key)),
              Set(grants.keys).isSubset(of: Set(requests.keys)) else {
            throw AgentCollaborationWorkspaceError.requestMissing
        }
        let bindings = await memberBindings.list()
        let profiles = await registry.list()
        let saved = try await store.binding(hubURL: preview.hubURL, runID: preview.runID)
        let archived = try saved.flatMap { try approvedRequests.read(binding: $0) }
        let rates = await client.activePricingRates()
        let pricingDate = AgentModelPricingCatalog.currentDate()
        var reviewed: [AgentCollaborationReviewStep] = []
        for step in preview.steps {
            let matches = bindings.filter { $0.hubURL == preview.hubURL && $0.memberID == step.memberID }
            guard matches.count == 1, let link = matches.first,
                  let profile = profiles.first(where: { $0.id == link.profileID }),
                  profile.mode == .officialAPI, profile.enabledCapabilities.contains(.chat),
                  let model = profile.modelID,
                  try await registry.apiCredentialAvailability(id: profile.id, vault: vault) == .available,
                  var request = requests[step.key] else {
                throw AgentCollaborationWorkspaceError.profileUnavailable
            }
            let allowed = grants[step.key] ?? []
            guard allowed.isSubset(of: Set(step.after)) else {
                throw AgentCollaborationWorkspaceError.invalidPreview
            }
            let baseHold: Int64?
            if saved == nil {
                guard let pricing = AgentModelPricingCatalog.lookup(providerID: profile.providerID,
                    modelID: model, in: rates, on: pricingDate) else {
                    throw AgentCostBudgetError.pricingUnavailable(providerID: profile.providerID, modelID: model)
                }
                request.approvedPricing = pricing
                let policy = try AgentProviderClient.budgetPolicy(profile: profile, ceiling: maxRunMicrosUSD)
                let estimate = try AgentProviderClient.estimateBaseRequest(request, pricing: pricing, policy: policy)
                guard estimate.reservedMicrosUSD <= policy.maxRunMicrosUSD else {
                    throw AgentCostBudgetError.runBudgetExceeded(reservedMicrosUSD: 0,
                        requestedMicrosUSD: estimate.reservedMicrosUSD, limitMicrosUSD: policy.maxRunMicrosUSD)
                }
                baseHold = estimate.reservedMicrosUSD
            } else {
                if let original = archived?[step.key] {
                    request.approvedPricing = original.approvedPricing
                }
                baseHold = nil
            }
            _ = try AgentCollaborationRequestApproval(profileID: profile.id,
                providerID: profile.providerID, modelID: model, request: request)
            reviewed.append(.init(key: step.key, memberID: step.memberID, profileID: profile.id,
                                  displayName: profile.displayName, providerID: profile.providerID,
                                  modelID: model, request: request, allowedDependencyOutputs: allowed,
                                  baseHoldMicrosUSD: baseHold))
        }
        if let saved {
            guard saved.plan == preview.plan, saved.maxRunMicrosUSD == maxRunMicrosUSD,
                  saved.steps.count == reviewed.count else {
                throw AgentCollaborationWorkspaceError.bindingChanged
            }
            for step in reviewed {
                guard let original = saved.steps.first(where: { $0.key == step.key }),
                      original.allowedDependencyOutputs == step.allowedDependencyOutputs,
                      let approval = original.requestApproval,
                      try approval.matches(step.request, profileID: step.profileID,
                                           providerID: step.providerID, modelID: step.modelID) else {
                    throw AgentCollaborationWorkspaceError.bindingChanged
                }
            }
        }
        return .init(preview: preview, maxRunMicrosUSD: maxRunMicrosUSD, steps: reviewed)
    }

    /// Call only after the user explicitly approves the displayed review.
    /// Re-check current profile identities, then persist before pairing/claim.
    package func executeApproved(_ review: AgentCollaborationReview,
                                 pair: @escaping Pair, transport: @escaping Transport) async throws
        -> [UUID: AgentChatResponse] {
        guard !active else { throw AgentCollaborationWorkspaceError.runBusy }
        active = true
        defer { active = false }
        #if PACK_CODEX_BUTTON_OFFLINE_FIXTURE
        if let fixture = codexButtonFixture {
            // Do not fall through to pricing, prepare, pairing, or
            // legacy execution on success OR rejection of a fixture.
            try await fixture.checkAndRun(review)
            return [:]
        }
        #endif
        let requests = Dictionary(uniqueKeysWithValues: review.steps.map { ($0.key, $0.request) })
        let grants = Dictionary(uniqueKeysWithValues: review.steps.map { ($0.key, $0.allowedDependencyOutputs) })
        let fresh = try await self.review(review.preview, requests: requests, grants: grants,
                                          maxRunMicrosUSD: review.maxRunMicrosUSD)
        guard fresh == review else { throw AgentCollaborationWorkspaceError.bindingChanged }
        let approvals = try Dictionary(uniqueKeysWithValues: review.steps.map {
            ($0.key, try AgentCollaborationRequestApproval(profileID: $0.profileID,
                providerID: $0.providerID, modelID: $0.modelID, request: $0.request))
        })
        let binding = try await store.prepare(review.preview.plan,
            maxRunMicrosUSD: review.maxRunMicrosUSD, memberBindings: await memberBindings.list(),
            grants: grants, requestApprovals: approvals)
        // Save only after explicit approval and before pairing or claim.
        // An interrupted save cannot cause a provider call.
        try Task.checkCancellation()
        try approvedRequests.save(requests, binding: binding)
        try Task.checkCancellation()
        let authenticator = try AgentExecutorAuthenticator(hubURL: binding.plan.hubURL,
            executorID: binding.executorID, backend: secretBackend)
        let key = try await authenticator.preparePairingPublicKey()
        try Task.checkCancellation()
        try await pair(binding.executorID, key)
        let coordinator = AgentCollaborationCoordinator(store: store, journal: journal, client: client,
            authenticator: authenticator, transport: transport)
        return try await coordinator.run(hubURL: binding.plan.hubURL, runID: binding.plan.runID,
                                         requests: requests)
    }

    /// Review only the final, verified result of a successfully completed
    /// owner-scoped run. Never turn a local partial result into a final reply.
    package func preparePublication(_ preview: AgentCollaborationPreview,
                                    stepKey: String, receiptBacked: Bool = false,
                                    workflow: AgentWorkflowVersion? = nil)
        async throws -> AgentCollaborationPublicationReview {
        if let reference = preview.workflowRef, AgentWorkflowVersion.split(reference) != nil {
            guard let workflow, workflow.id == reference, workflow.template.mode == preview.mode else {
                throw AgentCollaborationWorkspaceError.publicationUnavailable
            }
        } else if workflow != nil {
            throw AgentCollaborationWorkspaceError.publicationUnavailable
        }
        guard !active, preview.status == "succeeded", !preview.returnedForRevision,
              preview.steps.allSatisfy({ $0.status == "succeeded" }),
              preview.finalDeliveryStep?.key == stepKey,
              let binding = try await store.binding(hubURL: preview.hubURL, runID: preview.runID),
              binding.plan == preview.plan,
              let step = binding.steps.first(where: { $0.key == stepKey }),
              step.publicationAttempted != true || (receiptBacked && step.receiptBackedPublication == true),
              step.fence != nil,
              let approval = step.requestApproval,
              let record = await journal.record(step.executionID),
              record.state == .completed, record.profileID == step.profileID,
              record.budgetScopeID == binding.budgetScopeID,
              record.providerID == approval.providerID, record.modelID == approval.modelID,
              let response = record.response, response.providerID == approval.providerID else {
            throw AgentCollaborationWorkspaceError.publicationUnavailable
        }
        let publication = try AgentReplyPublication(collaborationStepKey: stepKey, response: response,
                                                    workflow: workflow?.template)
        return .init(runID: preview.runID, stepKey: stepKey, executionID: step.executionID,
                     publication: publication, receiptBacked: receiptBacked)
    }

    /// Call after explicit owner confirmation with a fresh remote snapshot.
    /// An immutable review is rechecked before persisting the attempt. This
    /// method performs no network operation and never sends result text.
    package func authorizePublication(_ review: AgentCollaborationPublicationReview,
                                      preview: AgentCollaborationPreview,
                                      workflow: AgentWorkflowVersion? = nil) async throws -> AgentReplyPublication {
        let fresh = try await preparePublication(preview, stepKey: review.stepKey,
                                                 receiptBacked: review.receiptBacked, workflow: workflow)
        guard fresh.runID == review.runID, fresh.executionID == review.executionID,
              fresh.publication.body == review.publication.body else {
            throw AgentCollaborationWorkspaceError.publicationUnavailable
        }
        try Task.checkCancellation()
        try await store.reservePublication(plan: preview.plan, stepKey: review.stepKey,
                                           executionID: review.executionID,
                                           receiptBacked: review.receiptBacked)
        return review.publication
    }

    /// Read local journal results, even when the remote run is no longer
    /// active. This API never republishes them or returns the claim fence.
    package func localRuns(hubURL: String, roomID: Int? = nil) async throws -> [AgentCollaborationLocalRun] {
        let canonical = try AgentHubMemberBindingStore.canonicalHubURL(hubURL)
        let bindings = try await store.allBindings(hubURL: canonical)
            .filter { roomID == nil || $0.plan.roomID == roomID }
        var runs: [AgentCollaborationLocalRun] = []
        for binding in bindings {
            let reservations = await client.collaborationCostReservations(scopeID: binding.budgetScopeID)
            let costs = Dictionary(uniqueKeysWithValues: reservations.map { ($0.executionID, $0) })
            var steps: [AgentCollaborationLocalStep] = []
            for step in binding.steps {
                let record = await journal.record(step.executionID)
                let matches = record?.profileID == step.profileID &&
                    record?.budgetScopeID == binding.budgetScopeID
                steps.append(.init(id: step.key, profileID: step.profileID,
                    executionID: step.executionID, allowedDependencyOutputs: step.allowedDependencyOutputs,
                    state: matches ? record?.state : nil,
                    response: matches ? record?.response : nil,
                                   requestedModelID: step.requestApproval?.modelID,
                                   cost: costs[step.executionID],
                    publicationAttempted: step.publicationAttempted == true,
                                   receiptBackedPublication: step.receiptBackedPublication == true))
            }
            runs.append(.init(id: binding.plan.runID, roomID: binding.plan.roomID,
                sourceMessageID: binding.plan.sourceMessageID, deadline: binding.plan.deadline,
                maxRunMicrosUSD: binding.maxRunMicrosUSD, steps: steps))
        }
        return runs
    }
}
