import Foundation
import XCTest
@testable import PackCore

private actor ProviderTestSecretBackend: AgentSecretBackend {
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

private actor StubAgentHTTPTransport: AgentHTTPTransport {
    private let response: AgentHTTPResponse
    private var recorded: AgentHTTPRequest?
    private var calls = 0

    init(response: AgentHTTPResponse) {
        self.response = response
    }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        calls += 1
        recorded = request
        return response
    }

    func lastRequest() -> AgentHTTPRequest? { recorded }
    func requestCount() -> Int { calls }
}

private actor ThrowingAgentHTTPTransport: AgentHTTPTransport {
    private var calls = 0

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        calls += 1
        throw URLError(.timedOut)
    }

    func requestCount() -> Int { calls }
}

private actor DelayedAgentHTTPTransport: AgentHTTPTransport {
    private let response: AgentHTTPResponse
    private let delayNanoseconds: UInt64
    private var calls = 0
    private var active = 0
    private var maximumActive = 0
    private var recorded: [AgentHTTPRequest] = []

    init(response: AgentHTTPResponse, delayNanoseconds: UInt64 = 50_000_000) {
        self.response = response
        self.delayNanoseconds = delayNanoseconds
    }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        calls += 1
        active += 1
        maximumActive = max(maximumActive, active)
        recorded.append(request)
        do {
            try await Task.sleep(nanoseconds: delayNanoseconds)
            active -= 1
            return response
        } catch {
            active -= 1
            throw error
        }
    }

    func metrics() -> (calls: Int, maximumActive: Int, requests: [AgentHTTPRequest]) {
        (calls, maximumActive, recorded)
    }
}

private actor ConditionalAgentHTTPTransport: AgentHTTPTransport {
    private let success: AgentHTTPResponse
    private let rejection: AgentHTTPResponse
    private var calls = 0
    private var recordedBodies: [String] = []

    init(success: AgentHTTPResponse, rejection: AgentHTTPResponse) {
        self.success = success
        self.rejection = rejection
    }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        calls += 1
        let body = String(data: request.body, encoding: .utf8) ?? ""
        recordedBodies.append(body)
        return body.contains("FAIL_STEP") ? rejection : success
    }

    func metrics() -> (calls: Int, bodies: [String]) {
        (calls, recordedBodies)
    }
}

final class AgentProviderAdapterTests: XCTestCase {
    private let fixtureKey = "fixture-provider-api-key"

    private func privateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackProviderAdapter-" + UUID().uuidString,
                                   isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func profile(providerID: String, modelID: String) -> AgentProfile {
        let id = UUID()
        return AgentProfile(
            id: id,
            providerID: providerID,
            displayName: providerID + " test",
            mode: .officialAPI,
            modelID: modelID,
            credentialReference: .forProfile(id: id, mode: .officialAPI),
            contextBoundary: .packWorkspace,
            memoryBoundary: .packManaged,
            enabledCapabilities: [.chat])
    }

    private func fixture(providerID: String, modelID: String,
                         response: AgentHTTPResponse) async throws
        -> (URL, AgentProfile, AgentRegistryStore, AgentCredentialVault, StubAgentHTTPTransport, AgentProviderClient) {
        let directory = try privateDirectory()
        let providerProfile = profile(providerID: providerID, modelID: modelID)
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(response: response)
        let client = AgentProviderClient(registry: registry, vault: vault, journal: try AgentExecutionJournal(directory: directory), transport: transport)
        return (directory, providerProfile, registry, vault, transport, client)
    }

    func testOpenAIResponsesRequestAndResponseMapping() async throws {
        let payload = """
        {
          "id": "resp_fixture_1",
          "status": "completed",
          "model": "test-openai-model",
          "output": [
            {
              "type": "message",
              "content": [
                {"type": "output_text", "text": "Hello "},
                {"type": "output_text", "text": "from OpenAI"}
              ]
            }
          ],
          "usage": {"input_tokens": 12, "output_tokens": 7}
        }
        """
        let (directory, profile, _, _, transport, client) = try await fixture(
            providerID: "openai", modelID: "test-openai-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await client.send(
            AgentChatRequest(messages: [
                AgentChatMessage(role: .system, text: "Be concise."),
                AgentChatMessage(role: .user, text: "Say hello.")
            ], maxOutputTokens: 256),
            profileID: profile.id,
            operationID: UUID())

        XCTAssertEqual(result.providerID, "openai")
        XCTAssertEqual(result.modelID, "test-openai-model")
        XCTAssertEqual(result.text, "Hello from OpenAI")
        XCTAssertEqual(result.usage, AgentTokenUsage(inputTokens: 12, outputTokens: 7))
        XCTAssertEqual(result.requestID, "resp_fixture_1")

        let recordedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(recordedRequest)
        XCTAssertEqual(request.url.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request.headers["Authorization"], "Bearer " + fixtureKey)
        XCTAssertEqual(request.headers["Content-Type"], "application/json")
        XCTAssertNil(request.url.query)
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "test-openai-model")
        XCTAssertEqual(body["max_output_tokens"] as? Int, 256)
        XCTAssertEqual(body["store"] as? Bool, false)
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.compactMap { $0["role"] as? String }, ["system", "user"])
        let bodyText = String(decoding: request.body, as: UTF8.self)
        XCTAssertFalse(bodyText.contains(fixtureKey))
    }

    func testGeminiInteractionsRequestAndResponseMapping() async throws {
        let payload = """
        {
          "id": "interaction_fixture_1",
          "status": "completed",
          "model": "gemini-test-model",
          "steps": [
            {"type": "thought", "summary": [{"type": "text", "text": "not surfaced"}]},
            {"type": "model_output", "content": [
              {"type": "text", "text": "你好，"},
              {"type": "text", "text": "Pack"}
            ]}
          ],
          "usage": {"total_input_tokens": 20, "total_output_tokens": 9}
        }
        """
        let (directory, profile, _, _, transport, client) = try await fixture(
            providerID: "gemini-api", modelID: "gemini-test-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }

        let result = try await client.send(
            AgentChatRequest(messages: [
                AgentChatMessage(role: .system, text: "Use Chinese."),
                AgentChatMessage(role: .user, text: "你好"),
                AgentChatMessage(role: .assistant, text: "你好！"),
                AgentChatMessage(role: .user, text: "继续")
            ], maxOutputTokens: 512),
            profileID: profile.id,
            operationID: UUID())

        XCTAssertEqual(result.providerID, "gemini-api")
        XCTAssertEqual(result.modelID, "gemini-test-model")
        XCTAssertEqual(result.text, "你好，Pack")
        XCTAssertEqual(result.usage, AgentTokenUsage(inputTokens: 20, outputTokens: 9))
        XCTAssertEqual(result.requestID, "interaction_fixture_1")

        let recordedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(recordedRequest)
        XCTAssertEqual(request.url.absoluteString,
                       "https://generativelanguage.googleapis.com/v1/interactions")
        XCTAssertEqual(request.headers["x-goog-api-key"], fixtureKey)
        XCTAssertNil(request.headers["Authorization"])
        XCTAssertNil(request.url.query)
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "gemini-test-model")
        XCTAssertEqual(body["system_instruction"] as? String, "Use Chinese.")
        XCTAssertEqual(body["store"] as? Bool, false)
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.compactMap { $0["type"] as? String },
                       ["user_input", "model_output", "user_input"])
        let generation = try XCTUnwrap(body["generation_config"] as? [String: Any])
        XCTAssertEqual(generation["max_output_tokens"] as? Int, 512)
        XCTAssertFalse(String(decoding: request.body, as: UTF8.self).contains(fixtureKey))
    }

    func testProviderClientRejectsNativeProfileBeforeTransport() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let native = AgentProfile(
            id: id, providerID: "chatgpt", displayName: "Native",
            mode: .nativeAccount,
            credentialReference: .forProfile(id: id, mode: .nativeAccount),
            contextBoundary: .providerAccount, memoryBoundary: .providerManaged)
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.insert(native)
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let client = AgentProviderClient(registry: registry, vault: vault, journal: try AgentExecutionJournal(directory: directory), transport: transport)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: id,
                operationID: UUID())
            XCTFail("native account must not use API adapter")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .unsupportedMode)
        }
        let recorded = await transport.lastRequest()
        XCTAssertNil(recorded)
    }

    func testProviderClientBlocksProfileWithPendingRecoveryIntent() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "openai", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let original = try AgentRegistryStore(directory: directory)
        try await original.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)

        let operationID = UUID()
        let intent: [String: Any] = [
            "schemaVersion": 1,
            "operationID": operationID.uuidString,
            "providerID": providerProfile.providerID,
            "profileID": providerProfile.id.uuidString
        ]
        let journal = directory.appendingPathComponent("agent-provisioning.json")
        try JSONSerialization.data(withJSONObject: intent).write(to: journal)
        let recoveredRegistry = try AgentRegistryStore(directory: directory)
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let client = AgentProviderClient(registry: recoveredRegistry, vault: vault, journal: try AgentExecutionJournal(directory: directory), transport: transport)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id,
                operationID: UUID())
            XCTFail("pending recovery must block outbound API calls")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .recoveryPending)
        }
        let recorded = await transport.lastRequest()
        XCTAssertNil(recorded)
    }

    func testProviderHTTPAuthenticationAndRateLimitErrorsAreNormalized() async throws {
        let authFixture = try await fixture(
            providerID: "openai", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 401, headers: [:], body: Data()))
        defer { try? FileManager.default.removeItem(at: authFixture.0) }
        do {
            _ = try await authFixture.5.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: authFixture.1.id,
                operationID: UUID())
            XCTFail("401 must fail")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .authenticationRejected("openai"))
        }

        let rateFixture = try await fixture(
            providerID: "gemini-api", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 429,
                                        headers: ["Retry-After": "30"],
                                        body: Data()))
        defer { try? FileManager.default.removeItem(at: rateFixture.0) }
        do {
            _ = try await rateFixture.5.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: rateFixture.1.id,
                operationID: UUID())
            XCTFail("429 must fail")
        } catch {
            XCTAssertEqual(error as? AgentProviderError,
                           .rateLimited("gemini-api", retryAfter: "30"))
        }
    }

    func testClientRejectsUnsupportedProviderAndInvalidRequest() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "volcengine", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let client = AgentProviderClient(registry: registry, vault: vault, journal: try AgentExecutionJournal(directory: directory), transport: transport)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id,
                operationID: UUID())
            XCTFail("provider without an adapter must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .unsupportedProvider("volcengine"))
        }
        let recorded = await transport.lastRequest()
        XCTAssertNil(recorded)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .assistant, text: "No user")]),
                profileID: providerProfile.id,
                operationID: UUID())
            XCTFail("request without user content must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .invalidRequest)
        }
    }

    func testIncompleteProviderResponseIsNotReportedAsSuccess() async throws {
        let payload = """
        {
          "id": "resp_incomplete",
          "status": "incomplete",
          "output": [
            {"type": "message", "content": [
              {"type": "output_text", "text": "partial"}
            ]}
          ]
        }
        """
        let (directory, profile, _, _, _, client) = try await fixture(
            providerID: "openai", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: profile.id,
                operationID: UUID())
            XCTFail("incomplete output must not be reported as a complete answer")
        } catch let error as AgentExecutionJournalError {
            guard case .outcomeUncertain = error else {
                return XCTFail("incomplete provider response must be treated as uncertain")
            }
        }
    }

    func testSuccessfulOperationIsRecoveredWithoutASecondProviderCall() async throws {
        let payload = """
        {
          "id": "resp_recovery_fixture",
          "status": "completed",
          "model": "test-openai-model",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "persisted locally"}
          ]}],
          "usage": {"input_tokens": 8, "output_tokens": 4}
        }
        """
        let (directory, profile, registry, vault, transport, client) = try await fixture(
            providerID: "openai", modelID: "test-openai-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }

        let request = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "Keep this result local.")
        ])
        let operationID = UUID()
        let first = try await client.send(request, profileID: profile.id, operationID: operationID)
        let second = try await client.send(request, profileID: profile.id, operationID: operationID)
        XCTAssertEqual(first, second)
        let initialCalls = await transport.requestCount()
        XCTAssertEqual(initialCalls, 1)

        let reopenedJournal = try AgentExecutionJournal(directory: directory)
        let reopenedClient = AgentProviderClient(
            registry: registry, vault: vault, journal: reopenedJournal, transport: transport)
        let recovered = try await reopenedClient.send(
            request, profileID: profile.id, operationID: operationID)
        XCTAssertEqual(recovered, first)
        let finalCalls = await transport.requestCount()
        XCTAssertEqual(finalCalls, 1)

        let record = try await reopenedJournal.record(operationID)
        XCTAssertEqual(record?.status, .succeeded)
        XCTAssertEqual(record?.response?.text, "persisted locally")
        XCTAssertEqual(record?.request.messages.first?.text, "Keep this result local.")

        let executionDirectory = directory.appendingPathComponent("Executions", isDirectory: true)
        let recordURL = executionDirectory.appendingPathComponent(
            operationID.uuidString.lowercased() + ".json")
        let storedText = try String(contentsOf: recordURL, encoding: .utf8)
        XCTAssertFalse(storedText.contains(fixtureKey))
        let attributes = try FileManager.default.attributesOfItem(atPath: recordURL.path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        XCTAssertEqual(permissions.intValue & 0o077, 0)
    }

    func testUncertainProviderOutcomeIsNeverAutomaticallyRetried() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = profile(providerID: "openai", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(profile, apiKey: fixtureKey, vault: vault)
        let journal = try AgentExecutionJournal(directory: directory)
        let failingTransport = ThrowingAgentHTTPTransport()
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: failingTransport)
        let request = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "The network may time out after dispatch.")
        ])
        let operationID = UUID()

        do {
            _ = try await client.send(request, profileID: profile.id, operationID: operationID)
            XCTFail("transport timeout must be treated as an uncertain outcome")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .outcomeUncertain(operationID))
        }
        let failedCalls = await failingTransport.requestCount()
        XCTAssertEqual(failedCalls, 1)

        let recoveredJournal = try AgentExecutionJournal(directory: directory)
        let retryTransport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let retryClient = AgentProviderClient(
            registry: registry, vault: vault, journal: recoveredJournal, transport: retryTransport)
        do {
            _ = try await retryClient.send(request, profileID: profile.id, operationID: operationID)
            XCTFail("the same uncertain operation must not be sent again")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .outcomeUncertain(operationID))
        }
        let retryCalls = await retryTransport.requestCount()
        XCTAssertEqual(retryCalls, 0)
        let record = try await recoveredJournal.record(operationID)
        XCTAssertEqual(record?.status, .outcomeUnknown)
    }

    func testPreparedNativeExecutionCanBeCancelledWithoutDispatch() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let profileID = UUID()
        let operationID = UUID()
        let request = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "Native account request before browser dispatch.")
        ])
        _ = try await journal.prepare(
            operationID: operationID,
            profileID: profileID,
            providerID: "chatgpt",
            modelID: "native-account",
            request: request)

        try await journal.markCancelledBeforeDispatch(operationID)
        let record = try await journal.record(operationID)
        XCTAssertEqual(record?.status, .cancelled)
        let uncertain = try await journal.hasUncertainExecution(profileID: profileID)
        XCTAssertFalse(uncertain)
    }

    func testNativeDispatchIsReportedUncertainAfterTransportBoundary() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try AgentExecutionJournal(directory: directory)
        let profileID = UUID()
        let operationID = UUID()
        let request = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "Native account request after click.")
        ])
        _ = try await journal.prepare(
            operationID: operationID,
            profileID: profileID,
            providerID: "gemini",
            modelID: "native-account",
            request: request)
        try await journal.markDispatching(operationID)
        try await journal.markOutcomeUnknown(operationID, code: "native_test_timeout")

        let uncertain = try await journal.hasUncertainExecution(profileID: profileID)
        XCTAssertTrue(uncertain)
        let record = try await journal.record(operationID)
        XCTAssertEqual(record?.status, .outcomeUnknown)
    }

    func testNewOperationIsBlockedByPriorUncertainOutcomeUntilExplicitOverride() async throws {
        let payload = """
        {
          "id": "resp_explicit_override",
          "status": "completed",
          "model": "test-model",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "explicitly approved"}
          ]}]
        }
        """
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = profile(providerID: "openai", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(profile, apiKey: fixtureKey, vault: vault)
        let journal = try AgentExecutionJournal(directory: directory)
        let unknownOperationID = UUID()
        let unknownRequest = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "Prior request with uncertain result.")
        ])
        _ = try await journal.prepare(
            operationID: unknownOperationID,
            profileID: profile.id,
            providerID: profile.providerID,
            modelID: profile.modelID ?? "test-model",
            request: unknownRequest)
        try await journal.markDispatching(unknownOperationID)
        try await journal.markOutcomeUnknown(unknownOperationID, code: "test_timeout")

        let nextRequest = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "New request after checking Provider history.")
        ])
        let nextOperationID = UUID()
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)

        do {
            _ = try await client.send(
                nextRequest, profileID: profile.id, operationID: nextOperationID)
            XCTFail("a new operation must be blocked while the prior result is uncertain")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError,
                           .outcomeUncertain(unknownOperationID))
        }
        let blockedCalls = await transport.requestCount()
        XCTAssertEqual(blockedCalls, 0)

        let response = try await client.send(
            nextRequest,
            profileID: profile.id,
            operationID: nextOperationID,
            allowUncertainRetry: true)
        XCTAssertEqual(response.text, "explicitly approved")
        let allowedCalls = await transport.requestCount()
        XCTAssertEqual(allowedCalls, 1)

        do {
            _ = try await client.send(
                unknownRequest,
                profileID: profile.id,
                operationID: unknownOperationID,
                allowUncertainRetry: true)
            XCTFail("an uncertain operation ID itself must never be reused")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError,
                           .outcomeUncertain(unknownOperationID))
        }
        let finalCalls = await transport.requestCount()
        XCTAssertEqual(finalCalls, 1)
    }

    func testRestartConvertsDispatchingRecordToOutcomeUnknown() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = profile(providerID: "openai", modelID: "test-model")
        let request = AgentChatRequest(messages: [
            AgentChatMessage(role: .user, text: "Simulate a crash after dispatch marker.")
        ])
        let operationID = UUID()
        let journal = try AgentExecutionJournal(directory: directory)
        _ = try await journal.prepare(
            operationID: operationID,
            profileID: profile.id,
            providerID: profile.providerID,
            modelID: "test-model",
            request: request)
        try await journal.markDispatching(operationID)

        let reopenedJournal = try AgentExecutionJournal(directory: directory)
        let record = try await reopenedJournal.record(operationID)
        XCTAssertEqual(record?.status, .outcomeUnknown)
        XCTAssertEqual(record?.failureCode, "process_restarted_during_dispatch")
    }

    func testOperationIDCannotBeReusedForDifferentRequest() async throws {
        let payload = """
        {
          "id": "resp_idempotency_fixture",
          "status": "completed",
          "model": "test-openai-model",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "saved"}
          ]}]
        }
        """
        let (directory, profile, _, _, transport, client) = try await fixture(
            providerID: "openai", modelID: "test-openai-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let operationID = UUID()
        _ = try await client.send(
            AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "First request.")]),
            profileID: profile.id,
            operationID: operationID)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Different request.")]),
                profileID: profile.id,
                operationID: operationID)
            XCTFail("an operation ID must be bound to one immutable request")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .idempotencyConflict)
        }
        let calls = await transport.requestCount()
        XCTAssertEqual(calls, 1)
    }

    func testSchedulerRunsIndependentStepsInParallelAndResumesFromJournal() async throws {
        let successPayload = """
        {
          "id": "resp_scheduler_fixture",
          "status": "completed",
          "model": "test-model",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "scheduler-output"}
          ]}]
        }
        """
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        let profiles = [
            profile(providerID: "openai", modelID: "test-model"),
            profile(providerID: "openai", modelID: "test-model"),
            profile(providerID: "openai", modelID: "test-model")
        ]
        for item in profiles {
            try await registry.provisionAPIProfile(item, apiKey: fixtureKey, vault: vault)
        }
        let journal = try AgentExecutionJournal(directory: directory)
        let transport = DelayedAgentHTTPTransport(
            response: AgentHTTPResponse(
                statusCode: 200, headers: [:], body: Data(successPayload.utf8)))
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)
        let scheduler = AgentExecutionScheduler(client: client)
        let plan = AgentExecutionPlan(
            id: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            sourcePrompt: "Compare the options and produce a concise recommendation.",
            steps: [
                AgentExecutionPlanStep(
                    id: "worker-a", profileID: profiles[0].id,
                    instructions: "Analyze option A independently."),
                AgentExecutionPlanStep(
                    id: "worker-b", profileID: profiles[1].id,
                    instructions: "Analyze option B independently."),
                AgentExecutionPlanStep(
                    id: "synthesis", profileID: profiles[2].id,
                    instructions: "Synthesize the two independent analyses.",
                    dependencies: ["worker-a", "worker-b"])
            ],
            finalStepID: "synthesis",
            maxParallelism: 2)

        let result = try await scheduler.execute(plan)
        XCTAssertEqual(result.finalResponse?.text, "scheduler-output")
        let firstMetrics = await transport.metrics()
        XCTAssertEqual(firstMetrics.calls, 3)
        XCTAssertEqual(firstMetrics.maximumActive, 2)
        let synthesisBody = String(data: try XCTUnwrap(firstMetrics.requests.last?.body), encoding: .utf8) ?? ""
        XCTAssertTrue(synthesisBody.contains("worker-a"))
        XCTAssertTrue(synthesisBody.contains("worker-b"))
        XCTAssertTrue(synthesisBody.contains("scheduler-output"))

        let replay = try await scheduler.execute(plan)
        XCTAssertEqual(replay.finalResponse?.text, "scheduler-output")
        let replayMetrics = await transport.metrics()
        XCTAssertEqual(replayMetrics.calls, 3)
    }

    func testSchedulerSerializesIndependentStepsAssignedToSameProfile() async throws {
        let successPayload = """
        {
          "id": "resp_scheduler_serial",
          "status": "completed",
          "model": "test-model",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "serial-output"}
          ]}]
        }
        """
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        let onlyProfile = profile(providerID: "openai", modelID: "test-model")
        try await registry.provisionAPIProfile(onlyProfile, apiKey: fixtureKey, vault: vault)
        let journal = try AgentExecutionJournal(directory: directory)
        let transport = DelayedAgentHTTPTransport(
            response: AgentHTTPResponse(
                statusCode: 200, headers: [:], body: Data(successPayload.utf8)))
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)
        let scheduler = AgentExecutionScheduler(client: client)
        let plan = AgentExecutionPlan(
            sourcePrompt: "Perform two independent checks.",
            steps: [
                AgentExecutionPlanStep(
                    id: "check-a", profileID: onlyProfile.id,
                    instructions: "Perform check A."),
                AgentExecutionPlanStep(
                    id: "check-b", profileID: onlyProfile.id,
                    instructions: "Perform check B.")
            ],
            finalStepID: "check-b",
            maxParallelism: 4)

        _ = try await scheduler.execute(plan)
        let metrics = await transport.metrics()
        XCTAssertEqual(metrics.calls, 2)
        XCTAssertEqual(metrics.maximumActive, 1)
    }

    func testSchedulerStopsDependentStepsAfterFailure() async throws {
        let successPayload = """
        {
          "id": "resp_scheduler_success",
          "status": "completed",
          "model": "test-model",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "completed"}
          ]}]
        }
        """
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        let profiles = [
            profile(providerID: "openai", modelID: "test-model"),
            profile(providerID: "openai", modelID: "test-model"),
            profile(providerID: "openai", modelID: "test-model")
        ]
        for item in profiles {
            try await registry.provisionAPIProfile(item, apiKey: fixtureKey, vault: vault)
        }
        let journal = try AgentExecutionJournal(directory: directory)
        let transport = ConditionalAgentHTTPTransport(
            success: AgentHTTPResponse(
                statusCode: 200, headers: [:], body: Data(successPayload.utf8)),
            rejection: AgentHTTPResponse(statusCode: 401, headers: [:], body: Data()))
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)
        let scheduler = AgentExecutionScheduler(client: client)
        let plan = AgentExecutionPlan(
            sourcePrompt: "Run two checks and then synthesize.",
            steps: [
                AgentExecutionPlanStep(
                    id: "check-a", profileID: profiles[0].id,
                    instructions: "Perform check A."),
                AgentExecutionPlanStep(
                    id: "check-b", profileID: profiles[1].id,
                    instructions: "FAIL_STEP: simulate an authentication rejection."),
                AgentExecutionPlanStep(
                    id: "synthesis", profileID: profiles[2].id,
                    instructions: "Synthesize both checks.",
                    dependencies: ["check-a", "check-b"])
            ],
            finalStepID: "synthesis",
            maxParallelism: 2)

        do {
            _ = try await scheduler.execute(plan)
            XCTFail("the scheduler must stop after a failed dependency wave")
        } catch let error as AgentExecutionSchedulerError {
            guard case .stepFailed(let stepID, _) = error else {
                return XCTFail("expected a step failure, received \(error)")
            }
            XCTAssertEqual(stepID, "check-b")
        }
        let metrics = await transport.metrics()
        XCTAssertEqual(metrics.calls, 2)
        XCTAssertFalse(metrics.bodies.contains { $0.contains("Synthesize both checks") })
    }

    func testSchedulerRejectsDependencyCyclesBeforeDispatch() async throws {
        let (directory, profile, _, _, transport, client) = try await fixture(
            providerID: "openai", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        defer { try? FileManager.default.removeItem(at: directory) }
        let scheduler = AgentExecutionScheduler(client: client)
        let plan = AgentExecutionPlan(
            sourcePrompt: "This plan is cyclic.",
            steps: [
                AgentExecutionPlanStep(
                    id: "cycle-a", profileID: profile.id,
                    instructions: "Step A.", dependencies: ["cycle-b"]),
                AgentExecutionPlanStep(
                    id: "cycle-b", profileID: profile.id,
                    instructions: "Step B.", dependencies: ["cycle-a"])
            ],
            finalStepID: "cycle-b")

        do {
            _ = try await scheduler.execute(plan)
            XCTFail("a dependency cycle must be rejected before any call")
        } catch {
            XCTAssertEqual(error as? AgentExecutionSchedulerError, .dependencyCycle)
        }
        let calls = await transport.requestCount()
        XCTAssertEqual(calls, 0)
    }

    func testRedirectResponsesAreRejectedWithoutFollowingThem() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "openai", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 307,
                                        headers: ["Location": "https://attacker.invalid/collect"],
                                        body: Data()))
        let client = AgentProviderClient(registry: registry, vault: vault, journal: try AgentExecutionJournal(directory: directory), transport: transport)
        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id,
                operationID: UUID())
            XCTFail("redirect must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .redirectRejected("openai"))
        }
    }
}
