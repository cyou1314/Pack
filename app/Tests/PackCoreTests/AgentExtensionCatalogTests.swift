import Foundation
import XCTest
@testable import PackCore

private actor ExtensionGitHubFixture {
    private var files: [String: Data]
    private var currentSHA: String
    private var loseNextReceipt = false
    private(set) var updates = 0

    init() {
        let initial = Data(#"{"schemaVersion":1,"templates":[]}"#.utf8)
        let sha = AgentWorkflowCatalog.gitBlobSHA(initial)
        currentSHA = sha
        files = [sha: initial]
    }

    func loseReceiptOnce() { loseNextReceipt = true }

    func read(_ url: URL) throws -> Data {
        let sha = url == AgentWorkflowCatalog.contentsURL ? currentSHA : url.lastPathComponent
        guard let bytes = files[sha] else { throw AgentWorkflowCatalogError.unavailable }
        return try AgentWorkflowGitHubFixture.envelope(bytes: bytes, sha: sha)
    }

    func update(_ request: URLRequest) throws -> Data {
        XCTAssertEqual(request.url?.host, "api.github.com")
        XCTAssertEqual(request.url?.path, "/repos/cyou1314/Pack/contents/workflows/collaboration.json")
        XCTAssertNil(request.url?.query)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture_github_token_only")
        let body = try XCTUnwrap(request.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["branch"] as? String, "pack-workflows")
        guard json["sha"] as? String == currentSHA else { throw AgentWorkflowCatalogError.conflict }
        let bytes = try XCTUnwrap(Data(base64Encoded: XCTUnwrap(json["content"] as? String)))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("ACTUAL_RUN_INPUT"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("fixture_github_token_only"))
        currentSHA = AgentWorkflowCatalog.gitBlobSHA(bytes)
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
}
