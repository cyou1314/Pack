import Foundation
import CryptoKit

public enum AgentChatRole: String, Codable, Sendable {
    case system
    case user
    case assistant
}

public struct AgentChatMessage: Codable, Equatable, Sendable {
    public let role: AgentChatRole
    public let text: String

    public init(role: AgentChatRole, text: String) {
        self.role = role
        self.text = text
    }
}

public struct AgentChatRequest: Codable, Equatable, Sendable {
    public let messages: [AgentChatMessage]
    public let maxOutputTokens: Int
    public let timeoutSeconds: TimeInterval
    package var collaborationSkillDigest: String? = nil
    package var approvedPricing: AgentModelPricing? = nil

    public init(messages: [AgentChatMessage],
                maxOutputTokens: Int = 1024,
                timeoutSeconds: TimeInterval = 90) {
        self.messages = messages
        self.maxOutputTokens = maxOutputTokens
        self.timeoutSeconds = timeoutSeconds
    }

    fileprivate func validate() throws {
        let totalBytes = messages.reduce(0) { $0 + $1.text.utf8.count }
        guard !messages.isEmpty, messages.count <= 100, totalBytes <= 2_000_000,
              messages.contains(where: { $0.role == .user }),
              messages.allSatisfy({
                  !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.text.utf8.count <= 1_000_000
              }),
              (16...65_536).contains(maxOutputTokens),
              (5...180).contains(timeoutSeconds),
              collaborationSkillDigest.map(AgentExecutorCommand.validSkillDigest) ?? true else {
            throw AgentProviderError.invalidRequest
        }
    }
}

public struct AgentTokenUsage: Equatable, Sendable {
    public let inputTokens: Int?
    /// Billable output tokens, including reasoning when the provider itemizes it.
    public let outputTokens: Int?

    public init(inputTokens: Int?, outputTokens: Int?) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public struct AgentChatResponse: Equatable, Sendable {
    public let providerID: String
    public let modelID: String
    /// Explicit provider metadata. modelID may be a display fallback.
    public let reportedModelID: String?
    public let text: String
    public let usage: AgentTokenUsage
    public let requestID: String?

    public init(providerID: String, modelID: String, text: String,
                usage: AgentTokenUsage, requestID: String?, reportedModelID: String? = nil) {
        self.providerID = providerID
        self.modelID = modelID
        self.reportedModelID = reportedModelID
        self.text = text
        self.usage = usage
        self.requestID = requestID
    }
}

public enum AgentProviderError: Error, Equatable, Sendable {
    case invalidRequest
    case profileNotFound
    case unsupportedMode
    case chatCapabilityDisabled
    case recoveryPending
    case unsupportedProvider(String)
    case missingModel
    case authenticationRejected(String)
    case rateLimited(String, retryAfter: String?)
    case quotaRejected(String)
    case redirectRejected(String)
    case remoteFailure(String, statusCode: Int, requestID: String?)
    case transportFailure(String)
    case requestTimedOut
    case invalidHTTPResponse
    case responseTooLarge
    case malformedResponse(String)
    case emptyResponse(String)
    case incompleteResponse(String, status: String)
    case contentBlocked(String)
    case executionBlocked(AgentExecutionState)
}

public struct AgentHTTPRequest: Sendable {
    public let url: URL
    public let headers: [String: String]
    public let body: Data
    public let timeoutSeconds: TimeInterval

    public init(url: URL, headers: [String: String], body: Data,
                timeoutSeconds: TimeInterval) {
        self.url = url
        self.headers = headers
        self.body = body
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct AgentHTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) },
                                  uniquingKeysWith: { first, _ in first })
        self.body = body
    }
}

public protocol AgentHTTPTransport: Sendable {
    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse
}

#if DEBUG
// Test composition only. No runtime switch, bearer, URL, body, or usable permit.
// A staging outcome can never be promoted to an AgentChatResponse.
struct AgentDispatchStagingIntent: Encodable, Sendable {
    let origin: UUID
    let operation: UUID
    let profile: UUID
    let fingerprint: String
    let micros: Int64
}

enum AgentDispatchStagingOutcome: String, Error, Sendable {
    case possible, blocked, unavailable
}

protocol AgentDispatchStagingTransport: AgentHTTPTransport {
    func stage(_ intent: AgentDispatchStagingIntent) async -> AgentDispatchStagingOutcome
}

#endif
final class AgentRejectRedirectsDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Ephemeral, cookie-free transport. Redirects are rejected so provider keys
/// cannot be forwarded to a different host by an HTTP redirect.
public final class AgentURLSessionTransport: AgentHTTPStreamingTransport, @unchecked Sendable {
    private let delegate: AgentRejectRedirectsDelegate
    private let session: URLSession

    public init() {
        let delegate = AgentRejectRedirectsDelegate()
        self.delegate = delegate
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration,
                                  delegate: delegate,
                                  delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func makeURLRequest(_ request: AgentHTTPRequest) throws -> URLRequest {
        guard let components = URLComponents(url: request.url,
                                              resolvingAgainstBaseURL: false),
              components.scheme == "https",
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw AgentProviderError.invalidRequest
        }

        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeoutSeconds
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }

        return urlRequest
    }

    public func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        let urlRequest = try makeURLRequest(request)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch let error as URLError where error.code == .timedOut {
            throw AgentProviderError.requestTimedOut
        }
        guard let http = response as? HTTPURLResponse else {
            throw AgentProviderError.invalidHTTPResponse
        }
        guard data.count <= 8 * 1024 * 1024 else {
            throw AgentProviderError.responseTooLarge
        }

        return httpResponse(http, body: data)
    }

    public func stream(_ request: AgentHTTPRequest,
                       onResponse: @Sendable (AgentHTTPResponse) async throws -> Void,
                       onBytes: @Sendable (Data) async throws -> Bool) async throws {
        var urlRequest = try makeURLRequest(request)
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: urlRequest)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { throw AgentProviderError.invalidHTTPResponse }
            try await onResponse(httpResponse(http, body: Data()))
            var buffer = Data()
            for try await byte in bytes {
                buffer.append(byte)
                if byte == 10 || buffer.count == 4096 {
                    guard try await onBytes(buffer) else { return }
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty { _ = try await onBytes(buffer) }
        } catch let error as URLError where error.code == .timedOut {
            throw AgentProviderError.requestTimedOut
        }
    }

    private func httpResponse(_ http: HTTPURLResponse, body: Data) -> AgentHTTPResponse {
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        return AgentHTTPResponse(statusCode: http.statusCode, headers: headers, body: body)
    }
}

public struct AgentProviderClient: Sendable {
    private let registry: AgentRegistryStore
    private let vault: AgentCredentialVault
    private let journal: AgentExecutionJournal
    private let costLedger: AgentCostLedger?
    private let pricingDirectory: AgentPricingDirectory?
    private let transport: any AgentHTTPTransport

    public init(registry: AgentRegistryStore,
                vault: AgentCredentialVault,
                journal: AgentExecutionJournal,
                costLedger: AgentCostLedger? = nil,
                transport: any AgentHTTPTransport = AgentURLSessionTransport(),
                pricingDirectory: AgentPricingDirectory? = nil) {
        self.registry = registry
        self.vault = vault
        self.journal = journal
        self.costLedger = costLedger
        self.pricingDirectory = pricingDirectory
        self.transport = transport
    }

    func activePricingRates() async -> [AgentModelPricing] {
        await pricingDirectory?.rates() ?? AgentModelPricingCatalog.standard
    }

    private struct FingerprintMessage: Encodable {
        let role: String
        let text: String
    }

    private struct FingerprintEnvelope: Encodable {
        let adapterVersion: Int
        let providerID: String
        let modelID: String
        let messages: [FingerprintMessage]
        let maxOutputTokens: Int
        let timeoutSeconds: TimeInterval
        let collaborationSkillDigest: String?
        let approvedPricing: AgentModelPricing?
    }

    static func requestFingerprint(_ request: AgentChatRequest,
                                   providerID: String,
                                   modelID: String) throws -> String {
        try request.validate()
        let envelope = FingerprintEnvelope(
            adapterVersion: 1,
            providerID: providerID,
            modelID: modelID,
            messages: request.messages.map {
                FingerprintMessage(role: $0.role.rawValue, text: $0.text)
            },
            maxOutputTokens: request.maxOutputTokens,
            timeoutSeconds: request.timeoutSeconds,
            collaborationSkillDigest: request.collaborationSkillDigest,
            approvedPricing: request.approvedPricing)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let digest = SHA256.hash(data: try encoder.encode(envelope))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func storedResponse(_ response: AgentChatResponse) -> AgentExecutionStoredResponse {
        AgentExecutionStoredResponse(
            providerID: response.providerID,
            modelID: response.modelID,
            text: response.text,
            inputTokens: response.usage.inputTokens,
            outputTokens: response.usage.outputTokens,
            requestID: response.requestID, reportedModelID: response.reportedModelID)
    }

    private func chatResponse(_ response: AgentExecutionStoredResponse) -> AgentChatResponse {
        AgentChatResponse(
            providerID: response.providerID,
            modelID: response.modelID,
            text: response.text,
            usage: AgentTokenUsage(inputTokens: response.inputTokens,
                                   outputTokens: response.outputTokens),
            requestID: response.requestID, reportedModelID: response.reportedModelID)
    }

    static func budgetPolicy(profile: AgentProfile, ceiling: Int64?) throws -> AgentBudgetPolicy {
        let policy = profile.budgetPolicy ?? AgentBudgetPolicy.conservativeDefault
        return try AgentBudgetPolicy(maxRequestMicrosUSD: policy.maxRequestMicrosUSD,
            maxRunMicrosUSD: min(policy.maxRunMicrosUSD, ceiling ?? policy.maxRunMicrosUSD),
            safetyMarginBasisPoints: policy.safetyMarginBasisPoints)
    }

    static func estimateBaseRequest(_ request: AgentChatRequest, pricing: AgentModelPricing,
                                    policy: AgentBudgetPolicy) throws -> AgentCostEstimate {
        let inputUpperBound = try AgentCostCalculator.inputTokenUpperBound(messages: request.messages)
        if pricing.providerID == "openai", inputUpperBound > OpenAIResponsesAdapter.standardInputLimit {
            throw AgentCostBudgetError.pricingContextUnsupported
        }
        return try AgentCostCalculator.estimate(inputTokenUpperBound: inputUpperBound,
            maxOutputTokens: Int64(request.maxOutputTokens), pricing: pricing, policy: policy)
    }

    package func collaborationCostReservations(scopeID: UUID) async -> [AgentCostReservation] {
        await costLedger?.snapshot(scopeID: scopeID) ?? []
    }

    package func pendingExtensionLabCharges() async -> [AgentCostReservation] {
        await costLedger?.pendingExtensionLabCharges() ?? []
    }

    func mayHaveDispatchedExtensionLabExecution(_ id: UUID) async -> Bool {
        switch await journal.record(id)?.state {
        case .dispatching, .completed, .rejected, .outcomeUnknown:
            return true
        case .prepared, .cancelledBeforeDispatch, nil:
            return false
        }
    }

    private func cancelPreparedInvocation(_ id: UUID, retainingForRetry: Bool) async {
        if !retainingForRetry {
            try? await journal.cancelBeforeDispatch(id)
        }
    }

    package func acknowledgeExtensionLabCharges(_ ids: Set<UUID>) async throws {
        guard let costLedger, !ids.isEmpty else { throw AgentCostLedgerError.extensionReviewRequired }
        for id in ids {
            guard await journal.canReviewExtensionLabExecution(id) else {
                throw AgentCostLedgerError.extensionReviewRequired
            }
        }
        try await costLedger.acknowledgeExtensionLabCharges(ids)
    }

    private func recordPostDispatchFailure(_ error: Error,
                                            executionID: UUID) async {
        if error is CancellationError {
            try? await journal.markOutcomeUnknown(
                executionID, code: "cancelled_after_dispatch")
            return
        }
        if let providerError = error as? AgentProviderError {
            switch providerError {
            case .transportFailure, .requestTimedOut, .invalidHTTPResponse,
                 .responseTooLarge, .malformedResponse, .emptyResponse,
                 .incompleteResponse, .remoteFailure:
                try? await journal.markOutcomeUnknown(
                    executionID, code: "transport_or_timeout_outcome_unknown")
            default:
                // An HTTP response or a local adapter rejection was received;
                // this invocation is terminal and must not be silently resent.
                try? await journal.markRejected(
                    executionID, code: "provider_or_response_rejected")
            }
            return
        }
        // Unknown post-dispatch failures are conservatively non-retryable.
        try? await journal.markOutcomeUnknown(
            executionID, code: "unexpected_post_dispatch_failure")
    }

    /// Sends a text-only request through the registered official API adapter.
    /// The caller must supply a stable ID to replay or inspect the same logical
    /// invocation, and a new ID for each explicitly new invocation.
    public func send(_ request: AgentChatRequest,
                     profileID: UUID,
                     executionID: UUID,
                     budgetScopeID: UUID? = nil,
                     runBudgetLimitMicrosUSD: Int64? = nil,
                     onTextDelta: (@Sendable (String) async -> Void)? = nil) async throws -> AgentChatResponse {
        try await sendOwned(request, profileID: profileID, executionID: executionID,
                            budgetScopeID: budgetScopeID,
                            runBudgetLimitMicrosUSD: runBudgetLimitMicrosUSD,
                            approvedTarget: nil, beforeDispatch: nil, onTextDelta: onTextDelta)
    }

    package func sendRoomWork(_ request: AgentChatRequest, profileID: UUID, pricing: AgentModelPricing,
                              executionID: UUID, operation: UUID, budget: Int64,
                              beforeDispatch: @escaping @Sendable () async throws -> Void) async throws -> AgentChatResponse {
        guard costLedger != nil, budget > 0 else { throw AgentProviderError.invalidRequest }
        var pinned = request
        pinned.approvedPricing = pricing
        let target = try AgentCollaborationRequestApproval(profileID: profileID, providerID: pricing.providerID,
                                                           modelID: pricing.modelID, request: pinned)
        return try await sendApproved(pinned, profileID: profileID, executionID: executionID,
                                      budgetScopeID: operation, runBudgetLimitMicrosUSD: budget,
                                      approvedTarget: target, beforeDispatch: beforeDispatch)
    }

    // Internal collaboration entry point. A target is pinned to the reviewed
    // provider/model; the gate runs after budget reservation and before the
    // durable dispatch boundary. Cached replies never invoke the gate.
    func sendApproved(_ request: AgentChatRequest, profileID: UUID,
                      executionID: UUID, budgetScopeID: UUID,
                      runBudgetLimitMicrosUSD: Int64,
                      approvedTarget: AgentCollaborationRequestApproval,
                      isExtensionLab: Bool = false, isLongTask: Bool = false,
                      beforeDispatch: @escaping @Sendable () async throws -> Void) async throws -> AgentChatResponse {
        guard approvedTarget.isValid, approvedTarget.profileID == profileID else {
            throw AgentCollaborationBindingError.conflict
        }
        return try await sendOwned(request, profileID: profileID, executionID: executionID,
                                   budgetScopeID: budgetScopeID,
                                   runBudgetLimitMicrosUSD: runBudgetLimitMicrosUSD,
                                   approvedTarget: approvedTarget, beforeDispatch: beforeDispatch,
                                   onTextDelta: nil, isExtensionLab: isExtensionLab, isLongTask: isLongTask)
    }

    private func sendOwned(_ request: AgentChatRequest, profileID: UUID,
                           executionID: UUID, budgetScopeID: UUID?,
                           runBudgetLimitMicrosUSD: Int64?,
                           approvedTarget: AgentCollaborationRequestApproval?,
                           beforeDispatch: (@Sendable () async throws -> Void)?,
                           onTextDelta: AgentProviderStream.TextDelta?,
                           isExtensionLab: Bool = false, isLongTask: Bool = false) async throws -> AgentChatResponse {
        guard (budgetScopeID == nil || costLedger != nil),
              (runBudgetLimitMicrosUSD == nil || budgetScopeID != nil),
              runBudgetLimitMicrosUSD.map({ $0 > 0 }) ?? true,
              !isLongTask || (budgetScopeID != nil && approvedTarget != nil && !isExtensionLab) else {
            throw AgentCostBudgetError.invalidPolicy
        }
        if onTextDelta != nil, !(transport is any AgentHTTPStreamingTransport) {
            throw AgentProviderError.invalidRequest
        }
        try await journal.claimInvocation(executionID)
        do {
            let response = try await sendClaimed(request, profileID: profileID,
                                                executionID: executionID,
                                                budgetScopeID: budgetScopeID,
                                                runBudgetLimitMicrosUSD: runBudgetLimitMicrosUSD,
                                                approvedTarget: approvedTarget,
                                                beforeDispatch: beforeDispatch, onTextDelta: onTextDelta,
                                                isExtensionLab: isExtensionLab, isLongTask: isLongTask)
            await journal.releaseInvocation(executionID)
            return response
        } catch {
            await journal.releaseInvocation(executionID)
            throw error
        }
    }

    private func sendClaimed(_ request: AgentChatRequest,
                             profileID: UUID, executionID: UUID,
                             budgetScopeID: UUID?,
                             runBudgetLimitMicrosUSD: Int64?,
                             approvedTarget: AgentCollaborationRequestApproval?,
                             beforeDispatch: (@Sendable () async throws -> Void)?,
                           onTextDelta: AgentProviderStream.TextDelta?,
                           isExtensionLab: Bool, isLongTask: Bool) async throws -> AgentChatResponse {
        try request.validate()
        let profiles = await registry.list()
        guard let profile = profiles.first(where: { $0.id == profileID }) else {
            throw AgentProviderError.profileNotFound
        }
        guard profile.mode == .officialAPI else {
            throw AgentProviderError.unsupportedMode
        }
        guard profile.enabledCapabilities.contains(.chat) else {
            throw AgentProviderError.chatCapabilityDisabled
        }
        if let pending = await registry.pendingProvisioningIntent(),
           pending.profileID == profileID {
            throw AgentProviderError.recoveryPending
        }
        guard let modelID = profile.modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !modelID.isEmpty, modelID.utf8.count <= 128,
              modelID.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else {
            throw AgentProviderError.missingModel
        }
        guard ["openai", "gemini-api", "volcengine"].contains(profile.providerID) else {
            throw AgentProviderError.unsupportedProvider(profile.providerID)
        }

        if let target = approvedTarget,
           target.providerID != profile.providerID || target.modelID != modelID {
            throw AgentCollaborationBindingError.conflict
        }
        try Task.checkCancellation()
        let fingerprint = try Self.requestFingerprint(
            request, providerID: profile.providerID, modelID: modelID)
        let admission = try await journal.prepare(
            executionID: executionID,
            profileID: profileID,
            providerID: profile.providerID,
            modelID: modelID,
            requestFingerprint: fingerprint,
            budgetScopeID: budgetScopeID)

        switch admission {
        case .replay(let saved):
            return chatResponse(saved)
        case .blocked(let state):
            throw AgentProviderError.executionBlocked(state)
        case .dispatch:
            break
        }

        do {
            try Task.checkCancellation()
        } catch {
            await cancelPreparedInvocation(executionID, retainingForRetry: isExtensionLab || isLongTask)
            throw error
        }

        let policy = try Self.budgetPolicy(profile: profile, ceiling: runBudgetLimitMicrosUSD)
        let pricing: AgentModelPricing?
        let estimate: AgentCostEstimate?
        if costLedger != nil {
            try policy.validate()
            let quote: AgentModelPricing?
            if let pinned = request.approvedPricing {
                guard approvedTarget != nil, pinned.providerID == profile.providerID, pinned.modelID == modelID else {
                    throw AgentCollaborationBindingError.conflict
                }
                quote = pinned
            } else if approvedTarget != nil, !isExtensionLab {
                // Old durable collaboration approvals predate the directory.
                // Keep their built-in pricing behavior and request fingerprints.
                quote = AgentModelPricingCatalog.lookup(providerID: profile.providerID, modelID: modelID)
            } else {
                let rates = await activePricingRates()
                quote = AgentModelPricingCatalog.lookup(providerID: profile.providerID, modelID: modelID, in: rates)
            }
            guard let resolved = quote else {
                throw AgentCostBudgetError.pricingUnavailable(providerID: profile.providerID, modelID: modelID)
            }
            pricing = resolved
            estimate = try Self.estimateBaseRequest(request, pricing: resolved, policy: policy)
        } else {
            // Test/custom clients without a local ledger retain adapter-only behavior.
            pricing = nil
            estimate = nil
        }
        let scopeID = budgetScopeID ?? executionID

        // Credential lookup is local. Keep the record prepared if the local
        // credential is unavailable so the same invocation can be resumed safely.
        #if DEBUG
        let staging = transport as? any AgentDispatchStagingTransport
        let apiKey: String?
        if staging != nil {
            guard isLongTask, !isExtensionLab, onTextDelta == nil, estimate != nil,
                  approvedTarget?.fingerprint == fingerprint, request.approvedPricing != nil else {
                throw AgentProviderError.invalidRequest
            }
            apiKey = nil
        } else {
            apiKey = try await vault.read(for: profile)
        }
        #else
        let apiKey = try await vault.read(for: profile)
        #endif

        do {
            try Task.checkCancellation()
        } catch {
            await cancelPreparedInvocation(executionID, retainingForRetry: isExtensionLab || isLongTask)
            throw error
        }

        // Reserve estimated spend before crossing the remote dispatch boundary.
        if let costLedger, let estimate {
            try await costLedger.reserve(
                executionID: executionID, scopeID: scopeID, profileID: profileID,
                estimate: estimate, policy: policy, isExtensionLab: isExtensionLab, isLongTask: isLongTask)
        }

        do {
            try Task.checkCancellation()
        } catch {
            if let costLedger, estimate != nil {
                try? await costLedger.releaseBeforeDispatch(executionID: executionID)
            }
            await cancelPreparedInvocation(executionID, retainingForRetry: isExtensionLab || isLongTask)
            throw error
        }

        // A collaboration authorization failure is a known pre-dispatch
        // failure. Preserve the prepared ID so an explicit recovery can
        // revalidate it; release only this invocation's own reservation.
        do {
            if let beforeDispatch { try await beforeDispatch() }
            try Task.checkCancellation()
        } catch {
            if let costLedger, estimate != nil {
                try? await costLedger.releaseBeforeDispatch(executionID: executionID)
            }
            throw error
        }

        // This durable transition is the no-blind-retry boundary. It happens
        // immediately before entering the provider adapter/transport path.
        do {
            try await journal.markDispatching(executionID)
        } catch {
            if let costLedger, estimate != nil {
                try? await costLedger.releaseBeforeDispatch(executionID: executionID)
            }
            throw error
        }

        do {
            try Task.checkCancellation()
            #if DEBUG
            if let staging, let estimate {
                // After the same local approval, reservation and durable journal
                // boundary. No HTTP fallback, even on loss, denial or cancellation.
                let order = AgentDispatchStagingIntent(origin: executionID, operation: scopeID,
                    profile: profileID, fingerprint: fingerprint, micros: estimate.reservedMicrosUSD)
                let outcome = await staging.stage(order)
                throw outcome
            }
            guard let apiKey else { throw AgentProviderError.invalidRequest }
            #endif
            let response: AgentChatResponse
            switch profile.providerID {
            case "openai":
                response = try await OpenAIResponsesAdapter.send(
                    request, modelID: modelID, apiKey: apiKey, transport: transport, onTextDelta: onTextDelta)
            case "gemini-api":
                response = try await GeminiInteractionsAdapter.send(
                    request, modelID: modelID, apiKey: apiKey, transport: transport, onTextDelta: onTextDelta)
            case "volcengine":
                response = try await VolcengineChatAdapter.send(
                    request, modelID: modelID, apiKey: apiKey, transport: transport, onTextDelta: onTextDelta)
            default:
                throw AgentProviderError.unsupportedProvider(profile.providerID)
            }
            try await journal.markCompleted(
                executionID, response: storedResponse(response))
            if let costLedger, let pricing {
                do {
                    if response.reportedModelID == pricing.modelID,
                       let inputTokens = response.usage.inputTokens,
                       let outputTokens = response.usage.outputTokens {
                        let actual = try AgentCostCalculator.actualCost(
                            inputTokens: Int64(inputTokens),
                            outputTokens: Int64(outputTokens),
                            pricing: pricing)
                        try await costLedger.settle(
                            executionID: executionID, actualMicrosUSD: actual)
                    } else {
                        // Keep the hold when the reported model or usage cannot substantiate this rate.
                        try await costLedger.markUnknown(executionID: executionID)
                    }
                } catch {
                    // The provider response is already durably stored. Preserve it;
                    // an unresolved reservation remains visible for reconciliation.
                    try? await costLedger.markUnknown(executionID: executionID)
                }
            }
            return response
        } catch {
            await recordPostDispatchFailure(error, executionID: executionID)
            if let costLedger, estimate != nil {
                try? await costLedger.markUnknown(executionID: executionID)
            }
            throw error
        }
    }
}

enum AgentProviderHTTP {
    static func checked(_ response: AgentHTTPResponse,
                        providerID: String) throws -> String? {
        let requestID = safeHeader(response.headers["x-request-id"] ??
                                   response.headers["x-goog-request-id"] ??
                                   response.headers["x-tt-logid"])
        switch response.statusCode {
        case 200...299:
            return requestID
        case 300...399:
            throw AgentProviderError.redirectRejected(providerID)
        case 401, 403:
            throw AgentProviderError.authenticationRejected(providerID)
        case 429:
            if let code = quotaRejection(response.body, providerID: providerID) {
                throw AgentProviderError.quotaRejected(code)
            }
            throw AgentProviderError.rateLimited(
                providerID, retryAfter: safeHeader(response.headers["retry-after"]))
        default:
            throw AgentProviderError.remoteFailure(
                providerID, statusCode: response.statusCode, requestID: requestID)
        }
    }

    // HTTP 429 also covers minute-level throttling. Never infer a depleted
    // account from prose, a transport error, or RESOURCE_EXHAUSTED alone.
    private static func quotaRejection(_ data: Data, providerID: String) -> String? {
        guard data.count <= 65_536,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return nil }
        if providerID == "openai", error["code"] as? String == "insufficient_quota" {
            return "insufficient_quota"
        }
        guard providerID == "gemini-api", error["status"] as? String == "RESOURCE_EXHAUSTED",
              let details = error["details"] as? [[String: Any]] else { return nil }
        for detail in details where detail["@type"] as? String == "type.googleapis.com/google.rpc.QuotaFailure" {
            let violations = detail["violations"] as? [[String: Any]] ?? []
            for violation in violations {
                if let id = violation["quotaId"] as? String, id.contains("PerDay") { return "daily_quota" }
            }
        }
        return nil
    }

    static func safeHeader(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= 128,
              value.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value <= 126 }) else {
            return nil
        }
        return value
    }

    static func jsonBody<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func request(url: URL, apiKeyHeader: String, apiKey: String,
                        body: Data, timeout: TimeInterval) -> AgentHTTPRequest {
        AgentHTTPRequest(url: url,
                         headers: ["Content-Type": "application/json",
                                   apiKeyHeader: apiKey],
                         body: body,
                         timeoutSeconds: timeout)
    }
}

private enum OpenAIResponsesAdapter {
    // The priced OpenAI models apply a different rate above this threshold.
    static let standardInputLimit: Int64 = 272_000
    private static let standardTier = "default"

    private struct InputText: Encodable {
        let type = "input_text"
        let text: String
    }

    private struct InputMessage: Encodable {
        let role: String
        let content: [InputText]
    }

    private struct RequestBody: Encodable {
        struct PromptCacheOptions: Encodable {
            // With no breakpoints, explicit mode disables cache writes.
            let mode = "explicit"
        }

        let model: String
        let input: [InputMessage]
        let maxOutputTokens: Int
        let store: Bool
        let serviceTier: String
        let stream: Bool?
        let promptCacheOptions = PromptCacheOptions()

        enum CodingKeys: String, CodingKey {
            case model
            case input
            case maxOutputTokens = "max_output_tokens"
            case store, stream
            case serviceTier = "service_tier"
            case promptCacheOptions = "prompt_cache_options"
        }
    }

    private struct ResponseBody: Decodable {
        struct OutputItem: Decodable {
            struct Content: Decodable {
                let type: String
                let text: String?
                let refusal: String?
            }
            let type: String
            let content: [Content]?
        }
        struct Usage: Decodable {
            struct InputDetails: Decodable {
                let cacheWriteTokens: Int?
                enum CodingKeys: String, CodingKey {
                    case cacheWriteTokens = "cache_write_tokens"
                }
            }

            let inputDetails: InputDetails?
            let inputTokens: Int?
            let outputTokens: Int?
            enum CodingKeys: String, CodingKey {
                case inputDetails = "input_tokens_details"
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
            }
        }
        let id: String?
        let status: String?
        let model: String?
        let output: [OutputItem]?
        let usage: Usage?
        let serviceTier: String?

        enum CodingKeys: String, CodingKey {
            case id, status, model, output, usage
            case serviceTier = "service_tier"
        }
    }

    static func send(_ request: AgentChatRequest, modelID: String, apiKey: String,
                     transport: any AgentHTTPTransport,
                     onTextDelta: AgentProviderStream.TextDelta?) async throws -> AgentChatResponse {
        let messages = request.messages.map {
            InputMessage(role: $0.role.rawValue, content: [InputText(text: $0.text)])
        }
        let body = try AgentProviderHTTP.jsonBody(
            RequestBody(model: modelID, input: messages,
                        maxOutputTokens: request.maxOutputTokens, store: false,
                        serviceTier: standardTier, stream: onTextDelta.map { _ in true }))
        let url = URL(string: "https://api.openai.com/v1/responses")!
        let httpRequest = AgentProviderHTTP.request(
            url: url, apiKeyHeader: "Authorization", apiKey: "Bearer " + apiKey,
            body: body, timeout: request.timeoutSeconds)

        let httpResponse: AgentHTTPResponse
        do {
            if let onTextDelta, let streaming = transport as? any AgentHTTPStreamingTransport {
                let result = try await AgentProviderStream.read(
                    httpRequest, providerID: "openai", transport: streaming, onTextDelta: onTextDelta)
                httpResponse = result.0
            } else {
                httpResponse = try await transport.send(httpRequest)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AgentProviderError {
            throw error
        } catch {
            throw AgentProviderError.transportFailure("openai")
        }
        let requestID = try AgentProviderHTTP.checked(httpResponse, providerID: "openai")
        let decoded: ResponseBody
        do {
            decoded = try JSONDecoder().decode(ResponseBody.self, from: httpResponse.body)
        } catch {
            throw AgentProviderError.malformedResponse("openai")
        }
        guard decoded.status == "completed" else {
            throw AgentProviderError.incompleteResponse(
                "openai", status: decoded.status ?? "unknown")
        }
        var text = ""
        for item in decoded.output ?? [] {
            guard item.type == "message" else { continue }
            for content in item.content ?? [] {
                if content.type == "output_text", let value = content.text {
                    text += value
                } else if content.type == "refusal", let refusal = content.refusal {
                    text += refusal
                }
            }
        }
        guard !text.isEmpty else {
            throw AgentProviderError.emptyResponse("openai")
        }
        let usage = decoded.usage
        let matchesPricing = decoded.serviceTier == standardTier &&
            (usage?.inputDetails?.cacheWriteTokens ?? 0) == 0 &&
            usage?.inputTokens.map { Int64($0) <= standardInputLimit } == true
        return AgentChatResponse(
            providerID: "openai",
            modelID: decoded.model ?? modelID,
            text: text,
            usage: AgentTokenUsage(inputTokens: matchesPricing ? usage?.inputTokens : nil,
                                   outputTokens: matchesPricing ? usage?.outputTokens : nil),
            requestID: requestID ?? AgentProviderHTTP.safeHeader(decoded.id),
            reportedModelID: decoded.model)
    }
}

private enum GeminiInteractionsAdapter {
    private static let standardTier = "standard"

    private struct TextContent: Encodable {
        let type = "text"
        let text: String
    }

    private struct InputStep: Encodable {
        let type: String
        let content: [TextContent]
    }

    private struct GenerationConfig: Encodable {
        let maxOutputTokens: Int
        enum CodingKeys: String, CodingKey {
            case maxOutputTokens = "max_output_tokens"
        }
    }

    private struct RequestBody: Encodable {
        let model: String
        let input: [InputStep]
        let systemInstruction: String?
        let generationConfig: GenerationConfig
        let store: Bool
        let serviceTier: String
        let stream: Bool?

        enum CodingKeys: String, CodingKey {
            case model
            case input
            case systemInstruction = "system_instruction"
            case generationConfig = "generation_config"
            case store, stream
            case serviceTier = "service_tier"
        }
    }

    private struct ResponseBody: Decodable {
        struct Content: Decodable {
            let type: String
            let text: String?
        }
        struct Step: Decodable {
            let type: String
            let content: [Content]?
        }
        struct Usage: Decodable {
            let totalInputTokens: Int?
            let totalOutputTokens: Int?
            let totalThoughtTokens: Int?
            let totalTokens: Int?
            let totalToolUseTokens: Int?

            var billableOutputTokens: Int? {
                guard let output = totalOutputTokens, output >= 0,
                      (totalToolUseTokens ?? 0) == 0 else { return nil }
                if let thoughts = totalThoughtTokens {
                    guard thoughts >= 0 else { return nil }
                    let sum = output.addingReportingOverflow(thoughts)
                    return sum.overflow ? nil : sum.partialValue
                }
                // When the thought count is absent, settle only if the total
                // establishes that there are no unaccounted output tokens.
                guard let input = totalInputTokens, input >= 0, let totalTokens,
                      totalTokens >= input, totalTokens - input == output else { return nil }
                return output
            }

            enum CodingKeys: String, CodingKey {
                case totalInputTokens = "total_input_tokens"
                case totalOutputTokens = "total_output_tokens"
                case totalThoughtTokens = "total_thought_tokens"
                case totalTokens = "total_tokens"
                case totalToolUseTokens = "total_tool_use_tokens"
            }
        }
        let id: String?
        let status: String?
        let model: String?
        let steps: [Step]?
        let usage: Usage?
        let serviceTier: String?

        enum CodingKeys: String, CodingKey {
            case id, status, model, steps, usage
            case serviceTier = "service_tier"
        }
    }

    static func send(_ request: AgentChatRequest, modelID: String, apiKey: String,
                     transport: any AgentHTTPTransport,
                     onTextDelta: AgentProviderStream.TextDelta?) async throws -> AgentChatResponse {
        let systemText = request.messages
            .filter { $0.role == .system }
            .map(\.text)
            .joined(separator: "\n\n")
        let input = request.messages.compactMap { message -> InputStep? in
            switch message.role {
            case .system:
                return nil
            case .user:
                return InputStep(type: "user_input",
                                 content: [TextContent(text: message.text)])
            case .assistant:
                return InputStep(type: "model_output",
                                 content: [TextContent(text: message.text)])
            }
        }
        guard !input.isEmpty else { throw AgentProviderError.invalidRequest }

        let body = try AgentProviderHTTP.jsonBody(
            RequestBody(model: modelID, input: input,
                        systemInstruction: systemText.isEmpty ? nil : systemText,
                        generationConfig: GenerationConfig(
                            maxOutputTokens: request.maxOutputTokens),
                        store: false, serviceTier: standardTier, stream: onTextDelta.map { _ in true }))
        let url = URL(string: "https://generativelanguage.googleapis.com/v1/interactions")!
        let httpRequest = AgentProviderHTTP.request(
            url: url, apiKeyHeader: "x-goog-api-key", apiKey: apiKey,
            body: body, timeout: request.timeoutSeconds)

        let httpResponse: AgentHTTPResponse
        let streamedText: String?
        do {
            if let onTextDelta, let streaming = transport as? any AgentHTTPStreamingTransport {
                let result = try await AgentProviderStream.read(
                    httpRequest, providerID: "gemini-api", transport: streaming, onTextDelta: onTextDelta)
                httpResponse = result.0
                streamedText = result.1
            } else {
                httpResponse = try await transport.send(httpRequest)
                streamedText = nil
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AgentProviderError {
            throw error
        } catch {
            throw AgentProviderError.transportFailure("gemini-api")
        }
        let requestID = try AgentProviderHTTP.checked(httpResponse, providerID: "gemini-api")
        let decoded: ResponseBody
        do {
            decoded = try JSONDecoder().decode(ResponseBody.self, from: httpResponse.body)
        } catch {
            throw AgentProviderError.malformedResponse("gemini-api")
        }

        guard decoded.status == "completed" else {
            throw AgentProviderError.incompleteResponse(
                "gemini-api", status: decoded.status ?? "unknown")
        }
        var text = streamedText ?? ""
        for step in streamedText == nil ? (decoded.steps ?? []) : [] {
            guard step.type == "model_output" else { continue }
            for content in step.content ?? [] {
                if content.type == "text", let value = content.text {
                    text += value
                }
            }
        }
        guard !text.isEmpty else {
            throw AgentProviderError.emptyResponse("gemini-api")
        }
        let usage = decoded.serviceTier == standardTier ? decoded.usage : nil
        return AgentChatResponse(
            providerID: "gemini-api",
            modelID: decoded.model ?? modelID,
            text: text,
            usage: AgentTokenUsage(inputTokens: usage?.totalInputTokens,
                                   outputTokens: usage?.billableOutputTokens),
            requestID: requestID ?? AgentProviderHTTP.safeHeader(decoded.id),
            reportedModelID: decoded.model)
    }
}


/// Ark Chat Completions (text only). No tools, arbitrary endpoint, account
/// cookies, reasoning preview, or unbounded output. Budget admission remains
/// in AgentProviderClient, not in this wire adapter.
private enum VolcengineChatAdapter {
    private static let provider = "volcengine"
    private struct Message: Encodable {
        let role: String
        let content: String
    }
    private struct RequestBody: Encodable {
        struct StreamOptions: Encodable {
            let include_usage = true
        }
        let model: String
        let messages: [Message]
        let max_completion_tokens: Int
        let service_tier = "default"
        let stream: Bool
        let stream_options: StreamOptions?
    }
    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let role: String?
                let content: String?
            }
            let index: Int
            let finish_reason: String?
            let message: Message
        }
        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
            let total_tokens: Int?
            var valid: Bool {
                guard let input = prompt_tokens, let output = completion_tokens,
                      let total = total_tokens, input >= 0, output >= 0,
                      total >= input else { return false }
                return total - input == output
            }
        }
        let id: String?
        let model: String
        let choices: [Choice]
        let usage: Usage?
        let service_tier: String?
    }

    static func send(_ request: AgentChatRequest, modelID: String, apiKey: String,
                     transport: any AgentHTTPTransport,
                     onTextDelta: AgentProviderStream.TextDelta?) async throws -> AgentChatResponse {
        let streaming = transport as? any AgentHTTPStreamingTransport
        let wantsStream = onTextDelta != nil && streaming != nil
        let body = try AgentProviderHTTP.jsonBody(
            RequestBody(model: modelID, messages: request.messages.map {
                Message(role: $0.role.rawValue, content: $0.text)
            }, max_completion_tokens: request.maxOutputTokens, stream: wantsStream,
            stream_options: wantsStream ? .init() : nil))
        let httpRequest = AgentProviderHTTP.request(
            url: URL(string: "https://ark.cn-beijing.volces.com/api/v3/chat/completions")!,
            apiKeyHeader: "Authorization", apiKey: "Bearer " + apiKey,
            body: body, timeout: request.timeoutSeconds)
        let response: AgentHTTPResponse
        do {
            if let onTextDelta, let streaming {
                response = try await AgentProviderStream.read(httpRequest, providerID: provider,
                    transport: streaming, onTextDelta: onTextDelta).0
            } else {
                response = try await transport.send(httpRequest)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AgentProviderError {
            throw error
        } catch {
            throw AgentProviderError.transportFailure(provider)
        }
        let requestID = try AgentProviderHTTP.checked(response, providerID: provider)
        guard response.body.count <= 8 * 1024 * 1024 else {
            throw AgentProviderError.responseTooLarge
        }
        guard !response.body.isEmpty else { throw AgentProviderError.emptyResponse(provider) }
        guard let decoded = try? JSONDecoder().decode(ResponseBody.self, from: response.body),
              !decoded.model.isEmpty, decoded.model.utf8.count <= 128,
              decoded.choices.count <= 1 else {
            throw AgentProviderError.malformedResponse(provider)
        }
        guard let choice = decoded.choices.first else { throw AgentProviderError.emptyResponse(provider) }
        guard choice.index == 0, choice.message.role == "assistant" else {
            throw AgentProviderError.malformedResponse(provider)
        }
        guard choice.finish_reason == "stop" else {
            // Never propagate arbitrary provider-controlled error strings.
            throw AgentProviderError.incompleteResponse(provider, status: "not_completed")
        }
        guard let text = choice.message.content,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentProviderError.emptyResponse(provider)
        }
        guard text.utf8.count <= 8 * 1024 * 1024 else { throw AgentProviderError.responseTooLarge }
        let usage = decoded.usage?.valid == true ? decoded.usage : nil
        return AgentChatResponse(providerID: provider, modelID: decoded.model, text: text,
            usage: .init(inputTokens: usage?.prompt_tokens, outputTokens: usage?.completion_tokens),
            requestID: requestID ?? AgentProviderHTTP.safeHeader(decoded.id),
            reportedModelID: decoded.model)
    }
}
