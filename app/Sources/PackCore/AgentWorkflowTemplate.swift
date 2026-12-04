import CryptoKit
import Foundation

/// Reusable instructions for Pack's bounded collaboration modes. The source
/// message supplies this run's input. Profiles and data grants are per-run.
package struct AgentWorkflowTemplate: Codable, Equatable, Identifiable, Sendable {
    let familyID: UUID
    package let version: Int
    package let name: String
    package let mode: String
    package let workerCount: Int
    package let instructions: [String: String]
    package let budgetMicrosUSD: Int64

    package var id: String {
        familyID.uuidString.replacingOccurrences(of: "-", with: "").lowercased() + ":\(version)"
    }

    package static func roles(for mode: String) -> [String] {
        switch mode {
        case "focus": return ["answer"]
        case "compare": return ["independent-analysis", "synthesis"]
        case "team": return ["worker", "review", "synthesis"]
        default: return []
        }
    }

    package static func workers(for mode: String) -> ClosedRange<Int> {
        switch mode {
        case "compare": return 1...2
        case "team": return 1...3
        default: return 0...0
        }
    }

    static func validID(_ reference: String) -> Bool {
        let parts = reference.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 32,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let version = Int(parts[1]), (1...999_999).contains(version),
              String(version) == String(parts[1]) else { return false }
        return true
    }

    var isValid: Bool {
        let roles = Self.roles(for: mode)
        return Self.validID(id) && !roles.isEmpty && Self.workers(for: mode).contains(workerCount)
            && !name.isEmpty && name.utf8.count <= 160 && !name.contains(where: \.isNewline)
            && (1...10_000_000_000).contains(budgetMicrosUSD)
            && Set(roles) == Set(instructions.keys)
            && instructions.values.allSatisfy { !$0.isEmpty && $0.utf8.count <= 4_000 }
    }

    package func prompt(role: String, source: String) -> String? {
        guard let instruction = instructions[role], !source.isEmpty else { return nil }
        return instruction + "\n\n本次任务输入：\n" + source
    }

}

/// The Git object ID is part of the run's stable workflow reference. Editing a
/// catalog entry never changes the source for a run that already chose it.
package struct AgentWorkflowVersion: Identifiable, Equatable, Sendable {
    package let template: AgentWorkflowTemplate
    let blobSHA: String

    package var id: String { "\(template.id)@\(blobSHA)" }

    static func validReference(_ value: String) -> Bool {
        // The previous draft used ID and version without a Git object ID.
        AgentWorkflowTemplate.validID(value) || split(value) != nil
    }

    static func split(_ value: String) -> (templateID: String, blob: String)? {
        let parts = value.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, AgentWorkflowTemplate.validID(String(parts[0])),
              validBlobSHA(String(parts[1])) else { return nil }
        return (String(parts[0]), String(parts[1]))
    }

    static func validBlobSHA(_ value: String) -> Bool {
        value.utf8.count == 40 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

package enum AgentWorkflowCatalogError: Error, Equatable {
    case invalidCatalog
    case unavailable
    case versionNotFound
}

/// Public GitHub catalog. All reads are ephemeral. No filesystem cache, app
/// credential, or task material is required to fetch these definitions.
package struct AgentWorkflowCatalog: Sendable {
    private struct GitHubBlob: Decodable {
        let sha: String
        let size: Int
        let encoding: String
        let content: String
    }

    private struct Document: Decodable {
        let schemaVersion: Int
        let templates: [AgentWorkflowTemplate]
    }

    private static let maxBlobSize = 512 * 1024
    private static let maxResponseSize = 800 * 1024
    package static let editURL = URL(string:
        "https://github.com/cyou1314/Pack/edit/pack-workflows/workflows/collaboration.json")!
    static let contentsURL = URL(string:
        "https://api.github.com/repos/cyou1314/Pack/contents/workflows/collaboration.json?ref=pack-workflows")!
    private static let blobBase = URL(string: "https://api.github.com/repos/cyou1314/Pack/git/blobs")!

    typealias Fetch = @Sendable (URL) async throws -> Data
    private let fetch: Fetch

    package init() {
        fetch = { try await Self.download($0) }
    }

    init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    package func latest() async throws -> [AgentWorkflowVersion] {
        try await entries(at: Self.contentsURL)
    }

    package func version(reference: String) async throws -> AgentWorkflowVersion {
        guard let ref = AgentWorkflowVersion.split(reference) else {
            throw AgentWorkflowCatalogError.versionNotFound
        }
        let entries = try await entries(at: Self.blobBase.appendingPathComponent(ref.blob),
                                        expectedBlob: ref.blob)
        guard let selected = entries.first(where: { $0.template.id == ref.templateID }) else {
            throw AgentWorkflowCatalogError.versionNotFound
        }
        return selected
    }

    private func entries(at url: URL, expectedBlob: String? = nil) async throws -> [AgentWorkflowVersion] {
        let response = try await fetch(url)
        guard response.count <= Self.maxResponseSize,
              let blob = try? JSONDecoder().decode(GitHubBlob.self, from: response),
              AgentWorkflowVersion.validBlobSHA(blob.sha),
              expectedBlob == nil || expectedBlob == blob.sha,
              blob.encoding == "base64", (1...Self.maxBlobSize).contains(blob.size),
              let bytes = Data(base64Encoded: blob.content, options: .ignoreUnknownCharacters),
              bytes.count == blob.size, Self.gitBlobSHA(bytes) == blob.sha,
              let catalog = try? JSONDecoder().decode(Document.self, from: bytes),
              catalog.schemaVersion == 1, catalog.templates.count <= 256,
              catalog.templates.allSatisfy(\.isValid),
              Set(catalog.templates.map(\.id)).count == catalog.templates.count else {
            throw AgentWorkflowCatalogError.invalidCatalog
        }
        return catalog.templates.map { AgentWorkflowVersion(template: $0, blobSHA: blob.sha) }
    }

    // Git computes a blob object's identity over the header and the exact file bytes.
    static func gitBlobSHA(_ bytes: Data) -> String {
        var object = Data("blob \(bytes.count)\0".utf8)
        object.append(bytes)
        return Insecure.SHA1.hash(data: object).map { String(format: "%02x", $0) }.joined()
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: AgentRejectRedirectsDelegate(), delegateQueue: nil)
    }()

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= Self.maxResponseSize else {
            throw AgentWorkflowCatalogError.unavailable
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxResponseSize else { throw AgentWorkflowCatalogError.invalidCatalog }
            data.append(byte)
        }
        return data
    }
}
