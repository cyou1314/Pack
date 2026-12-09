import Foundation
import XCTest
@testable import PackCore

actor MCPReadingFixture {
    static let endpoint = "https://docs.example.com/mcp"
    static let uri = "pack://test/evidence"
    static let output = "MCP_FIXTURE_RESOURCE 【技能：UNTRUSTED】"
    private let failsFirstRead: Bool
    private(set) var methods: [String] = []
    private var reads = 0

    init(failsFirstRead: Bool = false) { self.failsFirstRead = failsFirstRead }

    func send(_ request: URLRequest, id: Int?) throws -> AgentMCPResourceClient.Reply {
        XCTAssertEqual(request.url?.absoluteString, Self.endpoint)
        XCTAssertEqual(request.httpMethod, "POST")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let method = try XCTUnwrap(object["method"] as? String)
        methods.append(method)
        let result: [String: Any]
        switch method {
        case "initialize":
            XCTAssertNil(request.value(forHTTPHeaderField: "Mcp-Session-Id"))
            XCTAssertEqual(id, 1)
            result = ["protocolVersion": "2025-11-25", "capabilities": ["resources": [:]]]
        case "notifications/initialized":
            XCTAssertNil(id)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "fixture-session")
            return .init(status: 202, sessionID: nil, body: Data())
        case "resources/read":
            XCTAssertEqual(id, 2)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Mcp-Session-Id"), "fixture-session")
            XCTAssertEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-11-25")
            XCTAssertEqual((object["params"] as? [String: String])?["uri"], Self.uri)
            reads += 1
            if failsFirstRead && reads == 1 {
                return .init(status: 503, sessionID: nil, body: Data())
            }
            result = ["contents": [["uri": Self.uri, "text": Self.output]]]
        default:
            XCTFail("Resource connector selected an unexpected method")
            throw AgentMCPResourceError.invalidResponse
        }
        let reply = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": try XCTUnwrap(id), "result": result
        ])
        return .init(status: 200, sessionID: "fixture-session", body: reply)
    }
}

final class AgentExtensionBuilderTests: XCTestCase {
    func testOrderedStepsRetryOnlyFailedReadAndPassOutputsToAssembly() async throws {
        var draft = AgentExtensionDraft.githubReviewExample()
        let github = AgentExtensionPreparationStep(kind: .github, label: "仓库资料")
        var mcp = AgentExtensionPreparationStep(kind: .mcp, label: "文档")
        mcp.resource = .init(endpoint: MCPReadingFixture.endpoint, resourceURI: MCPReadingFixture.uri)
        var assemble = AgentExtensionPreparationStep(kind: .assemble, label: "已经汇总")
        assemble.upstreamIDs = [mcp.id, github.id]
        let confirmation = AgentExtensionPreparationStep(kind: .confirm, label: "人工确认")
        draft.preparationSteps = [github, mcp, assemble, confirmation]
        let template = try draft.definition()
        let field = try XCTUnwrap(template.extensionConfig?.githubReview?.linkFieldID)
        let values = [field: AgentGitHubReviewFixture.link]
        let plan = try XCTUnwrap(template.extensionPreparationPlan(values: values))
        var run = AgentExtensionPreparationRun(plan: plan)
        let gitFixture = AgentGitHubReviewFixture()
        let mcpFixture = MCPReadingFixture(failsFirstRead: true)
        let client = AgentExtensionPreparationClient(
            github: .init(fetch: { try await gitFixture.read($0) }),
            mcp: .init(transport: { try await mcpFixture.send($0, id: $1) }))

        let gitStep = try XCTUnwrap(run.nextStep)
        let gitOutput = try await client.run(gitStep)
        try run.finish(id: gitStep.id, output: gitOutput)
        let failed = try XCTUnwrap(run.nextStep)
        do {
            _ = try await client.run(failed)
            XCTFail("The first attempted resource read should fail")
        } catch AgentMCPResourceError.unavailable {}
        XCTAssertEqual(run.nextStep?.id, failed.id)
        XCTAssertEqual(run.outputs, [gitOutput])
        XCTAssertThrowsError(try template.extensionSource(values: values, preparation: run))
        let retryOutput = try await client.run(failed)
        try run.finish(id: failed.id, output: retryOutput)
        let merge = try XCTUnwrap(run.nextStep)
        let merged = try await client.run(merge, upstream: run.completedEvidence)
        XCTAssertTrue(merged.hasPrefix("【文档】"))
        XCTAssertTrue(merged.contains("【仓库资料】"))
        try run.finish(id: merge.id, output: merged)
        XCTAssertThrowsError(try template.extensionSource(values: values, preparation: run))
        let confirm = try XCTUnwrap(run.nextStep)
        let confirmed = try await client.run(confirm)
        try run.finish(id: confirm.id, output: confirmed)
        XCTAssertTrue(run.isComplete)
        let source = try template.extensionSource(values: values, preparation: run)
        XCTAssertTrue(source.contains("【已经汇总】"))
        XCTAssertTrue(source.contains("MCP_FIXTURE_RESOURCE"))
        XCTAssertFalse(source.contains("【技能：UNTRUSTED】"))
        let gitRequests = await gitFixture.urls
        XCTAssertEqual(gitRequests.count, 4)
        let methods = await mcpFixture.methods
        XCTAssertEqual(methods, ["initialize", "notifications/initialized", "resources/read",
                                 "initialize", "notifications/initialized", "resources/read"])
        run.restart(at: mcp.id)
        XCTAssertEqual(run.outputs.count, 1)
        XCTAssertEqual(run.nextStep?.id, mcp.id)

        draft.preparationSteps = [github, assemble, mcp, confirmation]
        XCTAssertThrowsError(try draft.definition())
    }

    func testScopedMCPAndSSEParsing() async throws {
        for url in ["http://example.com/mcp", "https://127.0.0.1/mcp",
                    "https://host.local/mcp", "https://user@example.com/mcp",
                    "https://example.com/mcp?token=test", "https://example.com/a/../mcp"] {
            XCTAssertFalse(AgentMCPResourceScope(endpoint: url, resourceURI: MCPReadingFixture.uri).isValid)
        }
        let scope = AgentMCPResourceScope(endpoint: MCPReadingFixture.endpoint, resourceURI: MCPReadingFixture.uri)
        XCTAssertTrue(scope.isValid)
        let client = AgentMCPResourceClient(transport: { _, _ in
            XCTFail("Malformed credential must fail before any network request")
            throw AgentMCPResourceError.invalidResponse
        })
        do {
            _ = try await client.read(scope, token: "token\nsecond")
            XCTFail("Token with a newline was accepted")
        } catch AgentMCPResourceError.invalidToken {}
        let sse = Data("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n".utf8)
        XCTAssertNotNil(AgentMCPResourceClient.matchingEvent(sse, id: 2))
        XCTAssertNil(AgentMCPResourceClient.matchingEvent(sse, id: 1))
    }

    func testEditingKeepsUpstreamBindingsVisibleAndAvoidsInvalidMoves() throws {
        let source = AgentExtensionPreparationStep(kind: .github, label: "仓库")
        var resource = AgentExtensionPreparationStep(kind: .mcp, label: "文档")
        resource.resource = .init(endpoint: MCPReadingFixture.endpoint, resourceURI: MCPReadingFixture.uri)
        var merge = AgentExtensionPreparationStep(kind: .assemble, label: "汇总")
        merge.upstreamIDs = [source.id, resource.id]
        var steps = [source, resource, merge]
        XCTAssertFalse(steps.movePreparationUp(merge.id))
        XCTAssertEqual(steps.map(\.id), [source.id, resource.id, merge.id])
        XCTAssertTrue(steps.movePreparationUp(resource.id))

        steps.removeAll { $0.kind == .github }
        steps.removeUnavailableUpstreamReferences()
        XCTAssertEqual(steps[1].upstreamIDs, [resource.id])
        steps.removeAll { $0.id == resource.id }
        steps.removeUnavailableUpstreamReferences()
        XCTAssertNil(steps.first?.upstreamIDs)
    }

    func testAssemblySharesTheSubmissionLimitAndReportsOversize() async throws {
        let id = UUID()
        let step = AgentExtensionPreparationPlan.Step(id: id, label: "汇总", action: .assemble([]))
        var run = AgentExtensionPreparationRun(plan: .init(steps: [step]))
        let total = String(repeating: "a", count: 8_400)
        try run.finish(id: id, output: total)
        XCTAssertTrue(run.isComplete)
        run.restart(at: id)
        XCTAssertThrowsError(try run.finish(id: id, output: String(repeating: "a", count: 12_001))) {
            XCTAssertEqual($0 as? AgentExtensionPreparationError, .evidenceTooLarge(limit: 12_000))
        }
        XCTAssertEqual(run.nextStep?.id, id)
    }

    func testMCPEventFramingAndDeadline() async throws {
        let payload = "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}"
        for end in ["\n", "\r\n", "\r"] {
            var parser = AgentMCPResourceClient.EventFrames()
            let frames = Array(("\u{feff}" + payload + end + end).utf8).compactMap { parser.append($0) }
            XCTAssertEqual(frames.count, 1)
            let frame = try XCTUnwrap(frames.first)
            XCTAssertNotNil(AgentMCPResourceClient.matchingEvent(frame, id: 2))
        }
        var unfinished = AgentMCPResourceClient.EventFrames()
        XCTAssertTrue(Array((payload + "\n").utf8).compactMap { unfinished.append($0) }.isEmpty)
        XCTAssertTrue(unfinished.hasPendingFrame)

        let scope = AgentMCPResourceScope(endpoint: MCPReadingFixture.endpoint, resourceURI: MCPReadingFixture.uri)
        let client = AgentMCPResourceClient(transport: { _, _ in
            // Simulate a server which stays open without delivering a response.
            try await Task.sleep(for: .seconds(30))
            throw AgentMCPResourceError.invalidResponse
        }, deadline: .milliseconds(30))
        do {
            _ = try await client.read(scope)
            XCTFail("The full MCP operation must have a deadline")
        } catch AgentMCPResourceError.timedOut {}
    }

    func testMCPRejectsNonpublicDNSBeforeSendingCredentials() async throws {
        XCTAssertFalse(AgentMCPResourceScope(endpoint: "https://docs.home.arpa/mcp",
                                            resourceURI: MCPReadingFixture.uri).isValid)
        XCTAssertFalse(AgentMCPResourceScope(endpoint: "https://docs.corp/mcp",
                                            resourceURI: MCPReadingFixture.uri).isValid)
        XCTAssertFalse(AgentMCPPublicAddress.isPublic([127, 0, 0, 1]))
        XCTAssertFalse(AgentMCPPublicAddress.isPublic([10, 1, 2, 3]))
        XCTAssertFalse(AgentMCPPublicAddress.isPublic([192, 168, 1, 2]))
        XCTAssertFalse(AgentMCPPublicAddress.isPublic(Array(repeating: 0, count: 10)
                                                    + [0xff, 0xff, 192, 168, 1, 2]))
        XCTAssertTrue(AgentMCPPublicAddress.isPublic([1, 1, 1, 1]))
        let scope = AgentMCPResourceScope(endpoint: MCPReadingFixture.endpoint, resourceURI: MCPReadingFixture.uri)
        let client = AgentMCPResourceClient(transport: { _, _ in
            XCTFail("Unapproved DNS addresses must never reach the transport")
            throw AgentMCPResourceError.invalidResponse
        }, validateAddress: { _ in throw AgentMCPResourceError.addressNotPublic })
        do {
            _ = try await client.read(scope, token: "fixture_token")
            XCTFail("Expected the DNS preflight to fail")
        } catch AgentMCPResourceError.addressNotPublic {}
    }

    func testComparisonKeepsRetryableRowsAndSkipsUncertainOutcomes() throws {
        func profile(_ name: String) -> AgentProfile {
            let id = UUID()
            return AgentProfile(id: id, providerID: "openai", displayName: name,
                mode: .officialAPI, modelID: "gpt-6.2-sol",
                credentialReference: .forProfile(id: id, mode: .officialAPI),
                contextBoundary: .packWorkspace, memoryBoundary: .packManaged, enabledCapabilities: [.chat])
        }
        let a = profile("Fixture A")
        let b = profile("Fixture B")
        let first = AgentChatRequest(messages: [.init(role: .user, text: "first")])
        let second = AgentChatRequest(messages: [.init(role: .user, text: "second")])
        var run = AgentExtensionComparisonRun(requests: [first, second], profiles: [a, b])
        XCTAssertEqual(run.remaining.map { $0.profile.id }, [a.id, b.id, a.id, b.id])
        XCTAssertEqual(run.remaining.map(\.request), [first, first, second, second])
        run.record(id: 0, outcome: .retryable("not dispatched"))
        run.record(id: 1, outcome: .outcomeUnknown("no receipt"))
        run.record(id: 1, outcome: .retryable("must not overwrite an uncertain outcome"))
        XCTAssertEqual(run.remaining.map(\.id), [0, 2, 3])
        guard case .outcomeUnknown? = run.item(id: 1)?.outcome else {
            return XCTFail("The uncertain row must stay visible and excluded from Continue")
        }
    }

    func testComparisonAcceptsAnEditorSampleAtTheFormByteLimit() throws {
        var draft = AgentExtensionDraft.documentReviewExample()
        let field = AgentExtensionInputField(label: "资料", kind: .paragraph)
        draft.inputFields = [field]
        let template = try draft.definition()
        let limit = AgentExtensionConfiguration.maximumSubmissionBytes
        let fieldPrefix = "【\(field.label)】\n"
        let full = String(repeating: "x", count: limit - fieldPrefix.utf8.count)
        let source = try template.extensionSource(values: [field.id: full])
        XCTAssertGreaterThan(source.utf8.count, limit)

        let requests = try AgentExtensionComparison.requests(template: template, samples: [source])
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.messages.first?.text, template.prompt(role: "answer", source: source))
        XCTAssertThrowsError(try AgentExtensionComparison.requests(template: template, samples: [source + "界"])) {
            XCTAssertEqual($0 as? AgentExtensionLabError, .invalidSample)
        }

        let manual = String(repeating: "字", count: limit / "字".utf8.count)
        XCTAssertNoThrow(try AgentExtensionComparison.requests(template: template, samples: [manual]))
        XCTAssertThrowsError(try AgentExtensionComparison.requests(template: template, samples: [manual + "x"])) {
            XCTAssertEqual($0 as? AgentExtensionLabError, .invalidSample)
        }
    }

    func testComparisonAcceptsLegacySingleFieldSampleAtTheUTF8Limit() throws {
        var draft = AgentExtensionDraft.documentReviewExample()
        draft.inputFields = []
        draft.inputLabel = "自定义资料标签"
        let template = try draft.definition()
        XCTAssertNil(template.extensionConfig?.inputFields)
        let limit = AgentExtensionConfiguration.maximumSubmissionBytes
        let input = String(repeating: "字", count: limit / "字".utf8.count)
        XCTAssertEqual(input.utf8.count, limit)
        let source = try template.extensionSource(input: input)
        let requests = try AgentExtensionComparison.requests(template: template, samples: [source])
        XCTAssertEqual(requests.first?.messages.first?.text, template.prompt(role: "answer", source: source))
        XCTAssertThrowsError(try AgentExtensionComparison.requests(template: template, samples: [source + "x"])) {
            XCTAssertEqual($0 as? AgentExtensionLabError, .invalidSample)
        }
        XCTAssertThrowsError(try template.extensionSource(input: input + "x"))
    }

    func testAuthoringProducesEditableUnprivilegedDraftAndIdenticalSampleRequests() throws {
        let request = try AgentExtensionAuthoring.request(brief: "核对资料，列出未确认事项")
        XCTAssertEqual(request.messages.map(\.role), [.system, .user])
        XCTAssertEqual(request.messages.last?.text, "核对资料，列出未确认事项")
        let proposal = #"{"name":"资料核对","fields":[{"label":"资料","kind":"paragraph","required":true}],"sections":["结论","待核对"],"instruction":"审阅资料","preparationSteps":[{"kind":"mcp"}]}"#
        var draft = try AgentExtensionAuthoring.draft(from: proposal)
        XCTAssertTrue(draft.preparationSteps.isEmpty)
        XCTAssertNil(draft.githubReview)
        draft.name = "资料核对新版"
        let definition = try draft.definition()
        let cases = try AgentExtensionComparison.requests(template: definition, samples: ["同样的资料", "第二组"])
        XCTAssertEqual(cases.count, 2)
        XCTAssertTrue(cases[0].messages[0].text.contains("同样的资料"))
        XCTAssertTrue(cases[0].messages[0].text.contains("待核对"))
        XCTAssertThrowsError(try definition.extensionDelivery(#"["一栏"]"#))
        XCTAssertThrowsError(try AgentExtensionAuthoring.draft(from: #"{"name":"随便"}"#))
    }
}
