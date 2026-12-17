import Foundation
import XCTest
@testable import PackCore

actor PrivateExtensionGitHubFixture {
    static let token = "fixture_Private_Catalog_Contents"
    static let name = "pack-fixture/extensions"
    static let repositoryID: Int64 = 29387451

    private var isPrivate = true
    private var currentSHA: String?
    private var objects: [String: Data] = [:]
    private var available = true
    private(set) var requests = 0
    private(set) var writes = 0

    func setAvailable(_ value: Bool) { available = value }
    func makePublic() { isPrivate = false }

    func connect() async throws -> AgentWorkflowCatalog {
        try await AgentWorkflowCatalog.connectPrivate(repository: Self.name, token: Self.token) { request in
            try await self.handle(request)
        }
    }

    private func handle(_ request: URLRequest) throws -> Data {
        requests += 1
        guard available else { throw AgentWorkflowCatalogError.unavailable }
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.host, "api.github.com")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + Self.token)
        XCTAssertTrue(url.path.hasPrefix("/repos/" + Self.name))
        let endpoint = "/repos/" + Self.name
        switch url.path {
        case endpoint:
            XCTAssertNotEqual(request.httpMethod, "PUT")
            return try JSONSerialization.data(withJSONObject: [
                "id": Self.repositoryID, "full_name": Self.name, "private": isPrivate,
                "visibility": isPrivate ? "private" : "public", "default_branch": "library/main"
            ])
        case endpoint + "/contents/workflows/pack-extensions.json":
            if request.httpMethod == "PUT" {
                XCTAssertTrue(isPrivate)
                XCTAssertNil(url.query)
                let body = try XCTUnwrap(request.httpBody)
                XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(Self.token))
                let update = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertEqual(update["branch"] as? String, "library/main")
                XCTAssertEqual(update["sha"] as? String, currentSHA)
                let content = try XCTUnwrap(update["content"] as? String)
                let bytes = try XCTUnwrap(Data(base64Encoded: content))
                let sha = AgentWorkflowCatalog.gitBlobSHA(bytes)
                objects[sha] = bytes
                currentSHA = sha
                writes += 1
                return try JSONSerialization.data(withJSONObject: ["content": ["sha": sha]])
            }
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                           [URLQueryItem(name: "ref", value: "library/main")])
            guard let currentSHA, let bytes = objects[currentSHA] else {
                throw AgentWorkflowCatalogError.catalogNotFound
            }
            return try AgentWorkflowGitHubFixture.envelope(bytes: bytes, sha: currentSHA)
        default:
            XCTAssertEqual(url.deletingLastPathComponent().path, endpoint + "/git/blobs")
            let bytes = try XCTUnwrap(objects[url.lastPathComponent])
            return try AgentWorkflowGitHubFixture.envelope(bytes: bytes, sha: url.lastPathComponent)
        }
    }
}

final class AgentPrivateExtensionCatalogTests: XCTestCase {
    func testPrivateVersionKeepsRepositoryIdentityAndCanBeRecovered() async throws {
        let server = PrivateExtensionGitHubFixture()
        let catalog = try await server.connect()
        let draft = AgentExtensionDraft.documentReviewExample()
        let empty = try await catalog.latest()
        XCTAssertTrue(empty.isEmpty)
        let first = try await catalog.savePrivate(draft)
        XCTAssertEqual(first.repositoryID, PrivateExtensionGitHubFixture.repositoryID)
        let retry = try await catalog.savePrivate(draft)
        XCTAssertEqual(first, retry)
        var update = AgentExtensionDraft(from: first.template)
        update.name = "Updated private review"
        let second = try await catalog.savePrivate(update)
        XCTAssertNotEqual(first.id, second.id)
        let reconnected = try await server.connect()
        let original = try await reconnected.version(reference: first.id)
        XCTAssertEqual(original, first)
        let writes = await server.writes
        XCTAssertEqual(writes, 2)
        let publicCatalog = AgentWorkflowCatalog(fetch: { _ in
            XCTFail("A private reference must never be fetched from the public repo")
            throw AgentWorkflowCatalogError.unavailable
        })
        do {
            _ = try await publicCatalog.version(reference: first.id)
            XCTFail("Expected a repository mismatch")
        } catch AgentWorkflowCatalogError.versionNotFound { }
    }

    func testWriteStopsWhenTheRepositoryBecomesPublic() async throws {
        let server = PrivateExtensionGitHubFixture()
        let catalog = try await server.connect()
        await server.makePublic()
        do {
            _ = try await catalog.savePrivate(.documentReviewExample())
            XCTFail("An earlier connection must not authorize writing to a now-public repository")
        } catch AgentWorkflowCatalogError.privateRepositoryRequired { }
        do {
            _ = try await server.connect()
            XCTFail("A public repository cannot be selected as a private destination")
        } catch AgentWorkflowCatalogError.privateRepositoryRequired { }
        let writes = await server.writes
        XCTAssertEqual(writes, 0)
    }
}
