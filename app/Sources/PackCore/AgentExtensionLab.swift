import Foundation

package enum AgentExtensionLabError: Error, Equatable {
    case invalidBrief
    case invalidDraft
    case invalidSample
    case outcomeUnknown
    case unavailable
}

package enum AgentExtensionAuthoring {
    package static func request(brief: String) throws -> AgentChatRequest {
        let brief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !brief.isEmpty, brief.utf8.count <= 3600 else { throw AgentExtensionLabError.invalidBrief }
        return .init(messages: [
            .init(role: .system, text: """
                你是 Pack 扩展编辑助手。把用户的功能描述转换为可编辑的单 Agent 草稿。
                仅返回 JSON 对象，键为 name、fields、sections、instruction。
                fields 是 1 到 8 个对象，每个对象含 label、kind、required。
                kind 只能是 shortText 或 paragraph。sections 是 1 到 6 个不同的栏目名。
                name、label、栏目名都使用简洁中文或用户指定语言。
                instruction 是最终 Agent 的任务说明，不包含运行权限、凭证、外部工具或发布动作。
                """),
            .init(role: .user, text: brief)
        ], maxOutputTokens: 1800, timeoutSeconds: 60)
    }

    private struct Generated: Decodable {
        struct Field: Decodable {
            let label: String
            let kind: AgentExtensionInputField.Kind
            let required: Bool
        }

        let name: String
        let fields: [Field]
        let sections: [String]
        let instruction: String
    }

    package static func draft(from response: String) throws -> AgentExtensionDraft {
        guard response.utf8.count <= 18_000 else { throw AgentExtensionLabError.invalidDraft }
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.components(separatedBy: .newlines)
        let json = lines.count >= 3 && lines.first?.lowercased() == "```json" && lines.last == "```"
            ? lines.dropFirst().dropLast().joined(separator: "\n") : trimmed
        guard let data = try? JSONDecoder().decode(Generated.self, from: Data(json.utf8)),
              data.fields.allSatisfy({ $0.kind != .choice }),
              (1...AgentExtensionDraft.fieldLimit).contains(data.fields.count),
              (1...AgentExtensionDraft.sectionLimit).contains(data.sections.count) else {
            throw AgentExtensionLabError.invalidDraft
        }
        var draft = AgentExtensionDraft()
        draft.name = data.name
        draft.inputFields = data.fields.map { .init(label: $0.label, kind: $0.kind, required: $0.required) }
        draft.outputSections = data.sections.map { .init(title: $0) }
        draft.instructions["answer"] = data.instruction
        guard (try? draft.definition()) != nil else { throw AgentExtensionLabError.invalidDraft }
        return draft
    }
}

package enum AgentExtensionComparison {
    package static func requests(template: AgentWorkflowTemplate, samples: [String]) throws -> [AgentChatRequest] {
        guard (1...2).contains(samples.count),
              let role = AgentWorkflowTemplate.roles(for: template.mode).last else {
            throw AgentExtensionLabError.invalidSample
        }
        return try samples.map { sample in
            let data = sample.trimmingCharacters(in: .whitespacesAndNewlines)
            // A sample prefilled from the editor includes the same bounded
            // template header as a normal submission. Count its data, not that header.
            let count = submissionBytes(in: data, for: template)
            guard !data.isEmpty, count <= AgentExtensionConfiguration.maximumSubmissionBytes,
                  let prompt = template.prompt(role: role, source: data) else {
                throw AgentExtensionLabError.invalidSample
            }
            return .init(messages: [.init(role: .user, text: prompt)],
                         maxOutputTokens: 1600, timeoutSeconds: 60)
        }
    }

    private static func submissionBytes(in sample: String, for template: AgentWorkflowTemplate) -> Int {
        guard let config = template.extensionConfig else { return sample.utf8.count }
        let prefix = template.extensionSourcePrefix(config)
        guard sample.hasPrefix(prefix) else { return sample.utf8.count }
        return sample.utf8.count - prefix.utf8.count
    }
}

/// One confirmed comparison. Successfully returned calls are terminal, even
/// if their billing needs review. Unknown outcomes are never replayed by Continue.
package struct AgentExtensionComparisonRun: Sendable {
    package enum Outcome: Sendable {
        case pending
        case retryable(String)
        case outcomeUnknown(String)
        case completed(AgentExtensionLabReceipt)

        fileprivate var canContinue: Bool {
            switch self {
            case .pending, .retryable: return true
            case .outcomeUnknown, .completed: return false
            }
        }
    }

    package struct Item: Identifiable, Sendable {
        package let id: Int
        package let executionID = UUID()
        package let sample: Int
        package let profile: AgentProfile
        package let request: AgentChatRequest
        package fileprivate(set) var outcome: Outcome = .pending
    }

    package private(set) var items: [Item] = []

    package init(requests: [AgentChatRequest], profiles: [AgentProfile], rates: [AgentModelPricing]? = nil) {
        let date = AgentModelPricingCatalog.currentDate()
        for (index, request) in requests.enumerated() {
            for profile in profiles {
                var quoted = request
                if let rates, let model = profile.modelID {
                    quoted.approvedPricing = AgentModelPricingCatalog.lookup(
                        providerID: profile.providerID, modelID: model, in: rates, on: date)
                }
                items.append(.init(id: items.count, sample: index + 1, profile: profile, request: quoted))
            }
        }
    }

    package var remaining: [Item] { items.filter { $0.outcome.canContinue } }

    package func item(id: Int) -> Item? {
        guard items.indices.contains(id) else { return nil }
        return items[id]
    }

    package mutating func record(id: Int, outcome: Outcome) {
        guard items.indices.contains(id), items[id].outcome.canContinue else { return }
        items[id].outcome = outcome
    }
}

package struct AgentExtensionLabReceipt: Sendable {
    package let response: AgentChatResponse
    package let elapsedSeconds: Double
    package let estimatedMicrosUSD: Int64?
    package let needsBillingReview: Bool
    package var pricingVersion: String? = nil
}

extension AgentProviderClient {
    /// Called only from an explicit Pack editor review. It uses the same
    /// pinned-target check, budget ledger and execution journal as collaboration.
    package func runExtensionLab(_ request: AgentChatRequest, profile: AgentProfile,
                                 executionID: UUID = UUID(), scopeID: UUID,
                                 budgetMicrosUSD: Int64) async throws -> AgentExtensionLabReceipt {
        guard profile.mode == .officialAPI, let model = profile.modelID else {
            throw AgentExtensionLabError.unavailable
        }
        let approval = try AgentCollaborationRequestApproval(
            profileID: profile.id, providerID: profile.providerID, modelID: model, request: request)
        let start = ContinuousClock.now
        let response: AgentChatResponse
        do {
            response = try await sendApproved(request, profileID: profile.id, executionID: executionID,
                budgetScopeID: scopeID, runBudgetLimitMicrosUSD: budgetMicrosUSD,
                approvedTarget: approval, isExtensionLab: true, beforeDispatch: {})
        } catch {
            // Human billing review can clear the pause independently. The
            // execution journal still decides whether this request can be sent.
            if await mayHaveDispatchedExtensionLabExecution(executionID) {
                throw AgentExtensionLabError.outcomeUnknown
            }
            if await pendingExtensionLabCharges().contains(where: { $0.executionID == executionID }) {
                throw AgentExtensionLabError.outcomeUnknown
            }
            throw error
        }
        let components = start.duration(to: .now).components
        let reservation = await collaborationCostReservations(scopeID: scopeID)
            .first { $0.executionID == executionID }
        return .init(response: response,
                     elapsedSeconds: Double(components.seconds) + Double(components.attoseconds) / 1e18,
                     estimatedMicrosUSD: reservation?.actualMicrosUSD,
                     needsBillingReview: reservation?.state != .settled,
                     pricingVersion: reservation?.pricingVersion)
    }
}
