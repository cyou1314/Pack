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

    enum QueueExclusion: String, Equatable {
        case memberUnverified = "群内成员身份不明确"
        case readOnly = "只读成员，不能承担队列分工"
        case external = "外部成员，不纳入队列推荐"
        case providerMissing = "未配置队列成员来源"
        case observationMissing = "没有该成员的 Hub 观测记录"
        case observationConflicts = "Hub 观测与成员身份或来源不一致"
        case heartbeatUnknown = "心跳缺失或时间无效"
        case heartbeatStale = "心跳超过 45 秒"
        case quotaUnknown = "周用量未知或数据无效"
        case quotaTimeUnknown = "周用量更新时间缺失或无效"
        case quotaStale = "周用量超过 4 分钟未更新"
        case quotaAtThreshold = "已见周用量达到 95% 提示阈值"
        case quotaReset = "周额度重置时间已到或无法核实"
        case unavailable = "本房间未确认空闲，或接入状态未就绪"
    }

    struct QueueEvidence: Equatable {
        let name: String
        let heartbeat: Double?
        let quotaUpdated: Double?
        let used: Double?
        let exclusion: QueueExclusion?

        var reason: String {
            exclusion?.rawValue ?? "近期心跳和周用量有效，且本房间未见执行中任务"
        }
    }

    struct QueueAdvice: Equatable {
        let suggestions: [Suggestion]
        let evidence: [QueueEvidence]
    }

    static func queueAdvice(roster: [PackRoomTeam.Member], statuses: [Status], now: Double) -> QueueAdvice {
        guard now.isFinite else { return .init(suggestions: [], evidence: []) }
        let rows = Dictionary(grouping: statuses, by: \.name)
        let names = Dictionary(grouping: roster, by: \.name)
        let ids = Dictionary(grouping: roster, by: \.id)
        var suggestions: [Suggestion] = []
        var evidence: [QueueEvidence] = []

        func timestamp(_ value: Double?) -> Double? {
            // An invalid display timestamp never becomes positive evidence.
            guard let value, value.isFinite, value >= 0, value <= now else { return nil }
            return value
        }

        // API estimates are separate and not part of queue advice.
        for member in roster where !member.localAPI {
            var observed: Status?
            func exclusion() -> QueueExclusion? {
                guard member.id > 0, member.name != "owner", !member.name.isEmpty,
                      names[member.name]?.count == 1, ids[member.id]?.count == 1 else { return .memberUnverified }
                if member.accessMode == "readonly" { return .readOnly }
                if member.kind == "external" { return .external }
                guard let provider = member.provider, !provider.isEmpty else { return .providerMissing }
                guard let reports = rows[member.name] else { return .observationMissing }
                guard reports.count == 1, let row = reports.first,
                      row.name.utf8.elementsEqual(member.name.utf8), row.provider == provider
                else { return .observationConflicts }
                observed = row
                guard let heartbeat = row.heartbeat, heartbeat.isFinite, now - heartbeat >= 0
                else { return .heartbeatUnknown }
                guard (0.0...45.0).contains(now - heartbeat) else { return .heartbeatStale }
                guard let used = row.used, used.isFinite, used >= 0, used <= 100 else { return .quotaUnknown }
                guard let updated = row.updated, updated.isFinite, now - updated >= 0
                else { return .quotaTimeUnknown }
                guard (0.0...240.0).contains(now - updated) else { return .quotaStale }
                guard used < 95 else { return .quotaAtThreshold }
                guard row.reset.map({ $0.isFinite && $0 > now }) ?? true else { return .quotaReset }
                guard row.idle else { return .unavailable }
                return nil
            }

            let reason = exclusion()
            let rawUsed = observed?.used
            let used = rawUsed.flatMap { $0.isFinite && (0.0...100.0).contains($0) ? $0 : nil }
            evidence.append(.init(name: member.name, heartbeat: timestamp(observed?.heartbeat),
                                  quotaUpdated: timestamp(observed?.updated), used: used, exclusion: reason))
            if reason == nil, let used {
                suggestions.append(Suggestion(name: member.name, used: used))
            }
        }
        return .init(suggestions: suggestions.sorted { $0.used == $1.used ? $0.name < $1.name : $0.used < $1.used },
                     evidence: evidence)
    }

    static func suggest(roster: [PackRoomTeam.Member], statuses: [Status], now: Double) -> [Suggestion] {
        queueAdvice(roster: roster, statuses: statuses, now: now).suggestions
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
