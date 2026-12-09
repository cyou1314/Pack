import Foundation

/// The extension publishes a scoped read step, never credentials or evidence.
package struct AgentGitHubReviewStep: Codable, Equatable, Sendable {
    package var repository: String
    package var linkFieldID: UUID?
    package var includeDiffExcerpts: Bool

    package init(repository: String, linkFieldID: UUID? = nil, includeDiffExcerpts: Bool = false) {
        self.repository = repository
        self.linkFieldID = linkFieldID
        self.includeDiffExcerpts = includeDiffExcerpts
    }

    var normalized: Self {
        var value = self
        value.repository = repository.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value
    }

    func isValid(fields: [AgentExtensionInputField]) -> Bool {
        GitHubPRReference.validRepository(repository)
            && fields.contains { $0.id == linkFieldID && $0.kind == .shortText && $0.required }
    }
}

package enum AgentGitHubReviewError: Error, Equatable {
    case invalidLink
    case evidenceRequired
    case pullRequestChanged
    case rateLimited
    case unavailable
    case invalidResponse
    case responseTooLarge
}

struct GitHubPRReference: Equatable, Sendable {
    let repository: String
    let number: Int

    static func validRepository(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2
            && matches(String(parts[0]), #"^[a-z0-9][a-z0-9-]{0,38}$"#)
            && matches(String(parts[1]), #"^[a-z0-9_.-]{1,100}$"#)
            && parts[1] != "." && parts[1] != ".."
    }

    static func matches(_ string: String, _ pattern: String) -> Bool {
        guard let range = string.range(of: pattern, options: .regularExpression) else { return false }
        return range.lowerBound == string.startIndex && range.upperBound == string.endIndex
    }

    init(link: String, repository: String) throws {
        let input = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.validRepository(repository), input.utf8.count <= 500,
              let url = URLComponents(string: input), url.scheme?.lowercased() == "https",
              url.percentEncodedHost?.lowercased() == "github.com",
              url.user == nil, url.password == nil, url.port == nil,
              url.path == url.percentEncodedPath, url.path.hasPrefix("/") else {
            throw AgentGitHubReviewError.invalidLink
        }
        let path = url.path.hasSuffix("/") ? url.path.dropLast() : url.path[...]
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4 || (parts.count == 5 && ["files", "checks", "commits"].contains(String(parts[4]))),
              parts[2] == "pull",
              "\(parts[0])/\(parts[1])".lowercased() == repository,
              Self.matches(String(parts[3]), #"^[1-9][0-9]{0,9}$"#),
              let number = Int(parts[3]) else { throw AgentGitHubReviewError.invalidLink }
        self.repository = repository
        self.number = number
    }

    var webURL: String { "https://github.com/\(repository)/pull/\(number)" }
    var pullAPIPath: String { "pulls/\(number)" }

    func apiURL(_ path: String, query: String? = nil) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.github.com"
        components.path = "/repos/\(repository)/\(path)"
        components.query = query
        // All path components come from validated ASCII identifiers or fixed literals.
        return components.url!
    }
}

package struct AgentGitHubReviewRequest: Equatable, Sendable {
    let reference: GitHubPRReference
    let includeDiffExcerpts: Bool

    package var pullRequestURL: String { reference.webURL }

    init(link: String, step: AgentGitHubReviewStep) throws {
        reference = try GitHubPRReference(link: link, repository: step.repository)
        includeDiffExcerpts = step.includeDiffExcerpts
    }
}

package struct AgentGitHubReviewEvidence: Equatable, Sendable {
    package let request: AgentGitHubReviewRequest
    package let headSHA: String
    package let sourceText: String
}

/// Public GitHub REST reads. The caller supplies a checked request, rather
/// than a URL to visit. PR text and code remain untrusted source material.
package struct AgentGitHubReviewClient: Sendable {
    typealias Fetch = @Sendable (URL) async throws -> Data
    private let fetch: Fetch
    private static let pageSize = 12
    private static let responseLimit = 1024 * 1024

    package init() { fetch = { try await Self.download($0) } }
    init(fetch: @escaping Fetch) { self.fetch = fetch }

    private struct Pull: Decodable {
        struct Commit: Decodable {
            struct Repository: Decodable {
                let fullName: String
                let isPrivate: Bool
                enum CodingKeys: String, CodingKey {
                    case fullName = "full_name"
                    case isPrivate = "private"
                }
            }
            let sha: String
            let repo: Repository?
        }
        let number: Int
        let title: String
        let state: String
        let draft: Bool
        let merged: Bool
        let head: Commit
        let base: Commit
        let changedFiles: Int
        let additions: Int
        let deletions: Int

        enum CodingKeys: String, CodingKey {
            case number, title, state, draft, merged, head, base, additions, deletions
            case changedFiles = "changed_files"
        }
    }

    private struct ChangedFile: Decodable {
        let filename: String
        let status: String
        let additions: Int
        let deletions: Int
        let patch: String?
    }

    private struct CheckList: Decodable {
        struct Check: Decodable {
            let name: String
            let status: String
            let conclusion: String?
            let headSHA: String

            enum CodingKeys: String, CodingKey {
                case name, status, conclusion
                case headSHA = "head_sha"
            }
        }
        let totalCount: Int
        let checks: [Check]
        enum CodingKeys: String, CodingKey {
            case totalCount = "total_count"
            case checks = "check_runs"
        }
    }

    package func read(_ request: AgentGitHubReviewRequest) async throws -> AgentGitHubReviewEvidence {
        let ref = request.reference
        let pull: Pull = try await value(at: ref.apiURL(ref.pullAPIPath))
        try validate(pull, reference: ref)
        let page = "per_page=\(Self.pageSize)"
        async let files: [ChangedFile] = value(at: ref.apiURL(ref.pullAPIPath + "/files", query: page))
        async let checks: CheckList = value(at: ref.apiURL(
            "commits/\(pull.head.sha)/check-runs", query: "\(page)&filter=latest"))
        let (changed, reported) = try await (files, checks)
        let current: Pull = try await value(at: ref.apiURL(ref.pullAPIPath))
        try validate(current, reference: ref)
        guard current.head.sha == pull.head.sha, current.base.sha == pull.base.sha,
              current.changedFiles == pull.changedFiles, current.additions == pull.additions,
              current.deletions == pull.deletions else {
            throw AgentGitHubReviewError.pullRequestChanged
        }
        guard changed.count <= min(pull.changedFiles, Self.pageSize),
              changed.allSatisfy({ $0.additions >= 0 && $0.deletions >= 0 && !$0.filename.isEmpty }),
              reported.totalCount >= reported.checks.count, reported.checks.count <= Self.pageSize,
              reported.checks.allSatisfy({ $0.headSHA == pull.head.sha }) else {
            throw AgentGitHubReviewError.invalidResponse
        }
        return .init(request: request, headSHA: pull.head.sha,
                     sourceText: render(pull: current, files: changed, checks: reported, request: request))
    }

    private func validate(_ pull: Pull, reference: GitHubPRReference) throws {
        guard pull.number == reference.number,
              let repo = pull.base.repo, !repo.isPrivate, repo.fullName.lowercased() == reference.repository,
              GitHubPRReference.matches(pull.head.sha, #"^[0-9a-f]{40}$"#),
              GitHubPRReference.matches(pull.base.sha, #"^[0-9a-f]{40}$"#),
              ["open", "closed"].contains(pull.state),
              [pull.changedFiles, pull.additions, pull.deletions].allSatisfy({ $0 >= 0 }) else {
            throw AgentGitHubReviewError.invalidResponse
        }
    }

    private func value<T: Decodable>(at url: URL) async throws -> T {
        let bytes = try await fetch(url)
        guard bytes.count <= Self.responseLimit else { throw AgentGitHubReviewError.responseTooLarge }
        guard let decoded = try? JSONDecoder().decode(T.self, from: bytes) else {
            throw AgentGitHubReviewError.invalidResponse
        }
        return decoded
    }

    private func render(pull: Pull, files: [ChangedFile], checks: CheckList,
                        request: AgentGitHubReviewRequest) -> String {
        let ref = request.reference
        var lines = [
            "【GitHub 公开 PR 资料】",
            "PR \(ref.webURL)",
            "提交 https://github.com/\(ref.repository)/commit/\(pull.head.sha)",
            "对比分支基准 \(pull.base.sha)",
            "状态 \(pull.merged ? "merged" : (pull.draft ? "draft" : pull.state))",
            "标题 \(Self.bounded(pull.title, limit: 160))",
            "变更 \(pull.changedFiles) 个文件 · +\(pull.additions) / -\(pull.deletions)",
            "变更列表 \(ref.webURL)/files（返回 \(files.count)/\(pull.changedFiles) 个）"
        ]
        for file in files {
            lines.append("- \(Self.bounded(file.filename, limit: 105)) · \(Self.bounded(file.status, limit: 24)) · +\(file.additions) / -\(file.deletions)")
        }
        lines.append("提交检查 \(ref.webURL)/checks（返回 \(checks.checks.count)/\(checks.totalCount) 项）")
        if checks.checks.isEmpty { lines.append("- GitHub 未返回该提交的检查记录。") }
        for check in checks.checks {
            let status = Self.bounded(check.status, limit: 24)
            let conclusion = check.conclusion.map { " · " + Self.bounded($0, limit: 24) } ?? ""
            lines.append("- \(Self.bounded(check.name, limit: 105)) · \(status)\(conclusion)")
        }
        if request.includeDiffExcerpts {
            let excerpts = files.compactMap { file -> String? in
                guard let patch = file.patch, !patch.isEmpty else { return nil }
                let label = Self.bounded(file.filename, limit: 105)
                return "\(label)\n\(Self.bounded(patch, limit: 850, multiline: true))"
            }.prefix(2)
            lines.append("Diff 片段（至多两个文件，每个至多 850 字节；完整变更见 Files）")
            lines.append(contentsOf: excerpts.isEmpty ? ["GitHub 未返回可用片段。"] : Array(excerpts))
        }
        return lines.joined(separator: "\n")
    }

    private static func bounded(_ value: String, limit: Int, multiline: Bool = false) -> String {
        let clipped = String(decoding: value.utf8.prefix(limit), as: UTF8.self)
        let filtered = clipped.unicodeScalars.map { scalar -> String in
            if multiline && scalar == "\n" { return "\n" }
            if CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) {
                return " "
            }
            return String(scalar)
        }.joined()
        return filtered.replacingOccurrences(of: "【技能：", with: "［技能：")
            + (value.utf8.count > limit ? " …" : "")
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: AgentRejectRedirectsDelegate(), delegateQueue: nil)
    }()

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Pack-GitHub-Review", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw AgentGitHubReviewError.unavailable }
        if http.statusCode == 429 || (http.statusCode == 403 &&
            http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0") {
            throw AgentGitHubReviewError.rateLimited
        }
        guard http.statusCode == 200 else { throw AgentGitHubReviewError.unavailable }
        guard response.expectedContentLength <= responseLimit else {
            throw AgentGitHubReviewError.responseTooLarge
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < responseLimit else { throw AgentGitHubReviewError.responseTooLarge }
            data.append(byte)
        }
        return data
    }
}
