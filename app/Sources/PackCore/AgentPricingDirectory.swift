import Darwin
import Foundation

package enum AgentPricingDirectoryError: Error, Equatable {
    case invalidCatalog
    case catalogUnavailable
    case staleRevision
    case noPreviousCatalog
    case unsafeStorage
}

struct AgentPricingCatalogObject: Codable, Equatable, Sendable {
    let sha: String
    let bytes: Data
}

package struct AgentPricingRelease: Equatable, Sendable {
    let object: AgentPricingCatalogObject
    package let revision: Int
    package let rates: [AgentModelPricing]
    package var gitObject: String { object.sha }

    private struct Document: Decodable {
        let schemaVersion: Int
        let revision: Int
        let rates: [AgentModelPricing]
    }

    private struct RateKey: Hashable {
        let provider: String
        let model: String
    }

    init(object: AgentPricingCatalogObject) throws {
        guard (1...192 * 1024).contains(object.bytes.count),
              AgentWorkflowCatalog.gitBlobSHA(object.bytes) == object.sha,
              let document = try? JSONDecoder().decode(Document.self, from: object.bytes),
              document.schemaVersion == 1, (1...999_999).contains(document.revision),
              (1...512).contains(document.rates.count) else {
            throw AgentPricingDirectoryError.invalidCatalog
        }
        let groups = Dictionary(grouping: document.rates) {
            RateKey(provider: $0.providerID, model: $0.modelID)
        }
        for group in groups.values {
            let ordered = group.sorted { $0.effectiveFrom < $1.effectiveFrom }
            for (earlier, later) in zip(ordered, ordered.dropFirst()) {
                guard let cutoff = earlier.effectiveUntil, cutoff <= later.effectiveFrom else {
                    throw AgentPricingDirectoryError.invalidCatalog
                }
            }
        }
        self.object = object
        revision = document.revision
        rates = try document.rates.map { rate in
            guard ["openai", "gemini-api", "volcengine"].contains(rate.providerID),
                  (1...128).contains(rate.modelID.utf8.count),
                  rate.modelID.utf8.allSatisfy({ (33...126).contains($0) }),
                  (1...80).contains(rate.pricingVersion.utf8.count),
                  rate.pricingVersion.utf8.allSatisfy({ (33...126).contains($0) }),
                  rate.sourceURL.utf8.count <= 512,
                  let source = URLComponents(string: rate.sourceURL),
                  source.user == nil, source.password == nil,
                  let host = source.host?.lowercased(),
                  Self.sourceHosts[rate.providerID]?.contains(host) == true else {
                throw AgentPricingDirectoryError.invalidCatalog
            }
            return try AgentModelPricing(providerID: rate.providerID, modelID: rate.modelID,
                inputMicrosUSDPerMillionTokens: rate.inputMicrosUSDPerMillionTokens,
                outputMicrosUSDPerMillionTokens: rate.outputMicrosUSDPerMillionTokens,
                pricingVersion: "github-r\(document.revision)/\(rate.pricingVersion)",
                effectiveFrom: rate.effectiveFrom, effectiveUntil: rate.effectiveUntil, sourceURL: rate.sourceURL)
        }
    }

    private static let sourceHosts: [String: Set<String>] = [
        "openai": ["openai.com", "platform.openai.com", "developers.openai.com"],
        "gemini-api": ["ai.google.dev", "developers.google.com", "cloud.google.com"],
        "volcengine": ["volcengine.com", "www.volcengine.com"]
    ]
}

/// Applied rates are private Agent preferences. The published catalog contains
/// rate data and official references only. Approving a catalog never calls a model.
public actor AgentPricingDirectory {
    package static let publishedFile = URL(
        string: "https://github.com/cyou1314/Pack/blob/pack-model-catalog/catalog/model-rates.json")!
    private static let contentsURL = URL(
        string: "https://api.github.com/repos/cyou1314/Pack/contents/catalog/model-rates.json?ref=pack-model-catalog")!
    private static let storageLimit = 600 * 1024

    private struct GitHubBlob: Decodable {
        let sha: String
        let size: Int
        let encoding: String
        let content: String
    }

    private struct History: Codable {
        var newestRevision = 0
        var newestObject: String?
        var selected: AgentPricingCatalogObject?
        var previous: AgentPricingCatalogObject?
        var hasPrevious = false
    }

    private let file: URL
    private let fetch: @Sendable () async throws -> Data
    private var history: History
    private var active: AgentPricingRelease?

    package init(directory: URL) throws {
        try self.init(directory: directory, fetch: { try await Self.download() })
    }

    init(directory: URL, fetch: @escaping @Sendable () async throws -> Data) throws {
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        try Self.requirePrivate(directoryAttributes, type: .typeDirectory)
        let file = directory.appendingPathComponent("model-price-catalog.json")
        let history = try Self.read(file)
        let active = try history.selected.map { try AgentPricingRelease(object: $0) }
        let previous = try history.previous.map { try AgentPricingRelease(object: $0) }
        guard (0...999_999).contains(history.newestRevision),
              (history.newestRevision == 0) == (history.newestObject == nil),
              history.newestObject.map(AgentWorkflowVersion.validBlobSHA) ?? true,
              history.hasPrevious || previous == nil,
              [active, previous].compactMap({ $0 }).allSatisfy({
                  $0.revision < history.newestRevision
                      || ($0.revision == history.newestRevision && $0.gitObject == history.newestObject)
              }) else { throw AgentPricingDirectoryError.unsafeStorage }
        self.file = file
        self.fetch = fetch
        self.history = history
        self.active = active
    }

    package func rates() -> [AgentModelPricing] { active?.rates ?? AgentModelPricingCatalog.standard }
    package func selection() -> (release: AgentPricingRelease?, canRollback: Bool) {
        (active, history.hasPrevious)
    }

    package func checkForUpdate() async throws -> AgentPricingRelease {
        let response = try await fetch()
        guard response.count <= 300 * 1024,
              let blob = try? JSONDecoder().decode(GitHubBlob.self, from: response),
              blob.encoding == "base64",
              let bytes = Data(base64Encoded: blob.content, options: .ignoreUnknownCharacters),
              bytes.count == blob.size else { throw AgentPricingDirectoryError.invalidCatalog }
        let release = try AgentPricingRelease(object: .init(sha: blob.sha, bytes: bytes))
        try validateSequence(for: release)
        return release
    }

    package func apply(_ release: AgentPricingRelease) throws {
        try validateSequence(for: release)
        guard active != release else { return }
        var next = history
        next.previous = active?.object
        next.hasPrevious = true
        next.selected = release.object
        next.newestRevision = release.revision
        next.newestObject = release.gitObject
        try commit(next, active: release)
    }

    package func rollback() throws {
        guard history.hasPrevious else { throw AgentPricingDirectoryError.noPreviousCatalog }
        var next = history
        let restored = try history.previous.map { try AgentPricingRelease(object: $0) }
        next.selected = next.previous
        next.previous = nil
        next.hasPrevious = false
        try commit(next, active: restored)
    }

    private func validateSequence(for release: AgentPricingRelease) throws {
        guard release.revision > history.newestRevision
                || (release.revision == history.newestRevision && release.gitObject == history.newestObject) else {
            throw AgentPricingDirectoryError.staleRevision
        }
    }

    private static func requirePrivate(_ attributes: [FileAttributeKey: Any], type: FileAttributeType) throws {
        guard attributes[.type] as? FileAttributeType == type,
              let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value, owner == geteuid(),
              let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o077 == 0 else {
            throw AgentPricingDirectoryError.unsafeStorage
        }
    }

    private static func read(_ file: URL) throws -> History {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return History()
        }
        try requirePrivate(attributes, type: .typeRegular)
        guard let size = attributes[.size] as? NSNumber, (1...storageLimit).contains(size.intValue) else {
            throw AgentPricingDirectoryError.unsafeStorage
        }
        let data = try Data(contentsOf: file)
        guard data.count == size.intValue else { throw AgentPricingDirectoryError.unsafeStorage }
        return try JSONDecoder().decode(History.self, from: data)
    }

    private func commit(_ next: History, active release: AgentPricingRelease?) throws {
        let data = try JSONEncoder().encode(next)
        guard data.count <= Self.storageLimit else { throw AgentPricingDirectoryError.unsafeStorage }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".price-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        guard rename(temporary.path, file.path) == 0 else { throw AgentPricingDirectoryError.unsafeStorage }
        history = next
        active = release
    }

    private static func download() async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: AgentRejectRedirectsDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: contentsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              response.expectedContentLength <= 300 * 1024 else {
            throw AgentPricingDirectoryError.catalogUnavailable
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < 300 * 1024 else { throw AgentPricingDirectoryError.invalidCatalog }
            data.append(byte)
        }
        return data
    }
}
