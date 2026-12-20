import Foundation
import XCTest
@testable import PackCore

struct AgentWorkflowGitHubFixture {
    private struct Document: Encodable {
        let schemaVersion = 1
        let templates: [AgentWorkflowTemplate]
    }

    let catalog: AgentWorkflowCatalog
    let originalCompareReference: String

    init() throws {
        let compareID = try XCTUnwrap(UUID(uuidString: "aded7a09-4a73-4f4e-b4bb-6a69edb7ae26"))
        let teamID = try XCTUnwrap(UUID(uuidString: "51ff6fd8-6d34-4e9f-b167-a9f3cbb4ac29"))
        let team = AgentWorkflowTemplate(familyID: teamID, version: 1, name: "Review fixture",
            mode: "team", workerCount: 1, instructions: [
                "worker": "Write a draft.", "review": "Review the evidence.", "synthesis": "Prepare the result."
            ], budgetMicrosUSD: 500_000)
        let first = AgentWorkflowTemplate(familyID: compareID, version: 1, name: "Compare fixture",
            mode: "compare", workerCount: 1, instructions: [
                "independent-analysis": "Find differences.", "synthesis": "Summarize with supporting references."
            ], budgetMicrosUSD: 500_000)
        let current = AgentWorkflowTemplate(familyID: compareID, version: 2, name: "Compare fixture",
            mode: first.mode, workerCount: first.workerCount, instructions: [
                "independent-analysis": "Find differences and check source dates.",
                "synthesis": "Summarize with source dates."
            ], budgetMicrosUSD: 650_000)

        let encoder = JSONEncoder()
        let earliest = try encoder.encode(Document(templates: [first, team]))
        let latest = try encoder.encode(Document(templates: [current, team]))
        let oldSHA = AgentWorkflowCatalog.gitBlobSHA(earliest)
        let newSHA = AgentWorkflowCatalog.gitBlobSHA(latest)
        let oldResponse = try Self.envelope(bytes: earliest, sha: oldSHA)
        let newResponse = try Self.envelope(bytes: latest, sha: newSHA)
        originalCompareReference = "\(first.id)@\(oldSHA)"
        catalog = AgentWorkflowCatalog { url in
            if url == AgentWorkflowCatalog.contentsURL { return newResponse }
            if url == AgentWorkflowCatalog.orchestrationURL { throw AgentWorkflowCatalogError.catalogNotFound }
            if url.lastPathComponent == oldSHA { return oldResponse }
            if url.lastPathComponent == newSHA { return newResponse }
            throw AgentWorkflowCatalogError.unavailable
        }
    }

    static func envelope(bytes: Data, sha: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "sha": sha, "size": bytes.count, "encoding": "base64", "content": bytes.base64EncodedString()
        ])
    }
}

final class AgentWorkflowCatalogTests: XCTestCase {
    func testPublicThrottleIsSpecificToUnauthenticatedListing() throws {
        for url in [AgentWorkflowCatalog.contentsURL, AgentWorkflowCatalog.orchestrationURL] {
            func check(_ status: Int, remaining: String?, method: String = "GET",
                       token: Bool = false, at target: URL? = nil) throws -> Bool {
                let u = target ?? url
                var request = URLRequest(url: u)
                request.httpMethod = method
                if token { request.setValue("Bearer test-fixture", forHTTPHeaderField: "Authorization") }
                let response = try XCTUnwrap(HTTPURLResponse(url: u, statusCode: status, httpVersion: nil,
                    headerFields: remaining.map { ["X-RateLimit-Remaining": $0] }))
                return AgentWorkflowCatalog.isPublicListingThrottle(request, response)
            }
            XCTAssertTrue(try check(403, remaining: "0"))
            XCTAssertTrue(try check(429, remaining: nil))
            XCTAssertFalse(try check(403, remaining: "1"))
            XCTAssertFalse(try check(403, remaining: nil))
            XCTAssertFalse(try check(404, remaining: "0"))
            XCTAssertFalse(try check(200, remaining: "0"))
            XCTAssertFalse(try check(429, remaining: "0", method: "PUT"))
            XCTAssertFalse(try check(403, remaining: "0", token: true))
            XCTAssertFalse(try check(429, remaining: nil,
                at: try XCTUnwrap(URL(string: "https://example.invalid/catalog"))))
        }
    }

    func testShippedSampleIsPinnedAndNamesOnly() {
        XCTAssertEqual(AgentWorkflowCatalog.shippedPublicSampleNames(), ["资料对比与报告", "需求评审与决策"])
        XCTAssertEqual(AgentWorkflowCatalog.shippedPublicSampleNames(from: Data(repeating: 65, count: 1094)), [])
        XCTAssertEqual(AgentWorkflowCatalog.shippedPublicSampleNames(from: Data()), [])
    }

    func testExistingRunReadsItsGitObjectAfterCatalogChanges() async throws {
        let fixture = try AgentWorkflowGitHubFixture()
        let latest = try await fixture.catalog.latest()
        let newVersion = try XCTUnwrap(latest.first { $0.template.mode == "compare" })
        let original = try await fixture.catalog.version(reference: fixture.originalCompareReference)
        XCTAssertEqual(newVersion.template.version, 2)
        XCTAssertEqual(original.template.version, 1)
        XCTAssertEqual(original.id, fixture.originalCompareReference)
        XCTAssertNotEqual(original.template.instructions, newVersion.template.instructions)
    }

    func testRejectsGitCatalogContentThatDoesNotMatchItsBlobID() async throws {
        let bytes = Data(#"{"schemaVersion":1,"templates":[]}"#.utf8)
        let fakeSHA = String(repeating: "a", count: 40)
        let response = try AgentWorkflowGitHubFixture.envelope(bytes: bytes, sha: fakeSHA)
        let catalog = AgentWorkflowCatalog { _ in response }
        do {
            _ = try await catalog.latest()
            XCTFail("catalog data was accepted under a different Git object")
        } catch AgentWorkflowCatalogError.invalidCatalog { }
    }
}
