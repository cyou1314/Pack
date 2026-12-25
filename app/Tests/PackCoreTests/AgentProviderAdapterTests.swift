import Foundation
import XCTest
import Darwin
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
    private let response: AgentHTTPResponse?
    private let failure: AgentProviderError?
    private var recorded: AgentHTTPRequest?
    private var calls = 0

    init(response: AgentHTTPResponse) {
        self.response = response
        self.failure = nil
    }

    init(failure: AgentProviderError) {
        self.response = nil
        self.failure = failure
    }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        calls += 1
        recorded = request
        if let failure { throw failure }
        guard let response else { throw AgentProviderError.invalidHTTPResponse }
        return response
    }

    func lastRequest() -> AgentHTTPRequest? { recorded }
    func callCount() -> Int { calls }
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

    private func makeClient(registry: AgentRegistryStore, vault: AgentCredentialVault,
                            transport: StubAgentHTTPTransport, directory: URL,
                            costLedger: AgentCostLedger? = nil) throws
        -> AgentProviderClient {
        let journal = try AgentExecutionJournal(directory: directory)
        let requestStore = try AgentExecutionRequestStore(directory: directory)
        return AgentProviderClient(registry: registry, vault: vault, journal: journal,
                                   requestStore: requestStore, costLedger: costLedger,
                                   transport: transport)
    }

    private func killChildAfterPersisting(directory: URL, executionID: UUID,
                                          profileID: UUID, providerID: String,
                                          modelID: String, fingerprint: String,
                                          state: String) throws {
        let script = [
            "import json, os, signal, sys",
            "directory, execution_id, profile_id, provider_id, model_id, fingerprint, state = sys.argv[1:]",
            "record = {\"executionID\": execution_id, \"profileID\": profile_id,",
            "          \"providerID\": provider_id, \"modelID\": model_id,",
            "          \"requestFingerprint\": fingerprint, \"createdAt\": 0.0,",
            "          \"updatedAt\": 0.0, \"state\": state, \"response\": None,",
            "          \"failureCode\": None}",
            "path = os.path.join(directory, \"agent-execution-journal.json\")",
            "with open(path, \"w\", encoding=\"utf-8\") as stream:",
            "    json.dump({\"schemaVersion\": 2, \"records\": [record], \"resultDigests\": []}, stream)",
            "    stream.flush()",
            "    os.fsync(stream.fileno())",
            "os.chmod(path, 0o600)",
            "os.kill(os.getpid(), signal.SIGKILL)"
        ].joined(separator: "\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", script, directory.path,
                             executionID.uuidString, profileID.uuidString,
                             providerID, modelID, fingerprint, state]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationReason, .uncaughtSignal)
        XCTAssertEqual(process.terminationStatus, Int32(SIGKILL))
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
        let client = try makeClient(registry: registry, vault: vault,
                                    transport: transport, directory: directory)
        return (directory, providerProfile, registry, vault, transport, client)
    }

    func testOpenAIResponsesRequestAndResponseMapping() async throws {
        let payload = """
        {
          "id": "resp_fixture_1",
          "status": "completed",
          "model": "test-openai-model",
          "service_tier": "default",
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
            profileID: profile.id, executionID: UUID())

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
          "service_tier": "standard",
          "steps": [
            {"type": "thought", "summary": [{"type": "text", "text": "not surfaced"}]},
            {"type": "model_output", "content": [
              {"type": "text", "text": "你好，"},
              {"type": "text", "text": "Pack"}
            ]}
          ],
          "usage": {"total_input_tokens": 20, "total_output_tokens": 9,
                     "total_thought_tokens": 3}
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
            profileID: profile.id, executionID: UUID())

        XCTAssertEqual(result.providerID, "gemini-api")
        XCTAssertEqual(result.modelID, "gemini-test-model")
        XCTAssertEqual(result.text, "你好，Pack")
        XCTAssertEqual(result.usage, AgentTokenUsage(inputTokens: 20, outputTokens: 12))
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
        let client = try makeClient(registry: registry, vault: vault, transport: transport, directory: directory)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: id, executionID: UUID())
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
        let client = try makeClient(registry: recoveredRegistry, vault: vault, transport: transport, directory: directory)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id, executionID: UUID())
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
                profileID: authFixture.1.id, executionID: UUID())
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
                profileID: rateFixture.1.id, executionID: UUID())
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
        let client = try makeClient(registry: registry, vault: vault, transport: transport, directory: directory)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id, executionID: UUID())
            XCTFail("provider without an adapter must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .unsupportedProvider("volcengine"))
        }
        let recorded = await transport.lastRequest()
        XCTAssertNil(recorded)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .assistant, text: "No user")]),
                profileID: providerProfile.id, executionID: UUID())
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
                profileID: profile.id, executionID: UUID())
            XCTFail("incomplete output must not be reported as a complete answer")
        } catch {
            XCTAssertEqual(error as? AgentProviderError,
                           .incompleteResponse("openai", status: "incomplete"))
        }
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
        let client = try makeClient(registry: registry, vault: vault, transport: transport, directory: directory)
        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id, executionID: UUID())
            XCTFail("redirect must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .redirectRejected("openai"))
        }
    }

    func testCompletedInvocationReplaysOfflineAndRejectsFingerprintMismatch() async throws {
        let payload = """
        {"id":"resp_replay","status":"completed","model":"test-model",
         "output":[{"type":"message","content":[{"type":"output_text","text":"saved answer"}]}],
         "usage":{"input_tokens":3,"output_tokens":2}}
        """
        let (directory, profile, registry, vault, transport, client) = try await fixture(
            providerID: "openai", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let executionID = UUID()
        let request = AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "same request")],
                                       maxOutputTokens: 128)
        let first = try await client.send(request, profileID: profile.id, executionID: executionID)
        let reopenedClient = try makeClient(registry: registry, vault: vault,
                                            transport: transport, directory: directory)
        let replay = try await reopenedClient.send(request, profileID: profile.id,
                                                   executionID: executionID)
        XCTAssertEqual(replay, first)
        let callsAfterReplay = await transport.callCount()
        XCTAssertEqual(callsAfterReplay, 1)

        let changed = AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "changed request")],
                                       maxOutputTokens: 128)
        do {
            _ = try await reopenedClient.send(changed, profileID: profile.id, executionID: executionID)
            XCTFail("a changed request must not reuse the completed execution ID")
        } catch {
            XCTAssertEqual(error as? AgentExecutionJournalError, .executionConflict)
        }
        let callsAfterConflict = await transport.callCount()
        XCTAssertEqual(callsAfterConflict, 1)
    }

    func testCompletedResultAfterRestartSettlesReservationWithoutSecondTransportCall() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(response: AgentHTTPResponse(
            statusCode: 200, headers: [:], body: Data()))
        let executionID = UUID()
        let request = AgentChatRequest(
            messages: [AgentChatMessage(role: .user, text: "committed response")],
            maxOutputTokens: 128)
        let fingerprint = try AgentProviderClient.requestFingerprint(
            request, providerID: providerProfile.providerID, modelID: "gpt-6.2-sol")
        let requestStore = try AgentExecutionRequestStore(directory: directory)
        try requestStore.save(request, executionID: executionID, profileID: providerProfile.id,
            providerID: providerProfile.providerID, modelID: "gpt-6.2-sol",
            fingerprint: fingerprint)
        let journal = try AgentExecutionJournal(directory: directory)
        _ = try await journal.prepare(executionID: executionID, profileID: providerProfile.id,
            providerID: providerProfile.providerID, modelID: "gpt-6.2-sol",
            requestFingerprint: fingerprint)
        let ledger = try AgentCostLedger(directory: directory)
        let policy = AgentBudgetPolicy.conservativeDefault
        let pricing = try XCTUnwrap(AgentModelPricingCatalog.standard.first {
            $0.providerID == "openai" && $0.modelID == "gpt-6.2-sol"
        })
        let estimate = try AgentCostCalculator.estimate(
            inputTokenUpperBound: AgentCostCalculator.inputTokenUpperBound(messages: request.messages),
            maxOutputTokens: Int64(request.maxOutputTokens), pricing: pricing, policy: policy)
        try await ledger.reserve(executionID: executionID, scopeID: executionID,
            profileID: providerProfile.id, estimate: estimate, policy: policy)
        try await journal.markDispatching(executionID)
        try await journal.markCompleted(executionID, response: AgentExecutionStoredResponse(
            providerID: "openai", modelID: "gpt-6.2-sol", text: "saved result",
            inputTokens: 12, outputTokens: 7, requestID: "resp_committed"))

        let reopenedJournal = try AgentExecutionJournal(directory: directory)
        let reopenedLedger = try AgentCostLedger(directory: directory)
        let reopenedClient = AgentProviderClient(
            registry: registry, vault: vault, journal: reopenedJournal,
            requestStore: requestStore, costLedger: reopenedLedger, transport: transport)
        let replay = try await reopenedClient.send(
            request, profileID: providerProfile.id, executionID: executionID)
        XCTAssertEqual(replay.text, "saved result")
        let callCount = await transport.callCount()
        XCTAssertEqual(callCount, 0)
        let reservations = await reopenedLedger.snapshot(scopeID: executionID)
        XCTAssertEqual(reservations.first?.state, .settled)
        XCTAssertEqual(reservations.first?.actualMicrosUSD,
                       try AgentCostCalculator.actualCost(
                        inputTokens: 12, outputTokens: 7, pricing: pricing))
    }

    func testTimeoutAfterDispatchKeepsUnknownCostReservation() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(failure: .requestTimedOut)
        let ledger = try AgentCostLedger(directory: directory)
        let client = try makeClient(registry: registry, vault: vault, transport: transport,
                                    directory: directory, costLedger: ledger)
        let executionID = UUID()
        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")],
                                 maxOutputTokens: 128),
                profileID: providerProfile.id, executionID: executionID)
            XCTFail("timeout after dispatch must not be treated as success")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .requestTimedOut)
        }
        let journal = try AgentExecutionJournal(directory: directory)
        let record = await journal.record(executionID)
        XCTAssertEqual(record?.state, .outcomeUnknown)
        let reservation = await ledger.snapshot(scopeID: executionID).first
        XCTAssertEqual(reservation?.state, .unknown)
        XCTAssertGreaterThan(reservation?.reservedMicrosUSD ?? 0, 0)
        let callCount = await transport.callCount()
        XCTAssertEqual(callCount, 1)
    }

    func testSubprocessKillAfterPreparedWaitsForExplicitContinuation() async throws {
        let payload = """
        {"id":"resp_after_resume","status":"completed","model":"test-model",
         "output":[{"type":"message","content":[{"type":"output_text","text":"resumed"}]}]}
        """
        let (directory, profile, registry, vault, transport, _) = try await fixture(
            providerID: "openai", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let executionID = UUID()
        let request = AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "prepared")],
                                       maxOutputTokens: 128)
        let fingerprint = try AgentProviderClient.requestFingerprint(
            request, providerID: "openai", modelID: "test-model")
        try killChildAfterPersisting(directory: directory, executionID: executionID,
            profileID: profile.id, providerID: "openai", modelID: "test-model",
            fingerprint: fingerprint, state: "prepared")

        let recoveredClient = try makeClient(registry: registry, vault: vault,
                                            transport: transport, directory: directory)
        let callCountBeforeAction = await transport.callCount()
        XCTAssertEqual(callCountBeforeAction, 0)
        _ = try await recoveredClient.send(request, profileID: profile.id,
                                           executionID: executionID)
        let callCountAfterAction = await transport.callCount()
        XCTAssertEqual(callCountAfterAction, 1)
    }

    func testSubprocessKillAfterDispatchBecomesUnknownAndNeverResends() async throws {
        let (directory, profile, registry, vault, transport, _) = try await fixture(
            providerID: "openai", modelID: "test-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        defer { try? FileManager.default.removeItem(at: directory) }
        let executionID = UUID()
        let request = AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "dispatching")],
                                       maxOutputTokens: 128)
        let fingerprint = try AgentProviderClient.requestFingerprint(
            request, providerID: "openai", modelID: "test-model")
        try killChildAfterPersisting(directory: directory, executionID: executionID,
            profileID: profile.id, providerID: "openai", modelID: "test-model",
            fingerprint: fingerprint, state: "dispatching")

        let recoveredClient = try makeClient(registry: registry, vault: vault,
                                            transport: transport, directory: directory)
        do {
            _ = try await recoveredClient.send(request, profileID: profile.id,
                                               executionID: executionID)
            XCTFail("a dispatching invocation must become unknown and must not be resent")
        } catch {
            XCTAssertEqual(error as? AgentProviderError,
                           .executionBlocked(.outcomeUnknown))
        }
        let callCount = await transport.callCount()
        XCTAssertEqual(callCount, 0)
    }
}
