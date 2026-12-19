import Foundation
import XCTest
@testable import PackCore
@testable import PackApp

private actor RoomWorkerFixture: RoomWorkerHub {
    enum Source: CaseIterable, Equatable, Sendable {
        case local, handoff, unknownOrigin, noSlot, wrongOperation, wrongRoom, wrongMember, wrongTask
    }
    private let source: Source
    private var operation = ""
    init(source: Source = .local) { self.source = source }
    private(set) var calls: [String] = []
    private(set) var refusal: String?
    private(set) var delivered: String?

    func roomWorkerCall(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        calls.append(name)
        XCTAssertEqual(args["task_id"] as? Int, 19)
        if name != "task_team_api_poll" && name != "task_accept_transfer" {
            XCTAssertEqual(args["claim_token"] as? String, "fixture-lease")
        }
        switch name {
        case "task_team_api_poll":
            operation = try XCTUnwrap(args["operation_id"] as? String)
            return ["room_id": 17, "member_id": 11, "task_id": 19, "action": "accept"]
        case "task_accept_transfer":
            return ["task_id": 19, "claim_token": "fixture-lease"]
        case "task_team_context":
            var result: [String: Any] = [
                "room_id": source == .wrongRoom ? 18 : 17,
                "checkpoint": ["revision": 2, "body": "Continue at B"],
                "summary": ["decided": ["Room decision"], "in_progress": [], "pending": []],
                "review_inputs": [], "quota_exhausted": false, "other_memory": "Never forward"
            ]
            if source != .unknownOrigin { result["transferred_memory"] = source == .handoff ? "Another Mac" : "" }
            if source != .noSlot {
                let slot: [String: Any] = ["operation_id": source == .wrongOperation ? "wrong" : operation,
                                           "member_id": source == .wrongMember ? 12 : 11,
                                           "task_id": source == .wrongTask ? 20 : 19]
                result["local_api_slot"] = slot
            }
            return result
        case "run_start":
            return ["task_id": 19, "status": "running"]
        case "task_block":
            refusal = args["api_quota_rejection"] as? String
            if source != .local {
                XCTAssertNil(args["verified_not_sent"])
                XCTAssertNil(args["api_quota_rejection"])
                XCTAssertNotEqual(args["fail_class"] as? String, "quota")
                XCTAssertTrue((args["reason"] as? String)?.contains("本次未调用官方 API") == true)
            }
        case "task_complete":
            delivered = args["result"] as? String
        default:
            XCTFail("unexpected Hub request")
        }
        return [:]
    }
}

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
    private let delayNanoseconds: UInt64
    private var recorded: AgentHTTPRequest?
    private var calls = 0

    init(response: AgentHTTPResponse, delayNanoseconds: UInt64 = 0) {
        self.response = response
        self.failure = nil
        self.delayNanoseconds = delayNanoseconds
    }

    init(failure: AgentProviderError) {
        self.response = nil
        self.failure = failure
        self.delayNanoseconds = 0
    }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        recorded = request
        calls += 1
        if delayNanoseconds > 0 {
            try await Task.sleep(nanoseconds: delayNanoseconds)
        }
        if let failure { throw failure }
        guard let response else { throw AgentProviderError.invalidHTTPResponse }
        return response
    }

    func lastRequest() -> AgentHTTPRequest? { recorded }
    func callCount() -> Int { calls }
}

private actor StubAgentStreamingTransport: AgentHTTPStreamingTransport {
    let body: Data
    private(set) var requests: [AgentHTTPRequest] = []
    private(set) var stoppedAtTerminal = false

    init(_ body: String) { self.body = Data(body.utf8) }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        XCTFail("a streaming request must use the streaming transport")
        throw AgentProviderError.invalidRequest
    }

    func stream(_ request: AgentHTTPRequest,
                onResponse: @Sendable (AgentHTTPResponse) async throws -> Void,
                onBytes: @Sendable (Data) async throws -> Bool) async throws {
        requests.append(request)
        try await onResponse(.init(statusCode: 200, headers: ["Content-Type": "text/event-stream; charset=utf-8"],
                                   body: Data()))
        for offset in stride(from: 0, to: body.count, by: 3) {
            if try await onBytes(body.subdata(in: offset..<min(offset + 3, body.count))) == false {
                stoppedAtTerminal = true
                return
            }
        }
    }
}

private actor StreamDeltas {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private actor CoordinatorHubFixture {
    private var commands: [String] = []
    private var lostCompletion = true
    private var allowDispatch: Bool
    private let fence = String(repeating: "a", count: 32)

    init(allowDispatch: Bool = true) { self.allowDispatch = allowDispatch }

    func send(_ signed: AgentSignedExecutorCommand) throws -> AgentExecutorCommandReply {
        let object = try JSONSerialization.jsonObject(with: Data(signed.payload.utf8)) as! [String: Any]
        let action = object["action"] as! String
        commands.append(action)
        switch action {
        case "bind": return .init(accepted: true)
        case "claim": return .init(accepted: true, fence: fence)
        case "revalidate": return .init(accepted: allowDispatch)
        case "finish":
            if lostCompletion {
                lostCompletion = false
                throw URLError(.networkConnectionLost)
            }
            return .init(accepted: true, stepStatus: "succeeded")
        default: throw URLError(.badServerResponse)
        }
    }

    func history() -> [String] { commands }
}


private actor RoomASGIFixture: RoomWorkerHub {
    let subprocess: PipeRoomASGI
    let name: String
    init(_ subprocess: PipeRoomASGI, _ name: String) { self.subprocess = subprocess; self.name = name }
    func roomWorkerCall(_ name: String, _ args: [String: Any]) async throws -> [String: Any] {
        try await subprocess.call(actor: self.name, tool: name, arguments: args)
    }
}

private actor PipeRoomASGI {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(directory: URL, python: String) throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("hub", isDirectory: true)
            .appendingPathComponent("test_room_worker_asgi_bridge.py")
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-B", source.path]
        process.currentDirectoryURL = directory
        process.environment = ["HOME": directory.path, "PACK_ROOM_ASGI_READY": "1", "PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    func call(actor: String, tool: String, arguments: [String: Any]) throws -> [String: Any] {
        var request = try JSONSerialization.data(withJSONObject: ["actor": actor, "tool": tool, "args": arguments])
        guard request.count < 65535 else { throw HubError.badResponse("fixture input bound") }
        request.append(10)
        try input.fileHandleForWriting.write(contentsOf: request)
        var response = Data()
        for _ in 0..<65536 {
            guard let bytes = try output.fileHandleForReading.read(upToCount: 1),
                  let byte = bytes.first else { throw HubError.badResponse("fixture child exited") }
            if byte == 10 {
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
                if let failure = object["error"] as? String { throw HubError.toolError(failure) }
                return try XCTUnwrap(object["result"] as? [String: Any])
            }
            response.append(byte)
        }
        throw HubError.badResponse("fixture output bound")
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
        let journal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)
        return (directory, providerProfile, registry, vault, transport, client)
    }

    private func streamingFixture(providerID: String, modelID: String,
                                  events: [String]) async throws
        -> (URL, UUID, AgentProviderClient, StubAgentStreamingTransport, AgentExecutionJournal) {
        let directory = try privateDirectory()
        let providerProfile = profile(providerID: providerID, modelID: modelID)
        let registry = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentStreamingTransport(events.map { "data: \($0)\r\n\r\n" }.joined())
        let journal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal, transport: transport)
        return (directory, providerProfile.id, client, transport, journal)
    }

    @MainActor
    func testRoomWorkerAcceptsTransferAndForwardsOnlyScopedContext() async throws {
        let ok = #"{"id":"fixture","status":"completed","model":"gpt-6.2-sol","service_tier":"default","usage":{"input_tokens":10,"output_tokens":8},"output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Finished B"}]}]}"#
        for (status, body) in [(200, ok), (429, #"{"error":{"code":"insufficient_quota"}}"#),
                               (429, #"{"error":{"code":"rate_limit_exceeded"}}"#)] {
            let response = AgentHTTPResponse(statusCode: status, headers: [:], body: Data(body.utf8))
            let (root, account, registry, vault, transport, _) = try await fixture(
                providerID: "openai", modelID: "gpt-6.2-sol", response: response)
            defer { try? FileManager.default.removeItem(at: root) }
            let client = AgentProviderClient(registry: registry, vault: vault,
                journal: try AgentExecutionJournal(directory: root), costLedger: try AgentCostLedger(directory: root),
                transport: transport)
            let pricing = try XCTUnwrap(AgentModelPricingCatalog.lookup(providerID: "openai", modelID: "gpt-6.2-sol"))
            let target = RoomAPITarget(binding: .init(profileID: account.id, hubURL: "http://127.0.0.1:8877/mcp",
                memberID: 11, memberName: "pack-agent-openai-fixture"), pricing: pricing, displayName: "API")
            let hub = RoomWorkerFixture()
            let batch = RoomAPIBatch(operation: UUID(), roomID: 17, title: "Current task", brief: "Shared objective",
                                     budget: 1_000_000, deadline: Date().addingTimeInterval(120))
            let worker = RoomAPIWorker(target: target, hub: hub, provider: client)
            await worker.watch(batch: batch, taskID: 19, work: "Finish the report", review: false) { true }
            let calls = await hub.calls
            XCTAssertEqual(calls, ["task_team_api_poll", "task_accept_transfer", "task_team_context", "run_start",
                                   status == 200 ? "task_complete" : "task_block"])
            let last = await transport.lastRequest()
            let sent = String(decoding: try XCTUnwrap(last).body, as: UTF8.self)
            for expected in ["Continue at B", "Room decision", "Shared objective", "Finish the report"] {
                XCTAssertTrue(sent.contains(expected))
            }
            XCTAssertFalse(sent.contains("Never forward"))
            XCTAssertFalse(sent.contains("fixture-lease"))
            XCTAssertFalse(sent.contains(batch.operationKey))
            let submitted = await transport.callCount()
            XCTAssertEqual(submitted, 1)
            let refusal = await hub.refusal
            let delivered = await hub.delivered
            XCTAssertEqual(refusal, body.contains("insufficient_quota") ? "insufficient_quota" : nil)
            XCTAssertEqual(delivered, status == 200 ? "Finished B" : nil)
        }
    }

    @MainActor
    func testRoomHandoffAndMissingOrMismatchedSlotNeverAuthorizeAPI() async throws {
        let response = AgentHTTPResponse(statusCode: 429, headers: [:],
            body: Data(#"{"error":{"code":"insufficient_quota"}}"#.utf8))
        let (root, account, registry, vault, transport, _) = try await fixture(
            providerID: "openai", modelID: "gpt-6.2-sol", response: response)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = AgentProviderClient(registry: registry, vault: vault,
            journal: try AgentExecutionJournal(directory: root), costLedger: try AgentCostLedger(directory: root),
            transport: transport)
        let pricing = try XCTUnwrap(AgentModelPricingCatalog.lookup(providerID: "openai", modelID: "gpt-6.2-sol"))
        let target = RoomAPITarget(binding: .init(profileID: account.id, hubURL: "http://127.0.0.1:8877/mcp",
            memberID: 11, memberName: "pack-agent-openai-fixture"), pricing: pricing, displayName: "API")
        let batch = RoomAPIBatch(operation: UUID(), roomID: 17, title: "Current task", brief: "Shared objective",
                                 budget: 1_000_000, deadline: Date().addingTimeInterval(120))
        let transfer = RoomTransfer(id: batch.operationKey, version: 1, title: batch.title, brief: batch.brief,
            memory: "Another Mac", items: [.init(source: 12, work: "Finish", checkpoint: "Draft", review: false)])
        try transfer.validate()
        // Bypass the picker and call the real launch handler. Its gate must
        // reject before connection setup or any invocation of a worker.
        let fakeHub = RoomWorkerFixture()
        let state = AppState()
        do {
            _ = try await state.launchRoomTeam(roomID: 17, title: batch.title, brief: batch.brief,
                work: [.init(member: target.binding.memberName, work: "Finish")], reviewer: nil, delegate: false,
                operation: batch.operation, workers: [.init(target: target, hub: fakeHub, provider: client)],
                budget: batch.budget, transfer: transfer)
            XCTFail("A Mac handoff cannot carry paid workers")
        } catch HubError.toolError(let detail) {
            XCTAssertTrue(detail.contains("跨 Mac"))
        }
        let launchCalls = await fakeHub.calls
        XCTAssertTrue(launchCalls.isEmpty)

        // An already-issued claim from a stale Hub is not a send permit.
        for source in RoomWorkerFixture.Source.allCases where source != .local {
            let hub = RoomWorkerFixture(source: source)
            let worker = RoomAPIWorker(target: target, hub: hub, provider: client)
            await worker.watch(batch: batch, taskID: 19, work: "Finish", review: false) { true }
            let calls = await hub.calls
            XCTAssertEqual(calls, ["task_team_api_poll", "task_accept_transfer", "task_team_context", "task_block"])
        }
        let submissions = await transport.callCount()
        let holds = await client.collaborationCostReservations(scopeID: batch.operation)
        XCTAssertEqual(submissions, 0)
        XCTAssertTrue(holds.isEmpty)
    }


    @MainActor
    func testRealHubRulesThroughSocketFreeASGIBridge() async throws {
        guard ProcessInfo.processInfo.environment["PACK_ROOM_ASGI_READY"] == "1",
              let python = ProcessInfo.processInfo.environment["PACK_FIXTURE_PYTHON"] else {
            throw XCTSkip("Requires the deny-all network harness")
        }
        let openai = "pack-agent-openai-fixture", gemini = "pack-agent-gemini-fixture"
        let work = "Verify synthetic record B"
        let checkpoint = "Synthetic checkpoint A; continue at record B."
        for mode in ["explicit", "generic", "lost"] {
            let dir = try privateDirectory()
            let process = try PipeRoomASGI(directory: dir, python: python)
            do {
                func call(_ actor: String, _ tool: String, _ args: [String: Any] = [:]) async throws -> [String: Any] {
                    try await process.call(actor: actor, tool: tool, arguments: args)
                }
                let native = "checkpoint-fixture"
                for (name, profile) in [("owner", ""), (native, ""), (openai, "Pack API Agent · openai"),
                                        (gemini, "Pack API Agent · gemini-api")] {
                    _ = try await call("dispatcher", "member_register", ["name": name, "profile": profile, "provider": name == native ? "muse" : ""])
                }
                let members = [native, openai, gemini]
                let roomName = "worker-fixture"
                let room = try await call("owner", "room_team_create", ["name": roomName, "member_names": members,
                    "operation_id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()])
                let roomID = try XCTUnwrap(room["room_id"] as? Int)
                let batch = RoomAPIBatch(operation: UUID(), roomID: roomID, title: "Read synthetic checklist",
                                         brief: "One fixture task", budget: 1_000_000,
                                         deadline: Date().addingTimeInterval(100))
                let setup = try await call("owner", "room_team_launch", ["room_id": roomID, "title": batch.title,
                    "brief": batch.brief, "operation_id": batch.operationKey,
                    "lanes": [["member": native, "work": work, "backups": [openai, gemini]]],
                    "api_members": [openai, gemini]])
                let taskIDs = try XCTUnwrap(setup["task_ids"] as? [Int])
                XCTAssertEqual(taskIDs.count, 1)
                let task = try XCTUnwrap(taskIDs.first)
                let poll: [String: Any] = ["room_id": roomID, "task_id": task, "operation_id": batch.operationKey]
                let aWait = try await call(openai, "task_team_api_poll", poll)
                let bWait = try await call(gemini, "task_team_api_poll", poll)
                XCTAssertEqual(aWait["action"] as? String, "wait")
                XCTAssertEqual(bWait["action"] as? String, "wait")
                let nativeClaim = try await call(native, "task_claim", ["task_id": task])
                let nativeToken = try XCTUnwrap(nativeClaim["claim_token"] as? String)
                let saved = try await call(native, "task_team_checkpoint", ["task_id": task, "claim_token": nativeToken,
                    "expected_revision": 0, "body": checkpoint])
                XCTAssertEqual(saved["revision"] as? Int, 1)
                _ = try await call(native, "heartbeat")
                _ = try await call("dispatcher", "member_quota_set", ["member_name": native, "week_used_pct": 100])
                let relay = try await call(native, "task_block", ["task_id": task, "claim_token": nativeToken,
                    "reason": "Fixture checkpoint only", "fail_class": "quota", "verified_not_sent": true])
                XCTAssertEqual(relay["relayed_to"] as? String, openai)
                let aReady = try await call(openai, "task_team_api_poll", poll)
                guard aReady["action"] as? String == "accept" else { throw HubError.badResponse("fixture primary not accepted") }
                let aMember = try XCTUnwrap(aReady["member_id"] as? Int)
                let bMember = try XCTUnwrap(bWait["member_id"] as? Int)

                let aProfile = profile(providerID: "openai", modelID: "gpt-6.2-sol")
                let bProfile = profile(providerID: "gemini-api", modelID: "gemini-4-carbon")
                let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
                let registry = try AgentRegistryStore(directory: dir)
                try await registry.provisionAPIProfile(aProfile, apiKey: fixtureKey, vault: vault)
                try await registry.provisionAPIProfile(bProfile, apiKey: fixtureKey, vault: vault)
                let aRate = try XCTUnwrap(AgentModelPricingCatalog.lookup(providerID: "openai", modelID: "gpt-6.2-sol"))
                let bRate = try XCTUnwrap(AgentModelPricingCatalog.lookup(providerID: "gemini-api", modelID: "gemini-4-carbon"))
                let journal = try AgentExecutionJournal(directory: dir)
                let ledger = try AgentCostLedger(directory: dir)
                let errorBody = mode == "explicit" ? #"{"error":{"code":"insufficient_quota"}}"# :
                    #"{"error":{"code":"rate_limit_exceeded"}}"#
                let aTransport = mode == "lost" ? StubAgentHTTPTransport(failure: .requestTimedOut) :
                    StubAgentHTTPTransport(response: .init(statusCode: 429, headers: [:], body: Data(errorBody.utf8)))
                let ok = #"{"status":"completed","service_tier":"standard","model":"gemini-4-carbon","steps":[{"type":"model_output","content":[{"type":"text","text":"Synthetic B complete"}]}],"usage":{"total_input_tokens":20,"total_output_tokens":9,"total_thought_tokens":5}}"#
                let bTransport = StubAgentHTTPTransport(response: .init(statusCode: 200, headers: [:], body: Data(ok.utf8)))
                func worker(_ name: String, _ member: Int, _ profile: AgentProfile, _ rate: AgentModelPricing,
                            _ transport: StubAgentHTTPTransport) -> RoomAPIWorker {
                    let target = RoomAPITarget(binding: .init(profileID: profile.id,
                        hubURL: "http://127.0.0.1:8794/mcp", memberID: member, memberName: name),
                        pricing: rate, displayName: "Synthetic API")
                    return RoomAPIWorker(target: target, hub: RoomASGIFixture(process, name),
                        provider: AgentProviderClient(registry: registry, vault: vault, journal: journal,
                            costLedger: ledger, transport: transport))
                }
                await worker(openai, aMember, aProfile, aRate, aTransport)
                    .watch(batch: batch, taskID: task, work: work, review: false) { true }
                let aCount = await aTransport.callCount()
                XCTAssertEqual(aCount, 1)
                let bReady = try await call(gemini, "task_team_api_poll", poll)
                guard bReady["action"] as? String == (mode == "explicit" ? "accept" : "stop") else {
                    throw HubError.badResponse("fixture standby returned unexpected action")
                }
                let postA = await ledger.snapshot(scopeID: batch.operation)
                XCTAssertEqual(postA.count, 1)
                XCTAssertEqual(postA.first?.state, .unknown)
                if mode == "explicit" {
                    await worker(gemini, bMember, bProfile, bRate, bTransport)
                        .watch(batch: batch, taskID: task, work: work, review: false) { true }
                    let record = await bTransport.lastRequest()
                    let body = String(decoding: try XCTUnwrap(record).body, as: UTF8.self)
                    XCTAssertTrue(body.contains(checkpoint))
                    XCTAssertFalse(body.contains(batch.operationKey))
                    XCTAssertFalse(body.contains(nativeToken))
                    let retired = try await call(gemini, "task_team_api_poll", poll)
                    XCTAssertEqual(retired["action"] as? String, "stop")
                }
                let bCount = await bTransport.callCount()
                XCTAssertEqual(bCount, mode == "explicit" ? 1 : 0)
                let board = try await call("owner", "task_list", ["room": roomName])
                let rows = try XCTUnwrap(board["tasks"] as? [[String: Any]])
                XCTAssertEqual(rows.compactMap { $0["id"] as? Int }, taskIDs)
                XCTAssertEqual(rows.first?["status"] as? String, mode == "explicit" ? "review" : "blocked")
                let reservations = await ledger.snapshot(scopeID: batch.operation)
                XCTAssertEqual(reservations.count, mode == "explicit" ? 2 : 1)
                XCTAssertEqual(reservations.filter { $0.state == .unknown }.count, 1)
                print("PASS socket-free room worker scenario: \(mode)")
            } catch {
                await process.stop()
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
            await process.stop()
            try FileManager.default.removeItem(at: dir)
        }
    }

    func testRoomQuotaRequiresStructuredRefusal() throws {
        let cases: [(String, String, AgentProviderError)] = [
            ("openai", #"{"error":{"code":"insufficient_quota"}}"#, .quotaRejected("insufficient_quota")),
            ("openai", #"{"error":{"code":"rate_limit_exceeded"}}"#, .rateLimited("openai", retryAfter: nil)),
            ("gemini-api", #"{"error":{"status":"RESOURCE_EXHAUSTED"}}"#, .rateLimited("gemini-api", retryAfter: nil)),
            ("gemini-api", #"{"error":{"status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"RequestsPerDayPerProject"}]}]}}"#, .quotaRejected("daily_quota"))
        ]
        for (provider, body, expected) in cases {
            let response = AgentHTTPResponse(statusCode: 429, headers: [:], body: Data(body.utf8))
            XCTAssertThrowsError(try AgentProviderHTTP.checked(response, providerID: provider)) {
                XCTAssertEqual($0 as? AgentProviderError, expected)
            }
        }
    }

    func testRoomDispatchNeedsFenceAndPreservesBudgetAcrossHandoff() async throws {
        let response = AgentHTTPResponse(statusCode: 429, headers: [:],
            body: Data(#"{"error":{"code":"insufficient_quota"}}"#.utf8))
        let (root, account, registry, vault, transport, _) = try await fixture(
            providerID: "openai", modelID: "gpt-6.2-sol", response: response)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = AgentProviderClient(registry: registry, vault: vault,
            journal: try AgentExecutionJournal(directory: root), costLedger: try AgentCostLedger(directory: root),
            transport: transport)
        let rate = try XCTUnwrap(AgentModelPricingCatalog.lookup(providerID: "openai", modelID: "gpt-6.2-sol"))
        let request = AgentChatRequest(messages: [.init(role: .user, text: "Continue at B")])
        let operation = UUID()
        do {
            _ = try await client.sendRoomWork(request, profileID: account.id, pricing: rate,
                executionID: UUID(), operation: operation, budget: 1_000_000) { throw CancellationError() }
            XCTFail("missing fence")
        } catch is CancellationError {}
        let initialCalls = await transport.callCount()
        XCTAssertEqual(initialCalls, 0)
        do {
            _ = try await client.sendRoomWork(request, profileID: account.id, pricing: rate,
                executionID: UUID(), operation: operation, budget: 1_000_000) {}
            XCTFail("missing quota rejection")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .quotaRejected("insufficient_quota"))
        }
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1)
        let holds = await client.collaborationCostReservations(scopeID: operation)
        XCTAssertTrue(holds.contains { $0.state == .unknown })
    }

    func testVolcengineNonStreamingMapping() async throws {
        let body = #"{"id":"ark_request","model":"fixture-model","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"你好","reasoning_content":"not visible"}}],"usage":{"prompt_tokens":12,"completion_tokens":7,"total_tokens":19},"service_tier":"default"}"#
        let (directory, p, _, _, transport, client) = try await fixture(providerID: "volcengine",
            modelID: "fixture-model", response: .init(statusCode: 200, headers: [:], body: Data(body.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }
        let response = try await client.send(.init(messages: [.init(role: .system, text: "system"),
            .init(role: .user, text: "hello")]), profileID: p.id, executionID: UUID())
        XCTAssertEqual(response.text, "你好")
        XCTAssertEqual(response.usage, .init(inputTokens: 12, outputTokens: 7))
        let recorded = await transport.lastRequest()
        let sent = try XCTUnwrap(recorded)
        XCTAssertEqual(sent.url.absoluteString, "https://ark.cn-beijing.volces.com/api/v3/chat/completions")
        XCTAssertEqual(sent.headers["Authorization"], "Bearer " + fixtureKey)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        XCTAssertEqual(json["max_completion_tokens"] as? Int, 1024)
        XCTAssertEqual(json["service_tier"] as? String, "default")
        XCTAssertEqual(json["stream"] as? Bool, false)
        XCTAssertNil(json["stream_options"])
        XCTAssertFalse(String(decoding: sent.body, as: UTF8.self).contains(fixtureKey))
    }

    private func arkChunk(_ fields: String) -> String {
        "{\"id\":\"ark_stream\",\"model\":\"fixture-model\",\"object\":\"chat.completion.chunk\",\"service_tier\":\"default\",\(fields)}"
    }

    func testVolcengineStreamRequiresDoneAndUsesFinalUsage() async throws {
        let (directory, id, client, transport, journal) = try await streamingFixture(
            providerID: "volcengine", modelID: "fixture-model", events: [
                arkChunk(#""choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"private thought"}}]"#),
                arkChunk(#""choices":[{"index":0,"delta":{"content":"你好"}}]"#),
                arkChunk(#""choices":[{"index":0,"delta":{"content":"！"},"finish_reason":"stop"}]"#),
                arkChunk(#""choices":[],"usage":{"prompt_tokens":12,"completion_tokens":8,"total_tokens":20}"#),
                "[DONE]"
            ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let deltas = StreamDeltas()
        let execution = UUID()
        let request = AgentChatRequest(messages: [.init(role: .user, text: "synthetic")])
        let result = try await client.send(request, profileID: id, executionID: execution) { await deltas.append($0) }
        let preview = await deltas.values
        let record = await journal.record(execution)
        let requests = await transport.requests
        let stopped = await transport.stoppedAtTerminal
        XCTAssertEqual(preview, ["你好", "！"])
        XCTAssertEqual(result.text, "你好！")
        XCTAssertEqual(result.usage, .init(inputTokens: 12, outputTokens: 8))
        XCTAssertEqual(record?.state, .completed)
        XCTAssertTrue(stopped)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(requests.first).body) as? [String: Any])
        XCTAssertEqual(wire["stream"] as? Bool, true)
        XCTAssertEqual((wire["stream_options"] as? [String: Bool])?["include_usage"], true)
        let replay = try await client.send(request, profileID: id, executionID: execution)
        XCTAssertEqual(replay, result)
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testVolcengineInterruptedStreamDoesNotCompleteOrReplay() async throws {
        let (directory, id, client, transport, journal) = try await streamingFixture(
            providerID: "volcengine", modelID: "fixture-model", events: [
                arkChunk(#""choices":[{"index":0,"delta":{"content":"partial"},"finish_reason":"stop"}]"#)
            ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let execution = UUID()
        let request = AgentChatRequest(messages: [.init(role: .user, text: "synthetic")])
        do {
            _ = try await client.send(request, profileID: id, executionID: execution) { _ in }
            XCTFail("stop without DONE is incomplete")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .incompleteResponse("volcengine", status: "stream_interrupted"))
        }
        let record = await journal.record(execution)
        XCTAssertEqual(record?.state, .outcomeUnknown)
        do {
            _ = try await client.send(request, profileID: id, executionID: execution)
            XCTFail("must not resend ambiguous call")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .executionBlocked(.outcomeUnknown))
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testVolcengineHTTPFailuresAndSizeBound() async throws {
        let scenarios: [(Int, Data, AgentProviderError)] = [
            (401, Data(), .authenticationRejected("volcengine")),
            (403, Data(), .authenticationRejected("volcengine")),
            (429, Data(), .rateLimited("volcengine", retryAfter: "30")),
            (302, Data(), .redirectRejected("volcengine")),
            (200, Data(), .emptyResponse("volcengine")),
            (200, Data(repeating: 32, count: 8 * 1024 * 1024 + 1), .responseTooLarge),
            (200, Data(#"{"model":"fixture-model","choices":[]}"#.utf8), .emptyResponse("volcengine"))
        ]
        for (code, body, expected) in scenarios {
            let (directory, profile, _, _, transport, client) = try await fixture(
                providerID: "volcengine", modelID: "fixture-model",
                response: .init(statusCode: code, headers: ["Retry-After": "30", "Location": "https://invalid.example"], body: body))
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                _ = try await client.send(.init(messages: [.init(role: .user, text: "test")]),
                    profileID: profile.id, executionID: UUID())
                XCTFail("must reject invalid response")
            } catch { XCTAssertEqual(error as? AgentProviderError, expected) }
            let count = await transport.callCount()
            XCTAssertEqual(count, 1)
        }
    }

    func testOpenAIStreamPublishesDeltasAndCommitsCanonicalTerminalResponse() async throws {
        let (directory, profileID, client, transport, journal) = try await streamingFixture(
            providerID: "openai", modelID: "gpt-6.2-sol", events: [
                #"{"type":"response.output_text.delta","delta":"你好"}"#,
                #"{"type":"response.output_text.delta","delta":"！"}"#,
                #"{"type":"response.completed","response":{"id":"resp_done","status":"completed","service_tier":"default","output":[{"type":"message","content":[{"type":"output_text","text":"你好！"}]}],"usage":{"input_tokens":12,"output_tokens":7}}}"#
            ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let deltas = StreamDeltas()
        let request = AgentChatRequest(messages: [.init(role: .user, text: "synthetic")])
        let id = UUID()
        let result = try await client.send(request, profileID: profileID, executionID: id) { await deltas.append($0) }
        let preview = await deltas.values
        let requests = await transport.requests
        let stopped = await transport.stoppedAtTerminal
        let record = await journal.record(id)
        let sent = try XCTUnwrap(requests.first)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        XCTAssertEqual(preview, ["你好", "！"])
        XCTAssertEqual(result.text, "你好！")
        XCTAssertEqual(result.usage.outputTokens, 7)
        XCTAssertEqual(record?.state, .completed)
        XCTAssertEqual(wire["stream"] as? Bool, true)
        XCTAssertEqual(wire["store"] as? Bool, false)
        XCTAssertTrue(stopped)
        let replay = try await client.send(request, profileID: profileID, executionID: id)
        let subsequent = await transport.requests.count
        XCTAssertEqual(replay, result)
        XCTAssertEqual(subsequent, 1)
    }

    func testGeminiStreamFiltersThoughtsAndUsesFinalUsage() async throws {
        let (directory, id, client, _, _) = try await streamingFixture(
            providerID: "gemini-api", modelID: "gemini-4-carbon", events: [
                #"{"event_type":"step.start","index":0,"step":{"type":"thought"}}"#,
                #"{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"private thought"}}"#,
                #"{"event_type":"step.stop","index":0}"#,
                #"{"event_type":"step.start","index":1,"step":{"type":"model_output"}}"#,
                #"{"event_type":"step.delta","index":1,"delta":{"type":"text","text":"你好"}}"#,
                #"{"event_type":"step.delta","index":1,"delta":{"type":"text","text":"！"}}"#,
                #"{"event_type":"step.stop","index":1}"#,
                #"{"event_type":"interaction.completed","interaction":{"id":"v1_done","status":"completed","service_tier":"standard","usage":{"total_input_tokens":12,"total_output_tokens":7,"total_thought_tokens":5}}}"#,
                "[DONE]"
            ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let deltas = StreamDeltas()
        let result = try await client.send(.init(messages: [.init(role: .user, text: "synthetic")]),
                                           profileID: id, executionID: UUID()) { await deltas.append($0) }
        let preview = await deltas.values
        XCTAssertEqual(preview, ["你好", "！"])
        XCTAssertEqual(result.text, "你好！")
        XCTAssertEqual(result.usage.outputTokens, 12)
    }

    func testInterruptedStreamPreservesUnknownOutcomeAndDoesNotRetry() async throws {
        let (directory, profileID, client, transport, journal) = try await streamingFixture(
            providerID: "openai", modelID: "gpt-6.2-sol", events: [
                #"{"type":"response.output_text.delta","delta":"partial"}"#, "[DONE]"
            ])
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let request = AgentChatRequest(messages: [.init(role: .user, text: "synthetic")])
        do {
            _ = try await client.send(request, profileID: profileID, executionID: id) { _ in }
            XCTFail("the final provider receipt is required")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .incompleteResponse("openai", status: "stream_interrupted"))
        }
        let record = await journal.record(id)
        XCTAssertEqual(record?.state, .outcomeUnknown)
        do {
            _ = try await client.send(request, profileID: profileID, executionID: id) { _ in }
            XCTFail("an incomplete stream must never dispatch twice")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .executionBlocked(.outcomeUnknown))
        }
        let count = await transport.requests.count
        XCTAssertEqual(count, 1)
    }

    func testWorkspacePreviewAndExplicitApprovalUseSharedLocalJournal() async throws {
        let dir = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let p = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        let secrets = ProviderTestSecretBackend()
        let vault = AgentCredentialVault(backend: secrets)
        let registry = try AgentRegistryStore(directory: dir)
        try await registry.provisionAPIProfile(p, apiKey: fixtureKey, vault: vault)
        let links = try AgentHubMemberBindingStore(directory: dir)
        let hub = "http://127.0.0.1:8794/mcp"
        try await links.insert(.init(profileID: p.id, hubURL: hub, memberID: 5,
                                     memberName: "fixture"), profile: p)
        let journal = try AgentExecutionJournal(directory: dir)
        let ledger = try AgentCostLedger(directory: dir)
        let response = """
        {"id":"resp_workspace","status":"completed","model":"gpt-6.2-sol","output":[{"type":"message","content":[{"type":"output_text","text":"local workspace result"}]}],"service_tier":"default","usage":{"input_tokens":12,"output_tokens":7}}
        """
        let provider = StubAgentHTTPTransport(response: .init(statusCode: 200, headers: [:],
                                                               body: Data(response.utf8)))
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal,
                                         costLedger: ledger, transport: provider)
        let workspace = try AgentCollaborationWorkspace(directory: dir, registry: registry,
            memberBindings: links, vault: vault, journal: journal, client: client,
            secretBackend: secrets)
        let runID = UUID()
        let step: [String: Any] = ["key": "answer", "task_id": 4, "member_id": 5,
            "role": "answer", "after": [String](), "status": "pending"]
        var wire: [String: Any] = ["id": runID.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
            "room_id": 1, "source_message_id": 2, "owner_id": 3, "max_calls": 1,
            "calls_used": 0, "deadline": Date().addingTimeInterval(300).timeIntervalSince1970,
            "status": "active", "mode": "focus", "steps": [step]]
        let preview = try AgentCollaborationPreview(hubURL: hub,
            data: JSONSerialization.data(withJSONObject: wire))
        XCTAssertEqual(preview.runID, runID)
        wire["steps"] = [step, step]
        XCTAssertThrowsError(try AgentCollaborationPreview(hubURL: hub,
            data: JSONSerialization.data(withJSONObject: wire)))
        let request = AgentChatRequest(messages: [.init(role: .user, text: "reviewed locally")])
        let review = try await workspace.review(preview, requests: ["answer": request],
            grants: [:], maxRunMicrosUSD: 500_000)
        XCTAssertEqual(review.steps.first?.profileID, p.id)
        var approvedRequest = request
        approvedRequest.approvedPricing = try XCTUnwrap(AgentModelPricingCatalog.lookup(
            providerID: p.providerID, modelID: try XCTUnwrap(p.modelID)))
        XCTAssertEqual(review.steps.first?.request, approvedRequest)
        let before = try await workspace.localRuns(hubURL: hub)
        let beforeArchive = try await workspace.savedRequests(for: preview)
        XCTAssertNil(beforeArchive)
        let beforeCalls = await provider.callCount()
        XCTAssertTrue(before.isEmpty)
        XCTAssertEqual(beforeCalls, 0)
        let fakeHub = CoordinatorHubFixture()
        do {
            _ = try await workspace.executeApproved(review, pair: { _, _ in },
                transport: { try await fakeHub.send($0) })
            XCTFail("fixture loses completion")
        } catch { XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost) }
        let local = try await workspace.localRuns(hubURL: hub)
        XCTAssertEqual(local.first?.id, runID)
        XCTAssertEqual(local.first?.steps.first?.state, .completed)
        XCTAssertEqual(local.first?.steps.first?.response?.text, "local workspace result")
        let reopened = try AgentCollaborationWorkspace(directory: dir, registry: registry,
            memberBindings: links, vault: vault, journal: journal, client: client, secretBackend: secrets)
        let restored = try await reopened.savedRequests(for: preview)
        XCTAssertEqual(restored, ["answer": approvedRequest])
        let restoredReview = try await reopened.review(preview, requests: try XCTUnwrap(restored),
            grants: [:], maxRunMicrosUSD: 500_000)
        _ = try await reopened.executeApproved(restoredReview, pair: { _, _ in },
            transport: { try await fakeHub.send($0) })
        let calls = await provider.callCount()
        XCTAssertEqual(calls, 1)
        let archiveDirectory = dir.appendingPathComponent("ApprovedRequests")
        let archives = try FileManager.default.contentsOfDirectory(at: archiveDirectory,
            includingPropertiesForKeys: nil)
        XCTAssertEqual(archives.count, 1)
        let file = try XCTUnwrap(archives.first)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(text.contains(fixtureKey))
        XCTAssertTrue(text.contains("reviewed locally"))
        try Data(text.replacingOccurrences(of: "reviewed locally", with: "altered request").utf8).write(to: file)
        do {
            _ = try await reopened.savedRequests(for: preview)
            XCTFail("changed archive must fail the persisted approval check")
        } catch {
            XCTAssertEqual(error as? AgentCollaborationWorkspaceError, .bindingChanged)
        }
        let afterTamper = await provider.callCount()
        XCTAssertEqual(afterTamper, 1)
    }

    func testCoordinatorRecoversLostCompletionWithoutRepeatingModelCall() async throws {
        try await exerciseCoordinator(allowDispatch: true)
    }

    func testCoordinatorBlocksProviderWhenHubRevalidationFails() async throws {
        try await exerciseCoordinator(allowDispatch: false)
    }

    private func exerciseCoordinator(allowDispatch: Bool) async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        let secrets = ProviderTestSecretBackend()
        let vault = AgentCredentialVault(backend: secrets)
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let journal = try AgentExecutionJournal(directory: directory)
        let cost = try AgentCostLedger(directory: directory)
        let response = """
        {"id":"resp_coord","status":"completed","model":"gpt-6.2-sol","output":[{"type":"message","content":[{"type":"output_text","text":"private result"}]}],"service_tier":"default","usage":{"input_tokens":12,"output_tokens":7}}
        """
        let transport = StubAgentHTTPTransport(response: .init(statusCode: 200, headers: [:],
                                                               body: Data(response.utf8)))
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal,
                                         costLedger: cost, transport: transport)
        let hubURL = "http://127.0.0.1:8794/mcp"
        let plan = AgentHubCollaborationPlan(hubURL: hubURL, runID: UUID(), roomID: 1,
            sourceMessageID: 2, ownerID: 3, maxCalls: 1,
            deadline: Date().addingTimeInterval(300),
            steps: [.init(key: "answer", taskID: 4, memberID: 5, role: "answer", after: [])])
        let request = AgentChatRequest(messages: [.init(role: .user, text: "reviewed request")])
        let approval = try AgentCollaborationRequestApproval(profileID: providerProfile.id,
            providerID: "openai", modelID: "gpt-6.2-sol", request: request)
        let store = try AgentCollaborationBindingStore(directory: directory)
        let binding = try await store.prepare(plan, maxRunMicrosUSD: 500_000,
            memberBindings: [.init(profileID: providerProfile.id, hubURL: hubURL,
                                   memberID: 5, memberName: "fixture")],
            requestApprovals: ["answer": approval])
        let auth = try AgentExecutorAuthenticator(hubURL: hubURL, executorID: binding.executorID,
                                                   backend: secrets)
        _ = try await auth.preparePairingPublicKey()
        let fakeHub = CoordinatorHubFixture(allowDispatch: allowDispatch)
        let coordinator = AgentCollaborationCoordinator(store: store, journal: journal, client: client,
            authenticator: auth, transport: { try await fakeHub.send($0) })

        // Changed content must fail before even the metadata bind is sent.
        do {
            let changed = AgentChatRequest(messages: [.init(role: .user, text: "unapproved request")])
            _ = try await coordinator.run(hubURL: hubURL, runID: plan.runID,
                                          requests: ["answer": changed])
            XCTFail("changed content cannot reuse the owner approval")
        } catch {
            XCTAssertEqual(error as? AgentCollaborationCoordinatorError, .approvalMissingOrChanged)
        }
        let beforeCommands = await fakeHub.history()
        let beforeCalls = await transport.callCount()
        XCTAssertTrue(beforeCommands.isEmpty)
        XCTAssertEqual(beforeCalls, 0)

        do {
            _ = try await coordinator.run(hubURL: hubURL, runID: plan.runID,
                                          requests: ["answer": request])
            XCTFail("fixture must reject dispatch or lose completion acknowledgement")
        } catch {
            if allowDispatch {
                XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
            } else {
                XCTAssertEqual(error as? AgentCollaborationCoordinatorError, .authorizationRevoked)
            }
        }
        let firstCalls = await transport.callCount()
        XCTAssertEqual(firstCalls, allowDispatch ? 1 : 0)
        let persisted = await journal.record(binding.steps[0].executionID)
        XCTAssertEqual(persisted?.state, allowDispatch ? .completed : .prepared)
        if allowDispatch {
            let restoredStore = try AgentCollaborationBindingStore(directory: directory)
            let recovered = AgentCollaborationCoordinator(store: restoredStore, journal: journal,
                client: client, authenticator: auth, transport: { try await fakeHub.send($0) })
            let result = try await recovered.run(hubURL: hubURL, runID: plan.runID,
                                                requests: ["answer": request])
            XCTAssertEqual(result[binding.steps[0].executionID]?.text, "private result")
            let recoveredCalls = await transport.callCount()
            XCTAssertEqual(recoveredCalls, 1)
            let history = await fakeHub.history()
            XCTAssertEqual(history, ["bind", "claim", "revalidate", "finish", "bind", "finish"])
        } else {
            let history = await fakeHub.history()
            XCTAssertEqual(history, ["bind", "claim", "revalidate"])
        }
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
          "service_tier": "default",
          "usage": {"input_tokens": 12, "output_tokens": 7}
        }
        """
        let (directory, profile, registry, vault, transport, client) = try await fixture(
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
        XCTAssertEqual(body["service_tier"] as? String, "default")
        XCTAssertEqual(body["prompt_cache_options"] as? [String: String], ["mode": "explicit"])
        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        XCTAssertEqual(input.compactMap { $0["role"] as? String }, ["system", "user"])
        let bodyText = String(decoding: request.body, as: UTF8.self)
        XCTAssertFalse(bodyText.contains(fixtureKey))
    }

    func testSameExecutionIDReplaysCompletedResponseWithoutSecondProviderCall() async throws {
        let payload = """
        {
          "id": "resp_replay_fixture",
          "status": "completed",
          "model": "test-openai-model",
          "output": [
            {"type": "message", "content": [
              {"type": "output_text", "text": "Persisted locally"}
            ]}
          ],
          "service_tier": "default",
          "usage": {"input_tokens": 5, "output_tokens": 3}
        }
        """
        let (directory, profile, registry, vault, transport, client) = try await fixture(
            providerID: "openai", modelID: "test-openai-model",
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: directory) }

        let executionID = UUID()
        let request = AgentChatRequest(
            messages: [AgentChatMessage(role: .user, text: "Persist this response")],
            maxOutputTokens: 128)
        let first = try await client.send(
            request, profileID: profile.id, executionID: executionID)
        let reopenedJournal = try AgentExecutionJournal(directory: directory)
        let reopenedClient = AgentProviderClient(
            registry: registry, vault: vault,
            journal: reopenedJournal, transport: transport)
        let replay = try await reopenedClient.send(
            request, profileID: profile.id, executionID: executionID)

        XCTAssertEqual(first, replay)
        XCTAssertEqual(replay.text, "Persisted locally")
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1)
    }

    func testTransportOutcomeUnknownIsNotRetriedAfterJournalReopen() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = profile(providerID: "openai", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(profile, apiKey: fixtureKey, vault: vault)
        let firstTransport = StubAgentHTTPTransport(
            failure: .requestTimedOut)
        let firstJournal = try AgentExecutionJournal(directory: directory)
        let firstClient = AgentProviderClient(
            registry: registry, vault: vault,
            journal: firstJournal, transport: firstTransport)
        let executionID = UUID()
        let request = AgentChatRequest(
            messages: [AgentChatMessage(role: .user, text: "Do not duplicate me")])

        do {
            _ = try await firstClient.send(
                request, profileID: profile.id, executionID: executionID)
            XCTFail("transport failure must be surfaced")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .requestTimedOut)
        }

        let reopenedJournal = try AgentExecutionJournal(directory: directory)
        let secondTransport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let secondClient = AgentProviderClient(
            registry: registry, vault: vault,
            journal: reopenedJournal, transport: secondTransport)
        do {
            _ = try await secondClient.send(
                request, profileID: profile.id, executionID: executionID)
            XCTFail("unknown outcome must never be resent automatically")
        } catch {
            XCTAssertEqual(
                error as? AgentProviderError,
                .executionBlocked(.outcomeUnknown))
        }
        let firstCalls = await firstTransport.callCount()
        let secondCalls = await secondTransport.callCount()
        XCTAssertEqual(firstCalls, 1)
        XCTAssertEqual(secondCalls, 0)
    }

    func testCancellationAfterDispatchLeavesUnknownOutcomeAndBlocksReplay() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = profile(providerID: "openai", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(profile, apiKey: fixtureKey, vault: vault)
        let slowTransport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()),
            delayNanoseconds: 5_000_000_000)
        let journal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal,
            transport: slowTransport)
        let executionID = UUID()
        let request = AgentChatRequest(
            messages: [AgentChatMessage(role: .user, text: "Cancel after dispatch")])

        let invocation = Task {
            try await client.send(
                request, profileID: profile.id, executionID: executionID)
        }
        for _ in 0..<20 {
            if await slowTransport.callCount() > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let dispatchedCalls = await slowTransport.callCount()
        XCTAssertEqual(dispatchedCalls, 1)
        invocation.cancel()
        do {
            _ = try await invocation.value
            XCTFail("cancelled provider call must not return a response")
        } catch is CancellationError {
            // Expected: the transport observes task cancellation.
        }

        let reopenedJournal = try AgentExecutionJournal(directory: directory)
        let retryTransport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let retryClient = AgentProviderClient(
            registry: registry, vault: vault,
            journal: reopenedJournal, transport: retryTransport)
        do {
            _ = try await retryClient.send(
                request, profileID: profile.id, executionID: executionID)
            XCTFail("a cancelled post-dispatch invocation must not be replayed")
        } catch {
            XCTAssertEqual(
                error as? AgentProviderError,
                .executionBlocked(.outcomeUnknown))
        }
        let retryCalls = await retryTransport.callCount()
        XCTAssertEqual(retryCalls, 0)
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
          "service_tier": "standard",
          "usage": {"total_input_tokens": 20, "total_output_tokens": 9, "total_thought_tokens": 5}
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
        XCTAssertEqual(result.usage, AgentTokenUsage(inputTokens: 20, outputTokens: 14))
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
        XCTAssertEqual(body["service_tier"] as? String, "standard")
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
        let journal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)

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
        let executionJournal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(
            registry: recoveredRegistry, vault: vault,
            journal: executionJournal, transport: transport)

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

    func testClientRejectsUnpricedVolcengineAndInvalidRequest() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let providerProfile = profile(providerID: "volcengine", modelID: "test-model")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(providerProfile, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:], body: Data()))
        let journal = try AgentExecutionJournal(directory: directory)
        let ledger = try AgentCostLedger(directory: directory)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, costLedger: ledger, transport: transport)

        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id, executionID: UUID())
            XCTFail("unpriced provider must be blocked before dispatch")
        } catch {
            XCTAssertEqual(error as? AgentCostBudgetError, .pricingUnavailable(providerID: "volcengine", modelID: "test-model"))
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

    func testProviderClientEnforcesPersistedRunBudgetBeforeSecondDispatch() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let policy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 1_500, maxRunMicrosUSD: 1_200,
            safetyMarginBasisPoints: 15_000)
        var providerProfile = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        providerProfile.budgetPolicy = policy
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(
            providerProfile, apiKey: fixtureKey, vault: vault)
        let payload = """
        {
          "id": "resp_budget_fixture",
          "status": "completed",
          "model": "gpt-6.2-sol",
          "output": [{"type": "message", "content": [
            {"type": "output_text", "text": "budgeted"}
          ]}],
          "service_tier": "default",
          "usage": {"input_tokens": 12, "output_tokens": 7}
        }
        """
        let transport = StubAgentHTTPTransport(
            response: AgentHTTPResponse(statusCode: 200, headers: [:],
                                        body: Data(payload.utf8)))
        let journal = try AgentExecutionJournal(directory: directory)
        let ledger = try AgentCostLedger(directory: directory)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal,
            costLedger: ledger, transport: transport)
        let scopeID = UUID()
        let request = AgentChatRequest(
            messages: [AgentChatMessage(role: .user, text: "x")],
            maxOutputTokens: 16)

        let first = try await client.send(
            request, profileID: providerProfile.id, executionID: UUID(),
            budgetScopeID: scopeID)
        XCTAssertEqual(first.text, "budgeted")

        do {
            _ = try await client.send(
                request, profileID: providerProfile.id, executionID: UUID(),
                budgetScopeID: scopeID)
            XCTFail("second request must be blocked by the shared run budget")
        } catch {
            guard case AgentCostLedgerError.runBudgetExceeded = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1)
        let reservations = await ledger.snapshot(scopeID: scopeID)
        XCTAssertEqual(reservations.count, 1)
        XCTAssertEqual(reservations.first?.state, .settled)
        XCTAssertEqual(reservations.first?.actualMicrosUSD, 94)
    }

    func testGeminiSettlementCountsThoughtsAndPreservesUncertainReservations() async throws {
        let examples: [(String?, String, Int64?)] = [
            ("gemini-4-carbon", #"{"total_input_tokens":20,"total_output_tokens":9,"total_thought_tokens":5}"#, 360),
            ("gemini-4-carbon", #"{"total_input_tokens":20,"total_output_tokens":9,"total_tokens":29}"#, 260),
            ("gemini-4-carbon", #"{"total_input_tokens":20,"total_output_tokens":9,"total_tokens":34}"#, nil),
            ("gemini-4-argon", #"{"total_input_tokens":20,"total_output_tokens":9,"total_tokens":29}"#, nil),
            (nil, #"{"total_input_tokens":20,"total_output_tokens":9,"total_tokens":29}"#, nil)
        ]
        for (reportedModel, usage, expectedCost) in examples {
            let modelField = reportedModel.map { ",\"model\":\"\($0)\"" } ?? ""
            let payload = """
            {"status":"completed","service_tier":"standard"\(modelField),
             "steps":[{"type":"model_output","content":[{"type":"text","text":"fixture"}]}],
             "usage":\(usage)}
            """
            let (dir, profile, registry, vault, transport, _) = try await fixture(
                providerID: "gemini-api", modelID: "gemini-4-carbon",
                response: .init(statusCode: 200, headers: [:], body: Data(payload.utf8)))
            defer { try? FileManager.default.removeItem(at: dir) }
            let ledger = try AgentCostLedger(directory: dir)
            let client = AgentProviderClient(
                registry: registry, vault: vault, journal: try AgentExecutionJournal(directory: dir),
                costLedger: ledger, transport: transport)
            let id = UUID()
            let response = try await client.send(.init(messages: [.init(role: .user, text: "fixture")]),
                                                 profileID: profile.id, executionID: id)
            XCTAssertEqual(response.text, "fixture")
            let reservations = await ledger.snapshot(scopeID: id)
            let reservation = try XCTUnwrap(reservations.first)
            XCTAssertEqual(response.reportedModelID, reportedModel)
            XCTAssertEqual(response.modelID, reportedModel ?? "gemini-4-carbon")
            XCTAssertEqual(reservation.actualMicrosUSD, expectedCost)
            XCTAssertEqual(reservation.state, expectedCost == nil ? .unknown : .settled)
            let replay = try await client.send(.init(messages: [.init(role: .user, text: "fixture")]),
                                               profileID: profile.id, executionID: id)
            XCTAssertEqual(replay.reportedModelID, reportedModel)
            let calls = await transport.callCount()
            XCTAssertEqual(calls, 1)
        }
    }

    func testOpenAIBudgetDeclinesUnpricedContextAndRetainsUnknownTierReservation() async throws {
        let payload = """
        {"status":"completed","service_tier":"priority",
         "output":[{"type":"message","content":[{"type":"output_text","text":"fixture"}]}],
         "usage":{"input_tokens":20,"output_tokens":9}}
        """
        let (dir, profile, registry, vault, transport, _) = try await fixture(
            providerID: "openai", modelID: "gpt-6.2-sol",
            response: .init(statusCode: 200, headers: [:], body: Data(payload.utf8)))
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = try AgentCostLedger(directory: dir)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: try AgentExecutionJournal(directory: dir),
            costLedger: ledger, transport: transport)
        let long = AgentChatRequest(messages: [.init(role: .user, text: String(repeating: "a", count: 272_000))])
        do {
            _ = try await client.send(long, profileID: profile.id, executionID: UUID())
            XCTFail("the short-context price cannot admit this request")
        } catch {
            XCTAssertEqual(error as? AgentCostBudgetError, .pricingContextUnsupported)
        }
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 0)

        let id = UUID()
        let response = try await client.send(.init(messages: [.init(role: .user, text: "fixture")]),
                                             profileID: profile.id, executionID: id)
        XCTAssertEqual(response.text, "fixture")
        let reservations = await ledger.snapshot(scopeID: id)
        let reservation = try XCTUnwrap(reservations.first)
        XCTAssertEqual(reservation.state, .unknown)
        XCTAssertNil(reservation.actualMicrosUSD)
        XCTAssertGreaterThan(reservation.reservedMicrosUSD, 0)
    }

    func testConcurrentDuplicateCannotReleaseInFlightBudget() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var agent = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        agent.budgetPolicy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 1_500, maxRunMicrosUSD: 1_200)
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(agent, apiKey: fixtureKey, vault: vault)
        let transport = StubAgentHTTPTransport(
            failure: .requestTimedOut)
        let journal = try AgentExecutionJournal(directory: directory)
        let ledger = try AgentCostLedger(directory: directory)
        let client = AgentProviderClient(registry: registry, vault: vault,
                                        journal: journal, costLedger: ledger, transport: transport)
        let execution = UUID()
        let scope = UUID()
        let profileID = agent.id
        let request = AgentChatRequest(messages: [.init(role: .user, text: "x")],
                                       maxOutputTokens: 16)
        let attempts = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do {
                        _ = try await client.send(request, profileID: profileID,
                                                  executionID: execution, budgetScopeID: scope)
                        return false
                    } catch { return true }
                }
            }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertEqual(attempts, [true, true])
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1)
        let rows = await ledger.snapshot(scopeID: scope)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.state, .unknown)
        XCTAssertEqual(rows.first?.reservedMicrosUSD, 1107)
    }

    func testLocalDispatcherUsesOneBudgetScopeAcrossSteps() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let agent = profile(providerID: "openai", modelID: "gpt-6.2-sol")
        let vault = AgentCredentialVault(backend: ProviderTestSecretBackend())
        let registry = try AgentRegistryStore(directory: directory)
        try await registry.provisionAPIProfile(agent, apiKey: fixtureKey, vault: vault)
        let payload = """
        {"id":"dispatch-fixture","status":"completed","model":"gpt-6.2-sol",
         "output":[{"type":"message","content":[{"type":"output_text","text":"local"}]}],
         "service_tier":"default","usage":{"input_tokens":12,"output_tokens":7}}
        """
        let transport = StubAgentHTTPTransport(response: .init(
            statusCode: 200, headers: [:], body: Data(payload.utf8)))
        let journal = try AgentExecutionJournal(directory: directory)
        let ledger = try AgentCostLedger(directory: directory)
        let client = AgentProviderClient(registry: registry, vault: vault,
                                        journal: journal, costLedger: ledger, transport: transport)
        let a = UUID(), b = UUID(), scope = UUID()
        let request = AgentChatRequest(messages: [.init(role: .user, text: "x")],
                                       maxOutputTokens: 16)
        let plan = AgentLocalDispatchPlan(
            scopeID: scope, maxRunMicrosUSD: 1_200,
            maxParallel: 2, deadline: Date().addingTimeInterval(10),
            steps: [
                .init(executionID: a, profileID: agent.id, request: request,
                      dependencies: [], allowedDependencyOutputs: []),
                .init(executionID: b, profileID: agent.id, request: request,
                      dependencies: [a], allowedDependencyOutputs: [])
            ])
        do {
            _ = try await AgentLocalDispatcher(client: client).run(plan)
            XCTFail("the second step must not exceed the shared run budget")
        } catch {
            XCTAssertEqual(error as? AgentCostLedgerError,
                           .runBudgetExceeded(reservedMicrosUSD: 94,
                                              requestedMicrosUSD: 1107,
                                              limitMicrosUSD: 1200))
        }
        let calls = await transport.callCount()
        XCTAssertEqual(calls, 1)
        let saved = await journal.record(a)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertEqual(saved?.response?.text, "local")
        let blocked = await journal.record(b)
        XCTAssertEqual(blocked?.state, .prepared)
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
        let journal = try AgentExecutionJournal(directory: directory)
        let client = AgentProviderClient(
            registry: registry, vault: vault, journal: journal, transport: transport)
        do {
            _ = try await client.send(
                AgentChatRequest(messages: [AgentChatMessage(role: .user, text: "Hi")]),
                profileID: providerProfile.id, executionID: UUID())
            XCTFail("redirect must be rejected")
        } catch {
            XCTAssertEqual(error as? AgentProviderError, .redirectRejected("openai"))
        }
    }
}
