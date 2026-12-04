import Darwin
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

    static func validReference(_ reference: String) -> Bool {
        let parts = reference.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.count == 32,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let version = Int(parts[1]), (1...999_999).contains(version),
              String(version) == String(parts[1]) else { return false }
        return true
    }

    var isValid: Bool {
        let roles = Self.roles(for: mode)
        return Self.validReference(id) && !roles.isEmpty && Self.workers(for: mode).contains(workerCount)
            && !name.isEmpty && name.utf8.count <= 160 && !name.contains(where: \.isNewline)
            && (1...10_000_000_000).contains(budgetMicrosUSD)
            && Set(roles) == Set(instructions.keys)
            && instructions.values.allSatisfy { !$0.isEmpty && $0.utf8.count <= 4_000 }
    }

    package func prompt(role: String, source: String) -> String? {
        guard let instruction = instructions[role], !source.isEmpty else { return nil }
        return instruction + "\n\n本次任务输入：\n" + source
    }

    package static let builtIns: [Self] = [
        .init(familyID: UUID(uuidString: "40638824-d690-4745-bf1e-3fa8606a7581")!,
              version: 1, name: "资料对比与报告", mode: "compare", workerCount: 1,
              instructions: [
                "independent-analysis": "独立核对资料，列出一致点、分歧、缺失证据和来源。",
                "synthesis": "复核获准的分析结果，整理带来源的对照报告，并列出仍待确认的问题。"
              ], budgetMicrosUSD: 500_000),
        .init(familyID: UUID(uuidString: "f22e051e-5f5e-4aae-ae4c-53d8389ce215")!,
              version: 1, name: "需求评审与决策", mode: "team", workerCount: 1,
              instructions: [
                "worker": "拆解需求，列出目标、依赖、风险、验收条件和待确认项。",
                "review": "独立审查获准的拆解结果，检查遗漏和假设，指出需要修订的条目。",
                "synthesis": "基于获准的拆解与复核意见，交付决策记录、修订项和可检验的验收条件。"
              ], budgetMicrosUSD: 500_000)
    ]
}

package enum AgentWorkflowTemplateError: Error, Equatable {
    case invalidDefinition
    case staleVersion
    case unsafeStorage
    case storageFull
}

/// The workspace actor serializes access, under the existing Agent workspace
/// lease. Each revision is appended so an older run can find its exact version.
struct AgentWorkflowCatalog {
    private static let limit = 256
    private static let maxBytes = 4 * 1024 * 1024
    private let directory: URL
    private let file: URL

    init(directory: URL) {
        self.directory = directory
        file = directory.appendingPathComponent("collaboration-workflows.json")
    }

    func list() throws -> [AgentWorkflowTemplate] {
        AgentWorkflowTemplate.builtIns + (try stored())
    }

    private func stored() throws -> [AgentWorkflowTemplate] {
        let attrs: [FileAttributeKey: Any]
        do { attrs = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        }
        let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true, attrs[.type] as? FileAttributeType == .typeRegular,
              let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value == geteuid(),
              let permissions = attrs[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0,
              let size = attrs[.size] as? NSNumber, (1...Self.maxBytes).contains(size.intValue) else {
            throw AgentWorkflowTemplateError.unsafeStorage
        }
        let data = try Data(contentsOf: file)
        guard data.count == size.intValue else { throw AgentWorkflowTemplateError.unsafeStorage }
        let templates = try JSONDecoder().decode([AgentWorkflowTemplate].self, from: data)
        let ids = (AgentWorkflowTemplate.builtIns + templates).map(\.id)
        guard templates.count <= Self.limit, templates.allSatisfy(\.isValid),
              Set(ids).count == ids.count else {
            throw AgentWorkflowTemplateError.unsafeStorage
        }
        return templates
    }

    func save(name: String, mode: String, workerCount: Int, instructions: [String: String],
              budgetMicrosUSD: Int64, revising: String?) throws -> AgentWorkflowTemplate {
        var templates = try stored()
        guard templates.count < Self.limit else { throw AgentWorkflowTemplateError.storageFull }
        let existing = AgentWorkflowTemplate.builtIns + templates
        let familyID: UUID
        let version: Int
        if let revising {
            guard let prior = existing.first(where: { $0.id == revising }),
                  !existing.contains(where: { $0.familyID == prior.familyID && $0.version > prior.version }) else {
                throw AgentWorkflowTemplateError.staleVersion
            }
            familyID = prior.familyID
            version = prior.version + 1
        } else {
            familyID = UUID()
            version = 1
        }
        let template = AgentWorkflowTemplate(familyID: familyID, version: version,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode, workerCount: workerCount,
            instructions: instructions.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) },
            budgetMicrosUSD: budgetMicrosUSD)
        guard template.isValid else { throw AgentWorkflowTemplateError.invalidDefinition }
        templates.append(template)
        let data = try JSONEncoder().encode(templates)
        guard data.count <= Self.maxBytes else { throw AgentWorkflowTemplateError.storageFull }
        let temp = directory.appendingPathComponent(".workflow-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: temp.path, contents: data,
                                              attributes: [.posixPermissions: 0o600]) else {
            throw AgentWorkflowTemplateError.unsafeStorage
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        let handle = try FileHandle(forWritingTo: temp)
        defer { try? handle.close() }
        try handle.synchronize()
        guard rename(temp.path, file.path) == 0 else { throw AgentWorkflowTemplateError.unsafeStorage }
        try AgentExecutionResultStore.syncDirectory(directory)
        return template
    }
}
