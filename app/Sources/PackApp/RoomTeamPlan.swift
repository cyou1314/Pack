import Foundation
import PackCore

/// Local-only authoring helper for the existing room-team editor. Suggestions
/// are not selections: this type cannot approve, dispatch, reassign or publish.
struct RoomTeamPlan {
    let goal: String
    let tasks: [String]

    init?(goal: String, memberCount: Int) {
        let query = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, goal.utf8.count <= 6_000, !goal.utf8.contains(0), memberCount >= 2 else { return nil }
        self.goal = goal

        // Every worker receives the existing shared brief unchanged. Generate
        // complementary perspectives, never reinterpret individual constraints
        // as separately authorized actions. Reserve a slot for the reviewer.
        let angles: [String]
        let text = query.lowercased()
        if ["剧本", "台词", "分镜", "剧集", "定妆", "角色设定", "storyboard", "dialogue"].contains(where: { text.contains($0) }) {
            angles = [
                "逐项核对目标与原文，按集、镜或行列出遗漏、增写、错序及台词差异。缺少原文时只列待补资料。",
                "从连续性检查人物身份、造型、道具、左右位置和前后镜头衔接，标注对应位置与依据。",
                "按目标检查语言、时长、画幅和交付格式。仅给出最小修改建议，不改写未要求变更的内容。"
            ]
        } else if ["代码", "回归测试", "编译", "仓库", "修复", "bug", "swift", "python", "pull request"].contains(where: { text.contains($0) }) {
            angles = [
                "分析现有行为、影响范围与原因，区分可复核的证据和推测，标出缺少的输入。",
                "提出最小改动方案和回滚步骤，注明涉及的位置、兼容性与数据保护边界。",
                "独立设计验收用例，覆盖正常、失败和恢复路径。给出预期结果，不把未跑的测试标为通过。"
            ]
        } else {
            angles = [
                "将共同目标拆成可验收的子项，指出依赖、必须保留的限制及缺少的信息。",
                "围绕共同目标给出可直接审阅的成果草案，逐项说明如何满足要求。",
                "独立检查边界情况、风险与反例，为每项给出可复现的验证方法和通过条件。"
            ]
        }
        let count = min(memberCount - 1, angles.count)
        var slots = Array(repeating: [String](), count: count)
        for (i, angle) in angles.enumerated() { slots[i % count].append(angle) }
        tasks = slots.map {
            $0.joined(separator: "\n") + "\n仅基于获准材料提出建议，不执行外部操作或付费调用。结尾列出已核实项和待确认项。"
        }
    }

    /// Never make a generated plan dispatchable by itself. The room editor
    /// enforces its usual roster, API consent, sender and backup checks too.
    func reviewChosen(brief: String, lanes: [PackRoomWorkItem], reviewer: String) -> Bool {
        guard goal.utf8.elementsEqual(brief.utf8), !reviewer.isEmpty, !lanes.isEmpty else { return false }
        return lanes.allSatisfy {
            !$0.member.isEmpty && $0.member != reviewer && !$0.backups.contains(reviewer)
        }
    }

    /// Standardized example, not a prediction of prompt size or a receipt.
    /// The existing payment flow remains the only authority for reservations.
    static func samplePrice(_ rate: AgentModelPricing) -> Int64? {
        try? AgentCostCalculator.actualCost(inputTokens: 1_000, outputTokens: 1_000, pricing: rate)
    }

    /// No secrets, messages or model prompts. A fresh quota report isn't a
    /// price quote or a guarantee that a member will accept a task.
    struct Status {
        let name: String
        let provider: String?
        let idle: Bool
        let heartbeat: Double?
        let used: Double?
        let updated: Double?
        let reset: Double?
    }

    struct Suggestion: Equatable {
        let name: String
        let used: Double
    }

    static func suggest(roster: [PackRoomTeam.Member], statuses: [Status], now: Double) -> [Suggestion] {
        guard now.isFinite else { return [] }
        let rows = Dictionary(grouping: statuses, by: \.name)
        let names = Dictionary(grouping: roster, by: \.name)
        let ids = Dictionary(grouping: roster, by: \.id)
        var suggestions: [Suggestion] = []
        for member in roster {
            guard member.id > 0, member.name != "owner", !member.name.isEmpty,
                  names[member.name]?.count == 1, ids[member.id]?.count == 1,
                  !member.localAPI, member.kind != "external", member.accessMode != "readonly",
                  let provider = member.provider, !provider.isEmpty,
                  let observed = rows[member.name], observed.count == 1, let row = observed.first,
                  row.name.utf8.elementsEqual(member.name.utf8), row.provider == provider, row.idle,
                  let heartbeat = row.heartbeat, heartbeat.isFinite, (0.0...45.0).contains(now - heartbeat),
                  let updated = row.updated, updated.isFinite, (0.0...240.0).contains(now - updated),
                  let used = row.used, used.isFinite, used >= 0, used < 95,
                  row.reset.map({ $0.isFinite && $0 > now }) ?? true else { continue }
            suggestions.append(Suggestion(name: member.name, used: used))
        }
        return suggestions.sorted { $0.used == $1.used ? $0.name < $1.name : $0.used < $1.used }
    }
}

// Shared by the real room editor and the loopback rehearsal. It contains
// only the explicit selection; the caller still owns all paid authority.
struct RoomTeamDispatch {
    let roomID: Int
    let title: String
    let brief: String
    let work: [PackRoomWorkItem]
    let reviewer: PackRoomWorkItem?
    let delegate: Bool
    let operation: UUID

    var arguments: [String: Any] {
        var value: [String: Any] = [
            "room_id": roomID, "title": title, "brief": brief, "lanes": work.map(\.arguments),
            "delegate": delegate, "operation_id": operation.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        ]
        if let reviewer { value["reviewer"] = reviewer.arguments }
        return value
    }

    func taskIDs(_ response: [String: Any]) throws -> [Int] {
        guard intVal(response["room_id"]) == roomID,
              let ids = response["task_ids"] as? [Int], ids.count == work.count + (reviewer == nil ? 0 : 1),
              ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else {
            throw HubError.badResponse("Team operation receipt could not be verified")
        }
        return ids
    }
}
