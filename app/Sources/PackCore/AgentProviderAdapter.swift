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
              (5...180).contains(timeoutSeconds) else {
            throw AgentProviderError.invalidRequest
        }
    }
}

public struct AgentTokenUsage: Equatable, Sendable {
    public let inputTokens: Int?
    public let outputTokens: Int?

    public init(inputTokens: Int?, outputTokens: Int?) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public struct AgentChatResponse: Equatable, Sendable {
    public let providerID: String
    public let modelID: String
    public let text: String
    public let usage: AgentTokenUsage
    public let requestID: String?

    public init(providerID: String, modelID: String, text: String,
                usage: AgentTokenUsage, requestID: String?) {
        self.providerID = providerID
        self.modelID = modelID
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

private final class AgentRejectRedirectsDelegate: NSObject, URLSessionTaskDelegate {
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
public final class AgentURLSessionTransport: AgentHTTPTransport, @unchecked Sendable {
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

    public func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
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

        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        return AgentHTTPResponse(statusCode: http.statusCode, headers: headers, body: data)
    }
}

public struct AgentProviderClient: Sendable {
    private let registry: AgentRegistryStore
    private let vault: AgentCredentialVault
    private let journal: AgentExecutionJournal
    private let costLedger: AgentCostLedger?
    private let transport: any AgentHTTPTransport

    public init(registry: AgentRegistryStore,
                vault: AgentCredentialVault,
                journal: AgentExecutionJournal,
                costLedger: AgentCostLedger? = nil,
                transport: any AgentHTTPTransport = AgentURLSessionTransport()) {
        self.registry = registry
        self.vault = vault
        self.journal = journal
        self.costLedger = costLedger
        self.transport = transport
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
            timeoutSeconds: request.timeoutSeconds)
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
            requestID: response.requestID)
    }

    private func chatResponse(_ response: AgentExecutionStoredResponse) -> AgentChatResponse {
        AgentChatResponse(
            providerID: response.providerID,
            modelID: response.modelID,
            text: response.text,
            usage: AgentTokenUsage(inputTokens: response.inputTokens,
                                   outputTokens: response.outputTokens),
            requestID: response.requestID)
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
                     runBudgetLimitMicrosUSD: Int64? = nil) async throws -> AgentChatResponse {
        try await sendOwned(request, profileID: profileID, executionID: executionID,
                            budgetScopeID: budgetScopeID,
                            runBudgetLimitMicrosUSD: runBudgetLimitMicrosUSD,
                            approvedTarget: nil, beforeDispatch: nil)
    }

    // Internal collaboration entry point. A target is pinned to the reviewed
    // provider/model; the gate runs after budget reservation and before the
    // durable dispatch boundary. Cached replies never invoke the gate.
    func sendApproved(_ request: AgentChatRequest, profileID: UUID,
                      executionID: UUID, budgetScopeID: UUID,
                      runBudgetLimitMicrosUSD: Int64,
                      approvedTarget: AgentCollaborationRequestApproval,
                      beforeDispatch: @escaping @Sendable () async throws -> Void) async throws -> AgentChatResponse {
        guard approvedTarget.isValid, approvedTarget.profileID == profileID else {
            throw AgentCollaborationBindingError.conflict
        }
        return try await sendOwned(request, profileID: profileID, executionID: executionID,
                                   budgetScopeID: budgetScopeID,
                                   runBudgetLimitMicrosUSD: runBudgetLimitMicrosUSD,
                                   approvedTarget: approvedTarget, beforeDispatch: beforeDispatch)
    }

    private func sendOwned(_ request: AgentChatRequest, profileID: UUID,
                           executionID: UUID, budgetScopeID: UUID?,
                           runBudgetLimitMicrosUSD: Int64?,
                           approvedTarget: AgentCollaborationRequestApproval?,
                           beforeDispatch: (@Sendable () async throws -> Void)?) async throws -> AgentChatResponse {
        guard (budgetScopeID == nil || costLedger != nil),
              (runBudgetLimitMicrosUSD == nil || budgetScopeID != nil),
              runBudgetLimitMicrosUSD.map({ $0 > 0 }) ?? true else {
            throw AgentCostBudgetError.invalidPolicy
        }
        try await journal.claimInvocation(executionID)
        do {
            let response = try await sendClaimed(request, profileID: profileID,
                                                executionID: executionID,
                                                budgetScopeID: budgetScopeID,
                                                runBudgetLimitMicrosUSD: runBudgetLimitMicrosUSD,
                                                approvedTarget: approvedTarget,
                                                beforeDispatch: beforeDispatch)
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
                             beforeDispatch: (@Sendable () async throws -> Void)?) async throws -> AgentChatResponse {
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
        guard profile.providerID == "openai" || profile.providerID == "gemini-api" else {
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
            try? await journal.cancelBeforeDispatch(executionID)
            throw error
        }

        let profilePolicy = profile.budgetPolicy ?? AgentBudgetPolicy.conservativeDefault
        let policy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: profilePolicy.maxRequestMicrosUSD,
            maxRunMicrosUSD: min(profilePolicy.maxRunMicrosUSD,
                                 runBudgetLimitMicrosUSD ?? profilePolicy.maxRunMicrosUSD),
            safetyMarginBasisPoints: profilePolicy.safetyMarginBasisPoints)
        let pricing: AgentModelPricing?
        let estimate: AgentCostEstimate?
        if costLedger != nil {
            try policy.validate()
            guard let resolved = AgentModelPricingCatalog.lookup(
                providerID: profile.providerID, modelID: modelID) else {
                throw AgentCostBudgetError.pricingUnavailable(
                    providerID: profile.providerID, modelID: modelID)
            }
            pricing = resolved
            let inputUpperBound = try AgentCostCalculator.inputTokenUpperBound(
                messages: request.messages)
            estimate = try AgentCostCalculator.estimate(
                inputTokenUpperBound: inputUpperBound,
                maxOutputTokens: Int64(request.maxOutputTokens),
                pricing: resolved,
                policy: policy)
        } else {
            // Test/custom clients without a local ledger retain adapter-only behavior.
            pricing = nil
            estimate = nil
        }
        let scopeID = budgetScopeID ?? executionID

        // Credential lookup is local. Keep the record prepared if the local
        // credential is unavailable so the same invocation can be resumed safely.
        let apiKey = try await vault.read(for: profile)

        do {
            try Task.checkCancellation()
        } catch {
            try? await journal.cancelBeforeDispatch(executionID)
            throw error
        }

        // Reserve estimated spend before crossing the remote dispatch boundary.
        if let costLedger, let estimate {
            try await costLedger.reserve(
                executionID: executionID, scopeID: scopeID, profileID: profileID,
                estimate: estimate, policy: policy)
        }

        do {
            try Task.checkCancellation()
        } catch {
            if let costLedger, estimate != nil {
                try? await costLedger.releaseBeforeDispatch(executionID: executionID)
            }
            try? await journal.cancelBeforeDispatch(executionID)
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
            let response: AgentChatResponse
            switch profile.providerID {
            case "openai":
                response = try await OpenAIResponsesAdapter.send(
                    request, modelID: modelID, apiKey: apiKey, transport: transport)
            case "gemini-api":
                response = try await GeminiInteractionsAdapter.send(
                    request, modelID: modelID, apiKey: apiKey, transport: transport)
            default:
                throw AgentProviderError.unsupportedProvider(profile.providerID)
            }
            try await journal.markCompleted(
                executionID, response: storedResponse(response))
            if let costLedger, let pricing {
                do {
                    if let inputTokens = response.usage.inputTokens,
                       let outputTokens = response.usage.outputTokens {
                        let actual = try AgentCostCalculator.actualCost(
                            inputTokens: Int64(inputTokens),
                            outputTokens: Int64(outputTokens),
                            pricing: pricing)
                        try await costLedger.settle(
                            executionID: executionID, actualMicrosUSD: actual)
                    } else {
                        // Missing usage is unknown spend, not a zero-cost request.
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

private enum AgentProviderHTTP {
    static func checked(_ response: AgentHTTPResponse,
                        providerID: String) throws -> String? {
        let requestID = safeHeader(response.headers["x-request-id"] ??
                                   response.headers["x-goog-request-id"])
        switch response.statusCode {
        case 200...299:
            return requestID
        case 300...399:
            throw AgentProviderError.redirectRejected(providerID)
        case 401, 403:
            throw AgentProviderError.authenticationRejected(providerID)
        case 429:
            throw AgentProviderError.rateLimited(
                providerID, retryAfter: safeHeader(response.headers["retry-after"]))
        default:
            throw AgentProviderError.remoteFailure(
                providerID, statusCode: response.statusCode, requestID: requestID)
        }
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
    private struct InputText: Encodable {
        let type = "input_text"
        let text: String
    }

    private struct InputMessage: Encodable {
        let role: String
        let content: [InputText]
    }

    private struct RequestBody: Encodable {
        let model: String
        let input: [InputMessage]
        let maxOutputTokens: Int
        let store: Bool

        enum CodingKeys: String, CodingKey {
            case model
            case input
            case maxOutputTokens = "max_output_tokens"
            case store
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
            let inputTokens: Int?
            let outputTokens: Int?
            enum CodingKeys: String, CodingKey {
                case inputTokens = "input_tokens"
                case outputTokens = "output_tokens"
            }
        }
        let id: String?
        let status: String?
        let model: String?
        let output: [OutputItem]?
        let usage: Usage?
    }

    static func send(_ request: AgentChatRequest, modelID: String, apiKey: String,
                     transport: any AgentHTTPTransport) async throws -> AgentChatResponse {
        let messages = request.messages.map {
            InputMessage(role: $0.role.rawValue, content: [InputText(text: $0.text)])
        }
        let body = try AgentProviderHTTP.jsonBody(
            RequestBody(model: modelID, input: messages,
                        maxOutputTokens: request.maxOutputTokens, store: false))
        let url = URL(string: "https://api.openai.com/v1/responses")!
        let httpRequest = AgentProviderHTTP.request(
            url: url, apiKeyHeader: "Authorization", apiKey: "Bearer " + apiKey,
            body: body, timeout: request.timeoutSeconds)

        let httpResponse: AgentHTTPResponse
        do {
            httpResponse = try await transport.send(httpRequest)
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
        return AgentChatResponse(
            providerID: "openai",
            modelID: decoded.model ?? modelID,
            text: text,
            usage: AgentTokenUsage(inputTokens: decoded.usage?.inputTokens,
                                   outputTokens: decoded.usage?.outputTokens),
            requestID: requestID ?? AgentProviderHTTP.safeHeader(decoded.id))
    }
}

private enum GeminiInteractionsAdapter {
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

        enum CodingKeys: String, CodingKey {
            case model
            case input
            case systemInstruction = "system_instruction"
            case generationConfig = "generation_config"
            case store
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
            enum CodingKeys: String, CodingKey {
                case totalInputTokens = "total_input_tokens"
                case totalOutputTokens = "total_output_tokens"
            }
        }
        let id: String?
        let status: String?
        let model: String?
        let steps: [Step]?
        let usage: Usage?
    }

    static func send(_ request: AgentChatRequest, modelID: String, apiKey: String,
                     transport: any AgentHTTPTransport) async throws -> AgentChatResponse {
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
                        store: false))
        let url = URL(string: "https://generativelanguage.googleapis.com/v1/interactions")!
        let httpRequest = AgentProviderHTTP.request(
            url: url, apiKeyHeader: "x-goog-api-key", apiKey: apiKey,
            body: body, timeout: request.timeoutSeconds)

        let httpResponse: AgentHTTPResponse
        do {
            httpResponse = try await transport.send(httpRequest)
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
        var text = ""
        for step in decoded.steps ?? [] {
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
        return AgentChatResponse(
            providerID: "gemini-api",
            modelID: decoded.model ?? modelID,
            text: text,
            usage: AgentTokenUsage(inputTokens: decoded.usage?.totalInputTokens,
                                   outputTokens: decoded.usage?.totalOutputTokens),
            requestID: requestID ?? AgentProviderHTTP.safeHeader(decoded.id))
    }
}
