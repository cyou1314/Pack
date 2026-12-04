import Foundation

package struct AgentExtensionConfiguration: Codable, Equatable, Sendable {
    package let inputLabel: String
    package let skillNames: [String]

    var isValid: Bool {
        !inputLabel.isEmpty && inputLabel.utf8.count <= 120
            && !inputLabel.contains(where: \.isNewline) && !inputLabel.contains("【技能：")
            && skillNames.count <= 4 && Set(skillNames).count == skillNames.count
            && skillNames.allSatisfy {
                !$0.isEmpty && $0.unicodeScalars.count <= 80
                    && !$0.contains("【") && !$0.contains("】")
                    && !$0.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
            }
    }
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
    }

    package func definition() throws -> AgentWorkflowTemplate {
        let roles = AgentWorkflowTemplate.roles(for: mode)
        let stepInstructions = Dictionary(uniqueKeysWithValues: roles.map {
            ($0, (instructions[$0] ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        })
        let template = AgentWorkflowTemplate(familyID: familyID, version: version,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode, workerCount: workerCount,
            instructions: stepInstructions, budgetMicrosUSD: budgetMicrosUSD,
            extensionConfig: .init(inputLabel: inputLabel.trimmingCharacters(in: .whitespacesAndNewlines),
                skillNames: skillNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }))
        guard template.isValid else { throw AgentWorkflowCatalogError.invalidDraft }
        return template
    }
}

extension AgentWorkflowTemplate {
    package func extensionSource(input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let config = extensionConfig, !value.isEmpty, value.utf8.count <= 12_000 else {
            throw AgentWorkflowCatalogError.invalidDraft
        }
        let markers = config.skillNames.map { "【技能：\($0)】" }.joined()
        // The editable input is data. Only the declared skills become Hub
        // skill references, even if pasted material contains the marker.
        let source = value.replacingOccurrences(of: "【技能：", with: "［技能：")
        return "【扩展】\(name)\(markers)\n\n\(config.inputLabel)：\n\(source)"
    }
}

package struct AgentRoomExtension: Decodable, Equatable, Identifiable, Sendable {
    package let familyKey: String
    package let activeReference: String?
    package let previousReference: String?

    package var id: String { familyKey }

    enum CodingKeys: String, CodingKey {
        case familyKey = "family_id"
        case activeReference = "active_ref"
        case previousReference = "previous_ref"
    }
}
