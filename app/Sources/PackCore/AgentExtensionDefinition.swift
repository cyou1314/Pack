import Foundation

package struct AgentExtensionInputField: Codable, Equatable, Identifiable, Sendable {
    package enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case shortText, paragraph, choice
        package var id: String { rawValue }
    }

    package var id = UUID()
    package var label: String
    package var kind: Kind = .shortText
    package var required = true
    package var options: [String] = []
    package var defaultValue = ""

    package init(label: String, kind: Kind = .shortText, required: Bool = true,
                 options: [String] = [], defaultValue: String = "") {
        self.label = label
        self.kind = kind
        self.required = required
        self.options = options
        self.defaultValue = defaultValue
    }

    var isValid: Bool {
        AgentExtensionConfiguration.validLabel(label)
            && (kind == .choice ? (1...12).contains(options.count)
                && Set(options).count == options.count
                && options.allSatisfy(AgentExtensionConfiguration.validLabel) : options.isEmpty)
            && defaultValue == defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
            && defaultValue.utf8.count <= 2_000
            && accepts(defaultValue)
    }

    func accepts(_ value: String) -> Bool {
        if value.isEmpty { return true }
        switch kind {
        case .shortText: return value.utf8.count <= 500 && !value.contains(where: \.isNewline)
        case .paragraph: return value.utf8.count <= 12_000
        case .choice: return options.contains(value)
        }
    }

    var normalized: Self {
        var value = self
        value.label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        value.options = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        value.defaultValue = defaultValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }
}

package struct AgentExtensionOutputSection: Codable, Equatable, Identifiable, Sendable {
    package var id = UUID()
    package var title: String

    package init(title: String) { self.title = title }
}

package struct AgentExtensionConfiguration: Codable, Equatable, Sendable {
    package let inputLabel: String
    package let skillNames: [String]
    package var inputFields: [AgentExtensionInputField]? = nil
    package var outputSections: [AgentExtensionOutputSection]? = nil
    package var githubReview: AgentGitHubReviewStep? = nil
    package var preparationSteps: [AgentExtensionPreparationStep]? = nil

    static let maximumFields = 8
    static let maximumSections = 6
    static let maximumSubmissionBytes = 12_000
    var minimumCatalogSchema: Int {
        if preparationSteps != nil { return 4 }
        if githubReview != nil { return 3 }
        return inputFields != nil || outputSections != nil ? 2 : 1
    }

    static func validLabel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 120
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.contains(where: \.isNewline) && !value.contains("【技能：")
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    var isValid: Bool {
        !inputLabel.isEmpty && inputLabel.utf8.count <= 120
            && !inputLabel.contains(where: \.isNewline) && !inputLabel.contains("【技能：")
            && skillNames.count <= 4 && Set(skillNames).count == skillNames.count
            && skillNames.allSatisfy {
                !$0.isEmpty && $0.unicodeScalars.count <= 80
                    && !$0.contains("【") && !$0.contains("】")
                    && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            }
            && (inputFields.map { fields in
                (1...Self.maximumFields).contains(fields.count) && fields.allSatisfy(\.isValid)
                    && Set(fields.map(\.id)).count == fields.count
                    && Set(fields.map(\.label)).count == fields.count
            } ?? true)
            && (outputSections.map { sections in
                (1...Self.maximumSections).contains(sections.count)
                    && sections.allSatisfy { Self.validLabel($0.title) }
                    && Set(sections.map(\.id)).count == sections.count
                    && Set(sections.map(\.title)).count == sections.count
            } ?? true)
            && (githubReview.map { $0.isValid(fields: inputFields ?? []) } ?? true)
            && hasValidPreparation
    }

    private var hasValidPreparation: Bool {
        guard let steps = preparationSteps else { return true }
        guard inputFields != nil, (1...5).contains(steps.count),
              Set(steps.map(\.id)).count == steps.count, steps.allSatisfy(\.isValid),
              steps.filter({ $0.kind == .github }).count == (githubReview == nil ? 0 : 1) else { return false }
        return steps.enumerated().allSatisfy { index, step in
            guard let ids = step.upstreamIDs else { return true }
            let available = Set(steps.prefix(index).filter { $0.kind != .confirm }.map(\.id))
            return Set(ids).count == ids.count && Set(ids).isSubset(of: available)
        }
    }
}

package enum AgentExtensionFormError: Error, Equatable {
    case required(String)
    case invalidField(String)
    case inputTooLarge
    case invalidOutput(expected: Int)
}

/// Editable values contain only extension definitions. Room inputs, active
/// versions and transient write credentials belong to their respective owners.
package struct AgentExtensionDraft: Sendable {
    private let familyID: UUID
    private let version: Int
    let base: AgentWorkflowTemplate?

    package var name: String
    package var mode: String
    package var workerCount: Int
    package var instructions: [String: String]
    package var budgetMicrosUSD: Int64
    package var inputLabel: String
    package var skillNames: [String]
    package var inputFields: [AgentExtensionInputField]
    package var outputSections: [AgentExtensionOutputSection]
    package var githubReview: AgentGitHubReviewStep?
    package var preparationSteps: [AgentExtensionPreparationStep]

    package static var fieldLimit: Int { AgentExtensionConfiguration.maximumFields }
    package static var sectionLimit: Int { AgentExtensionConfiguration.maximumSections }

    package init(from source: AgentWorkflowTemplate? = nil, copying: Bool = false) {
        base = copying ? nil : source
        familyID = base?.familyID ?? UUID()
        version = (base?.version ?? 0) + 1
        name = source?.name ?? ""
        mode = source?.mode ?? "focus"
        workerCount = source?.workerCount ?? 0
        instructions = source?.instructions ?? [:]
        budgetMicrosUSD = source?.budgetMicrosUSD ?? 500_000
        inputLabel = source?.extensionConfig?.inputLabel ?? "任务资料"
        skillNames = source?.extensionConfig?.skillNames ?? []
        inputFields = source?.extensionConfig?.inputFields ?? []
        outputSections = source?.extensionConfig?.outputSections ?? []
        githubReview = source?.extensionConfig?.githubReview
        preparationSteps = source?.extensionConfig?.preparationSteps ?? []
    }

    package static func documentReviewExample() -> Self {
        var draft = Self()
        draft.name = "资料审阅"
        draft.inputFields = [
            .init(label: "资料内容", kind: .paragraph),
            .init(label: "审查重点", required: false),
            .init(label: "输出语言", kind: .choice, options: ["中文", "English"], defaultValue: "中文")
        ]
        draft.outputSections = ["结论", "依据", "待确认事项"].map { .init(title: $0) }
        draft.instructions["answer"] = "按所选语言审阅输入资料。区分资料中的事实、推断和缺失信息，引用输入中的具体依据。"
        return draft
    }

    package static func githubReviewExample() -> Self {
        var draft = Self()
        draft.name = "GitHub 变更审阅"
        let link = AgentExtensionInputField(label: "GitHub PR 链接")
        draft.inputFields = [link, .init(label: "审查重点", required: false)]
        draft.githubReview = .init(repository: "cyou1314/pack", linkFieldID: link.id, includeDiffExcerpts: true)
        draft.outputSections = ["变更摘要", "待验证项", "证据链接"].map { .init(title: $0) }
        draft.instructions["answer"] = "按 GitHub 公开 PR 资料概括变更，区分通过、失败和未提供的检查。代码片段仅用于支持有限的判断，列出仍需核验的事项，并引用资料中包含的证据链接。"
        return draft
    }

    package func definition() throws -> AgentWorkflowTemplate {
        let roles = AgentWorkflowTemplate.roles(for: mode)
        let stepInstructions = Dictionary(uniqueKeysWithValues: roles.map {
            ($0, (instructions[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        })
        let config = AgentExtensionConfiguration(
            inputLabel: inputLabel.trimmingCharacters(in: .whitespacesAndNewlines),
            skillNames: skillNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
            inputFields: inputFields.isEmpty ? nil : inputFields.map(\.normalized),
            outputSections: outputSections.isEmpty ? nil : outputSections.map { section in
                var value = section
                value.title = section.title.trimmingCharacters(in: .whitespacesAndNewlines)
                return value
            }, githubReview: githubReview?.normalized,
            preparationSteps: preparationSteps.isEmpty ? nil : preparationSteps)
        let template = AgentWorkflowTemplate(familyID: familyID, version: version,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode, workerCount: workerCount,
            instructions: stepInstructions, budgetMicrosUSD: budgetMicrosUSD, extensionConfig: config)
        guard template.isValid else { throw AgentWorkflowCatalogError.invalidDraft }
        return template
    }
}

extension AgentWorkflowTemplate {
    package func extensionSource(input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let config = extensionConfig, config.inputFields == nil else {
            throw AgentWorkflowCatalogError.invalidDraft
        }
        guard !value.isEmpty else { throw AgentExtensionFormError.required(config.inputLabel) }
        guard value.utf8.count <= AgentExtensionConfiguration.maximumSubmissionBytes else {
            throw AgentExtensionFormError.inputTooLarge
        }
        return extensionSourcePrefix(config) + Self.disarmSkillMarkers(value)
    }

    package func extensionGitHubRequest(values: [UUID: String]) throws -> AgentGitHubReviewRequest? {
        guard let config = extensionConfig, let step = config.githubReview else { return nil }
        guard let field = config.inputFields?.first(where: { $0.id == step.linkFieldID }) else {
            throw AgentWorkflowCatalogError.invalidDraft
        }
        return try .init(link: values[field.id] ?? field.defaultValue, step: step)
    }

    package func extensionPreparationPlan(values: [UUID: String]) throws -> AgentExtensionPreparationPlan? {
        guard let config = extensionConfig, let steps = config.preparationSteps else { return nil }
        guard config.isValid else { throw AgentWorkflowCatalogError.invalidDraft }
        let github = try extensionGitHubRequest(values: values)
        let plans = try steps.map { step -> AgentExtensionPreparationPlan.Step in
            let action: AgentExtensionPreparationPlan.Step.Action
            switch step.kind {
            case .github:
                guard let github else { throw AgentWorkflowCatalogError.invalidDraft }
                action = .github(github)
            case .mcp:
                guard let scope = step.resource else { throw AgentWorkflowCatalogError.invalidDraft }
                action = .mcp(scope)
            case .assemble:
                guard let ids = step.upstreamIDs else { throw AgentWorkflowCatalogError.invalidDraft }
                action = .assemble(ids)
            case .confirm:
                action = .confirm
            }
            return .init(id: step.id, label: step.label, action: action)
        }
        return .init(steps: plans)
    }

    package func extensionSource(values: [UUID: String],
                                 githubEvidence: AgentGitHubReviewEvidence? = nil,
                                 preparation: AgentExtensionPreparationRun? = nil) throws -> String {
        guard let config = extensionConfig, let fields = config.inputFields, config.isValid,
              Set(values.keys).isSubset(of: Set(fields.map(\.id))) else {
            throw AgentWorkflowCatalogError.invalidDraft
        }
        let githubRequest = try extensionGitHubRequest(values: values)
        let toolSources: [String]
        if let plan = try extensionPreparationPlan(values: values) {
            guard let preparation, preparation.plan == plan, preparation.isComplete else {
                throw AgentExtensionPreparationError.incomplete
            }
            toolSources = preparation.evidence
        } else {
            guard githubRequest == githubEvidence?.request else { throw AgentGitHubReviewError.evidenceRequired }
            toolSources = githubEvidence.map { [$0.sourceText] } ?? []
        }
        let entries = try fields.compactMap { field -> String? in
            let value = (values[field.id] ?? field.defaultValue).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else {
                if field.required { throw AgentExtensionFormError.required(field.label) }
                return nil
            }
            guard field.accepts(value) else { throw AgentExtensionFormError.invalidField(field.label) }
            let submitted = field.id == config.githubReview?.linkFieldID ? (githubRequest?.pullRequestURL ?? value) : value
            return "【\(field.label)】\n" + Self.disarmSkillMarkers(submitted)
        }
        let sourceSections = entries + toolSources.map(Self.disarmSkillMarkers)
        let data = sourceSections.joined(separator: "\n\n")
        guard data.utf8.count <= AgentExtensionConfiguration.maximumSubmissionBytes else {
            throw AgentExtensionFormError.inputTooLarge
        }
        return extensionHeader(config) + (data.isEmpty ? "" : "\n\n" + data)
    }

    var deliveryInstruction: String? {
        guard let sections = extensionConfig?.outputSections else { return nil }
        let orderedTitles = sections.enumerated().map { "\($0.offset + 1). \($0.element.title)" }.joined(separator: "\n")
        return """

        最终结果格式：
        只返回一个 JSON 数组，恰好包含 \(sections.count) 个非空字符串，按下列栏目顺序填写。
        每个字符串只写对应内容。资料没有提供依据时请注明。不要附加标题、其他字段或数组外的内容。
        \(orderedTitles)
        """
    }

    package func extensionDelivery(_ response: String) throws -> String {
        guard let sections = extensionConfig?.outputSections else { return response }
        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.components(separatedBy: .newlines)
        let json = lines.count >= 3 && lines.first?.lowercased() == "```json" && lines.last == "```"
            ? lines.dropFirst().dropLast().joined(separator: "\n") : trimmed
        guard let values = try? JSONDecoder().decode([String].self, from: Data(json.utf8)),
              values.count == sections.count,
              values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw AgentExtensionFormError.invalidOutput(expected: sections.count)
        }
        return zip(sections, values).map { section, value in
            "【\(section.title)】\n" + value.trimmingCharacters(in: .whitespacesAndNewlines)
        }.joined(separator: "\n\n")
    }

    func extensionSourcePrefix(_ config: AgentExtensionConfiguration) -> String {
        let header = extensionHeader(config) + "\n\n"
        return config.inputFields == nil ? header + "\(config.inputLabel)：\n" : header
    }

    private func extensionHeader(_ config: AgentExtensionConfiguration) -> String {
        let markers = config.skillNames.map { "【技能：\($0)】" }.joined()
        return "【扩展】\(name)\(markers)"
    }

    private static func disarmSkillMarkers(_ input: String) -> String {
        // Only the declared skills become Hub references.
        input.replacingOccurrences(of: "【技能：", with: "［技能：")
    }
}

package struct AgentRoomExtension: Decodable, Equatable, Identifiable, Sendable {
    package let familyKey: String
    package let activeReference: String?
    package let previousReference: String?
    package let releaseRevision: Int?

    package var id: String { familyKey }

    package init(familyKey: String, activeReference: String?, previousReference: String?, releaseRevision: Int? = nil) {
        self.familyKey = familyKey
        self.activeReference = activeReference
        self.previousReference = previousReference
        self.releaseRevision = releaseRevision
    }

    enum CodingKeys: String, CodingKey {
        case familyKey = "family_id"
        case activeReference = "active_ref"
        case previousReference = "previous_ref"
        case releaseRevision = "release_revision"
    }
}
