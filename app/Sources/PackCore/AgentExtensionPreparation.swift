import Foundation

package struct AgentMCPResourceScope: Codable, Equatable, Sendable {
    package var endpoint: String
    package var resourceURI: String

    package init(endpoint: String = "", resourceURI: String = "") {
        self.endpoint = endpoint
        self.resourceURI = resourceURI
    }

    var endpointURL: URL? {
        guard endpoint.utf8.count <= 512, let parts = URLComponents(string: endpoint),
              parts.scheme == "https", let host = parts.percentEncodedHost?.lowercased(),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil, parts.path == parts.percentEncodedPath,
              GitHubPRReference.matches(host, #"^[a-z0-9-]+(?:\.[a-z0-9-]+)+$"#),
              let suffix = host.split(separator: ".").last,
              String(suffix).rangeOfCharacter(from: .letters) != nil,
              !["localhost", "local", "internal", "test", "invalid", "lan", "corp", "localdomain"].contains(String(suffix)),
              host != "home.arpa", !host.hasSuffix(".home.arpa"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              GitHubPRReference.matches(parts.path, #"^/[A-Za-z0-9/._~-]*$"#) else { return nil }
        return parts.url
    }

    var isValid: Bool {
        guard endpointURL != nil, !resourceURI.isEmpty, resourceURI.utf8.count <= 512,
              !resourceURI.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
              }),
              let uri = URLComponents(string: resourceURI), uri.scheme != nil,
              uri.user == nil, uri.password == nil, uri.query == nil, uri.fragment == nil else { return false }
        return true
    }
}

package struct AgentExtensionPreparationStep: Codable, Equatable, Identifiable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case github, mcp, assemble, confirm
    }

    package var id = UUID()
    package let kind: Kind
    package var label: String
    package var resource: AgentMCPResourceScope?
    package var upstreamIDs: [UUID]? = nil

    package init(kind: Kind, label: String) {
        self.kind = kind
        self.label = label
        self.resource = kind == .mcp ? .init() : nil
    }

    var isValid: Bool {
        AgentExtensionConfiguration.validLabel(label)
            && (kind == .mcp ? resource?.isValid == true : resource == nil)
            && (kind == .assemble ? (upstreamIDs?.isEmpty == false) : upstreamIDs == nil)
    }
}

extension Array where Element == AgentExtensionPreparationStep {
    /// Removing an upstream step must leave every stored binding visible in the editor.
    package mutating func removeUnavailableUpstreamReferences() {
        var available: Set<UUID> = []
        for index in indices {
            if let ids = self[index].upstreamIDs {
                let remaining = ids.filter { available.contains($0) }
                self[index].upstreamIDs = remaining.isEmpty ? nil : remaining
            }
            if self[index].kind != .confirm { available.insert(self[index].id) }
        }
    }

    /// Keep the requested bindings intact when a reorder would put an input
    /// after one of its consumers.
    package mutating func movePreparationUp(_ id: UUID) -> Bool {
        guard let index = firstIndex(where: { $0.id == id }), index > 0 else { return false }
        var reordered = self
        reordered.swapAt(index, index - 1)
        var checked = reordered
        checked.removeUnavailableUpstreamReferences()
        guard checked == reordered else { return false }
        self = reordered
        return true
    }
}

package struct AgentExtensionPreparationPlan: Equatable, Sendable {
    package struct Step: Equatable, Identifiable, Sendable {
        package enum Action: Equatable, Sendable {
            case github(AgentGitHubReviewRequest)
            case mcp(AgentMCPResourceScope)
            case assemble([UUID])
            case confirm
        }
        package let id: UUID
        package let label: String
        package let action: Action
    }

    package let steps: [Step]
}

package enum AgentExtensionPreparationError: Error, Equatable {
    case incomplete
    case changed
    case invalidEvidence
    case evidenceTooLarge(limit: Int)
}

/// A run holds the exact plan and completed outputs; later steps can be
/// retried without replaying earlier external reads.
package struct AgentExtensionPreparationRun: Equatable, Sendable {
    package let plan: AgentExtensionPreparationPlan
    package private(set) var outputs: [String] = []

    package init(plan: AgentExtensionPreparationPlan) { self.plan = plan }

    package var nextStep: AgentExtensionPreparationPlan.Step? {
        outputs.count < plan.steps.count ? plan.steps[outputs.count] : nil
    }

    package var isComplete: Bool { nextStep == nil }

    package mutating func finish(id: UUID, output: String) throws {
        guard let step = nextStep, step.id == id else { throw AgentExtensionPreparationError.changed }
        guard !output.isEmpty else { throw AgentExtensionPreparationError.invalidEvidence }
        let limit: Int
        if case .assemble = step.action {
            limit = AgentExtensionConfiguration.maximumSubmissionBytes
        } else {
            limit = 8_000
        }
        guard output.utf8.count <= limit else { throw AgentExtensionPreparationError.evidenceTooLarge(limit: limit) }
        outputs.append(output)
    }

    package mutating func restart(at id: UUID) {
        guard let index = plan.steps.firstIndex(where: { $0.id == id }), index < outputs.count else { return }
        outputs.removeSubrange(index...)
    }

    package var completedEvidence: [UUID: String] {
        Dictionary(uniqueKeysWithValues: zip(plan.steps, outputs).map { step, output in
            (step.id, "【\(step.label)】\n\(output)")
        })
    }

    var evidence: [String] {
        let absorbed = Set(plan.steps.flatMap { step -> [UUID] in
            if case .assemble(let ids) = step.action { return ids }
            return []
        })
        return zip(plan.steps, outputs).compactMap { step, output in
            absorbed.contains(step.id) ? nil : "【\(step.label)】\n\(output)"
        }
    }
}

package struct AgentExtensionPreparationClient: Sendable {
    private let github: AgentGitHubReviewClient
    private let mcp: AgentMCPResourceClient

    package init() { self.init(github: .init(), mcp: .init()) }

    init(github: AgentGitHubReviewClient, mcp: AgentMCPResourceClient) {
        self.github = github
        self.mcp = mcp
    }

    package func run(_ step: AgentExtensionPreparationPlan.Step, token: String = "",
                     upstream: [UUID: String] = [:]) async throws -> String {
        switch step.action {
        case .github(let request):
            return try await github.read(request).sourceText
        case .mcp(let scope):
            return try await mcp.read(scope, token: token)
        case .assemble(let ids):
            let ordered = ids.compactMap { upstream[$0] }
            guard ordered.count == ids.count else { throw AgentExtensionPreparationError.incomplete }
            return ordered.joined(separator: "\n\n")
        case .confirm:
            // The caller advances this step only after explicit confirmation.
            return "已确认当前步骤之前的资料。"
        }
    }
}
