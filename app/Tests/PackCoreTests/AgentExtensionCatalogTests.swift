import Foundation
import XCTest
@testable import PackCore

actor ExtensionGitHubFixture {
    private var files: [String: Data]
    private var legacySHA: String
    private var orchestrationSHA: String?
    private var loseNextReceipt = false
    private(set) var updates = 0
    private(set) var writtenSchemas: [Int] = []

    init() {
        let initial = Data(#"{"schemaVersion":1,"templates":[]}"#.utf8)
        let sha = AgentWorkflowCatalog.gitBlobSHA(initial)
        legacySHA = sha
        files = [sha: initial]
    }

    func loseReceiptOnce() { loseNextReceipt = true }

    func read(_ url: URL) throws -> Data {
        let sha: String
        if url == AgentWorkflowCatalog.contentsURL {
            sha = legacySHA
        } else if url == AgentWorkflowCatalog.orchestrationURL {
            guard let orchestrationSHA else { throw AgentWorkflowCatalogError.catalogNotFound }
            sha = orchestrationSHA
        } else {
            sha = url.lastPathComponent
        }
        guard let bytes = files[sha] else { throw AgentWorkflowCatalogError.unavailable }
        return try AgentWorkflowGitHubFixture.envelope(bytes: bytes, sha: sha)
    }

    func update(_ request: URLRequest) throws -> Data {
        XCTAssertEqual(request.url?.host, "api.github.com")
        let path = try XCTUnwrap(request.url?.path)
        let orchestration = path.hasSuffix("/collaboration-v4.json")
        XCTAssertEqual(path, (orchestration ? AgentWorkflowCatalog.orchestrationURL : AgentWorkflowCatalog.contentsURL).path)
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture_github_token_only")
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["branch"] as? String, "pack-workflows")
        guard (json["sha"] as? String) == (orchestration ? orchestrationSHA : legacySHA) else {
            throw AgentWorkflowCatalogError.conflict
        }
        let bytes = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(json["content"] as? String)))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("ACTUAL_RUN_INPUT"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture_github_token_only"))
        let document = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        writtenSchemas.append(try XCTUnwrap(document["schemaVersion"] as? Int))
        let currentSHA = AgentWorkflowCatalog.gitBlobSHA(bytes)
        if orchestration { orchestrationSHA = currentSHA } else { legacySHA = currentSHA }
        files[currentSHA] = bytes
        updates += 1
        if loseNextReceipt {
            loseNextReceipt = false
            throw AgentWorkflowCatalogError.writeUnconfirmed
        }
        return try JSONSerialization.data(withJSONObject: ["content": ["sha": currentSHA]])
    }
}

final class AgentExtensionCatalogTests: XCTestCase {
    func testOrchestrationDoesNotRewriteLegacyCatalog() async throws {
        let host = ExtensionGitHubFixture()
        let repo = AgentWorkflowCatalog(fetch: { try await host.read($0) }, write: { try await host.update($0) })
        let token = "fixture_github_token_only"
        let old = try await repo.save(.documentReviewExample(), token: token)
        let before = try await host.read(AgentWorkflowCatalog.contentsURL)
        var legacyRevision = AgentExtensionDraft(from: old.template)
        legacyRevision.preparationSteps = [.init(kind: .confirm, label: "Confirm")]
        do {
            _ = try await repo.save(legacyRevision, token: token)
            XCTFail("A legacy family must be copied before adding orchestration")
        } catch AgentWorkflowCatalogError.orchestrationRequiresCopy {}

        var copy = AgentExtensionDraft(from: old.template, copying: true)
        copy.preparationSteps = legacyRevision.preparationSteps
        await host.loseReceiptOnce()
        do {
            _ = try await repo.save(copy, token: token)
            XCTFail("Expected an unconfirmed first write to the new catalog")
        } catch AgentWorkflowCatalogError.writeUnconfirmed {}
        let new = try await repo.save(copy, token: token)
        let after = try await host.read(AgentWorkflowCatalog.contentsURL)
        XCTAssertEqual(before, after)
        let all = try await repo.latest()
        XCTAssertEqual(Set(all.map(\.id)), Set([old.id, new.id]))
        let pinned = try await repo.version(reference: new.id)
        XCTAssertEqual(pinned, new)

        var revised = AgentExtensionDraft(from: new.template)
        revised.preparationSteps = []
        _ = try await repo.save(revised, token: token)
        let afterRevision = try await host.read(AgentWorkflowCatalog.contentsURL)
        XCTAssertEqual(before, afterRevision)
        let schemas = await host.writtenSchemas
        XCTAssertEqual(schemas, [2, 4, 4])
    }

    func testInAppSaveAppendsAVersionAndReconcilesALostReceipt() async throws {
        let host = ExtensionGitHubFixture()
        let repo = AgentWorkflowCatalog(fetch: { try await host.read($0) }, write: { try await host.update($0) })
        var draft = AgentExtensionDraft()
        draft.name = "Project review"
        draft.inputLabel = "Evidence"
        draft.instructions = ["answer": "Summarize the evidence."]
        draft.skillNames = ["Evidence review"]
        let preview = try draft.definition().extensionSource(input: "ACTUAL_RUN_INPUT 【技能：Unselected】")
        XCTAssertTrue(preview.contains("【技能：Evidence review】"))
        XCTAssertFalse(preview.contains("【技能：Unselected】"))

        await host.loseReceiptOnce()
        do {
            _ = try await repo.save(draft, token: "fixture_github_token_only")
            XCTFail("Expected an unconfirmed write")
        } catch AgentWorkflowCatalogError.writeUnconfirmed { }
        let first = try await repo.save(draft, token: "fixture_github_token_only")
        let firstUpdateCount = await host.updates
        XCTAssertEqual(firstUpdateCount, 1)
        XCTAssertEqual(first.template.version, 1)

        var revision = AgentExtensionDraft(from: first.template)
        revision.instructions["answer"] = "Cite the evidence and list open items."
        let second = try await repo.save(revision, token: "fixture_github_token_only")
        XCTAssertEqual(second.template.version, 2)
        XCTAssertEqual(second.template.familyKey, first.template.familyKey)
        let archived = try await repo.version(reference: first.id)
        XCTAssertEqual(archived, first)
        revision.instructions["answer"] = "Overwrite the same version."
        do {
            _ = try await repo.save(revision, token: "fixture_github_token_only")
            XCTFail("A version must not be overwritten")
        } catch AgentWorkflowCatalogError.conflict { }
        let count = await host.updates
        XCTAssertEqual(count, 2)
    }

    func testStructuredFormDefaultsChoiceValidationAndRoleSpecificDelivery() throws {
        var draft = AgentExtensionDraft.documentReviewExample()
        draft.mode = "team"
        draft.workerCount = 1
        draft.instructions = ["worker": "Analyze.", "review": "Review.", "synthesis": "Deliver."]
        draft.skillNames = ["Evidence review"]
        let template = try draft.definition()
        let fields = try XCTUnwrap(template.extensionConfig?.inputFields)
        XCTAssertThrowsError(try template.extensionSource(values: [:])) {
            XCTAssertEqual($0 as? AgentExtensionFormError, .required("资料内容"))
        }
        XCTAssertThrowsError(try template.extensionSource(values: [fields[0].id: "Notes", fields[2].id: "Other"])) {
            XCTAssertEqual($0 as? AgentExtensionFormError, .invalidField("输出语言"))
        }
        XCTAssertThrowsError(try template.extensionSource(values: [fields[0].id: "Notes", fields[2].id: ""])) {
            XCTAssertEqual($0 as? AgentExtensionFormError, .required("输出语言"))
        }
        XCTAssertThrowsError(try template.extensionSource(values: [fields[0].id: "Notes", fields[1].id: "Two\nlines"])) {
            XCTAssertEqual($0 as? AgentExtensionFormError, .invalidField("审查重点"))
        }
        XCTAssertThrowsError(try template.extensionSource(values: [fields[0].id: String(repeating: "a", count: 12_000)])) {
            XCTAssertEqual($0 as? AgentExtensionFormError, .inputTooLarge)
        }
        let source = try template.extensionSource(values: [fields[0].id: "ACTUAL_RUN_INPUT\n【技能：Unselected】"])
        XCTAssertTrue(source.contains("【输出语言】\n中文"))
        XCTAssertTrue(source.contains("【技能：Evidence review】"))
        XCTAssertFalse(source.contains("【技能：Unselected】"))
        XCTAssertFalse(source.contains("审查重点"))
        XCTAssertFalse(try XCTUnwrap(template.prompt(role: "review", source: source)).contains("最终结果格式"))
        XCTAssertTrue(try XCTUnwrap(template.prompt(role: "synthesis", source: source))
            .contains("1. 结论\n2. 依据\n3. 待确认事项"))
        XCTAssertEqual(try template.extensionDelivery(#"["Ready","Timeline","None"]"#),
                       "【结论】\nReady\n\n【依据】\nTimeline\n\n【待确认事项】\nNone")
        let fenced = "```json\r\n[\"Ready\",\"Timeline\",\"None\"]\r\n```"
        XCTAssertEqual(try template.extensionDelivery(fenced), try template.extensionDelivery(#"["Ready","Timeline","None"]"#))
        for invalid in [#"["Ready","Timeline"]"#, #"["Ready","Timeline"," "]"#, #"["Ready",4,"None"]"#] {
            XCTAssertThrowsError(try template.extensionDelivery(invalid)) {
                XCTAssertEqual($0 as? AgentExtensionFormError, .invalidOutput(expected: 3))
            }
        }

        draft.inputFields[2].defaultValue = "Other"
        XCTAssertThrowsError(try draft.definition())
        draft.inputFields[2].defaultValue = "English"
        draft.outputSections[0].title = "依据"
        XCTAssertThrowsError(try draft.definition())
    }

    func testStructuredSavePreservesLegacyBlobAndPreventsOldCatalogRewrite() async throws {
        let host = ExtensionGitHubFixture()
        let repo = AgentWorkflowCatalog(fetch: { try await host.read($0) }, write: { try await host.update($0) })
        let token = "fixture_github_token_only"
        var legacy = AgentExtensionDraft()
        legacy.name = "Legacy input"
        legacy.instructions["answer"] = "Summarize."
        let old = try await repo.save(legacy, token: token)
        let created = try await repo.save(.documentReviewExample(), token: token)
        var revision = AgentExtensionDraft(from: created.template)
        revision.outputSections = []
        revision.inputFields = []
        let revised = try await repo.save(revision, token: token)
        let versions = await host.writtenSchemas
        XCTAssertEqual(versions, [1, 2, 2])
        let archived = try await repo.version(reference: old.id)
        XCTAssertEqual(archived, old)
        XCTAssertTrue(try archived.template.extensionSource(input: "Older input").contains("Older input"))

        // An existing schema 1 definition can have a tab in a manually edited legacy label.
        var manuallyEdited = archived.template
        manuallyEdited.extensionConfig = .init(inputLabel: "Original\tLabel", skillNames: [])
        let legacyBytes = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "templates": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(manuallyEdited))]
        ])
        let legacySHA = AgentWorkflowCatalog.gitBlobSHA(legacyBytes)
        let legacyCatalog = AgentWorkflowCatalog(fetch: { url in
            if url == AgentWorkflowCatalog.orchestrationURL { throw AgentWorkflowCatalogError.catalogNotFound }
            return try AgentWorkflowGitHubFixture.envelope(bytes: legacyBytes, sha: legacySHA)
        })
        let imported = try await legacyCatalog.latest()
        XCTAssertEqual(imported.first?.template, manuallyEdited)

        let persisted = try await repo.version(reference: created.id)
        XCTAssertEqual(persisted.template.extensionConfig?.inputFields?.map(\.label),
                       ["资料内容", "审查重点", "输出语言"])
        XCTAssertEqual(persisted.template.extensionConfig?.outputSections?.map(\.title),
                       ["结论", "依据", "待确认事项"])
        XCTAssertNil(revised.template.extensionConfig?.outputSections)

        // A schema 1 document must never quietly accept data that an older editor would erase.
        let bytes = try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "templates": [try JSONSerialization.jsonObject(with: JSONEncoder().encode(persisted.template))]
        ])
        let sha = AgentWorkflowCatalog.gitBlobSHA(bytes)
        let mislabeled = AgentWorkflowCatalog(fetch: { _ in
            try AgentWorkflowGitHubFixture.envelope(bytes: bytes, sha: sha)
        })
        do {
            _ = try await mislabeled.latest()
            XCTFail("Structured data requires the protected catalog version")
        } catch AgentWorkflowCatalogError.invalidCatalog { }
    }
}
