import Foundation

/// A bounded, local rehearsal with a useful output: compare original and proposed
/// copy by line. No generic tools, remote actors or dispatch credentials exist here.
/// The "members" below are deterministic fixtures, not paid models or live quotas.
struct TrialTeamAudit: Codable, Equatable {
    enum Scenario: String, CaseIterable, Codable {
        case normal = "正常"
        case depleted = "发送前额度不足"
        case missed = "复核发现漏项"
        case unknown = "回执不明"
    }
    enum Phase: String, Codable {
        case work = "分组核对中"
        case review = "待独立复核"
        case assemble = "待整理"
        case held = "交付单待你确认"
        case accepted = "已确认核对表"
        case uncertain = "回执不明，禁止自动重发"
        case stopped = "没有合适成员，已停止"
    }
    enum Action: String, Codable { case advance, raiseLimit, accept }
    enum Problem: Error { case input, invalid, stopped, stale, unavailable }
    enum Role { case scan, check, assemble }

    struct Agent {
        let model: String
        let role: Role
        let unitCost: Int
        let quota: Int?
        let maxInput: Int

        static let roster: [Agent] = [
            .init(model: "未知额度", role: .scan, unitCost: 0, quota: nil, maxInput: 32768),
            .init(model: "轻量校对", role: .scan, unitCost: 1, quota: 2, maxInput: 1536),
            .init(model: "长文校对", role: .scan, unitCost: 2, quota: 4, maxInput: 32768),
            .init(model: "补位校对", role: .scan, unitCost: 3, quota: 4, maxInput: 32768),
            .init(model: "逐字复核", role: .check, unitCost: 2, quota: 2, maxInput: 32768),
            .init(model: "交付整理", role: .assemble, unitCost: 1, quota: 1, maxInput: 32768)
        ]
    }

    struct Group: Codable, Equatable {
        let index: Int
        let rows: [Int] // zero-based, never compared across groups
        var author: String?
        var changes: [Int] = []
        var excluded: [String] = []

        var title: String {
            let start = (rows.first ?? 0) + 1, end = (rows.last ?? 0) + 1
            return "第 \(index + 1) 组 · \(start)–\(end) 行"
        }
    }

    struct Request: Codable, Equatable {
        let original: String
        let candidate: String
        let scenario: Scenario
        let budget: Int
        var left: [String] { Self.lines(original) }
        var right: [String] { Self.lines(candidate) }

        // Normalize only line separators. Keep spaces, blank rows, punctuation
        // and Unicode composition; no semantic or translation quality claim.
        private static func lines(_ value: String) -> [String] {
            value.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        }

        func groupPlan() throws -> [Group] {
            guard [6, 12, 20].contains(budget),
                  [original, candidate].allSatisfy({
                      $0.utf8.count <= 12_288 &&
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  }) else { throw Problem.input }
            let count = max(left.count, right.count)
            guard count <= 24 else { throw Problem.input }
            return stride(from: 0, to: count, by: 6).map {
                Group(index: $0 / 6, rows: Array($0..<min(count, $0 + 6)))
            }
        }
    }

    let version: Int
    let id: UUID
    let trial: String
    let room: Int
    let request: Request
    private(set) var groups: [Group]
    private(set) var actions: [Action] = []
    private(set) var history: [String] = []
    private(set) var spent = 0
    private(set) var limit: Int
    private(set) var counts: [String: Int] = [:]
    private(set) var phase: Phase = .work
    private(set) var needsBudget = false

    init(trial: String, room: Int, request: Request, id: UUID = UUID()) throws {
        guard !trial.isEmpty, room > 0 else { throw Problem.input }
        version = 1
        self.id = id
        self.trial = trial
        self.room = room
        self.request = request
        groups = try request.groupPlan()
        limit = request.budget
    }

    var canAdvance: Bool { !needsBudget && [.work, .review, .assemble].contains(phase) }
    var canAccept: Bool { phase == .held }
    var showsReport: Bool { canAccept || phase == .accepted }
    var changes: [Int] { groups.flatMap(\.changes) }

    private func agent(for role: Role, excluding: [String] = [], input: Int) -> Agent? {
        Agent.roster.filter { candidate in
            guard candidate.role == role, candidate.maxInput >= input,
                  !excluding.contains(candidate.model), let quota = candidate.quota else { return false }
            return (counts[candidate.model] ?? 0) < quota
        }.min { $0.unitCost < $1.unitCost }
    }

    private func length(_ indices: [Int]) -> Int {
        let left = request.left, right = request.right
        return indices.reduce(0) { size, i in
            let source = left.indices.contains(i) ? left[i].utf8.count : 0
            let output = right.indices.contains(i) ? right[i].utf8.count : 0
            return size + source + output
        }
    }

    private func pendingAgent() -> Agent? {
        switch phase {
        case .work:
            guard let group = groups.first(where: { $0.author == nil }) else { return nil }
            return agent(for: .scan, excluding: group.excluded, input: length(group.rows))
        case .review:
            return agent(for: .check, excluding: groups.compactMap(\.author),
                         input: request.original.utf8.count + request.candidate.utf8.count)
        case .assemble: return agent(for: .assemble, input: changes.count)
        default: return nil
        }
    }

    var next: String? {
        guard let agent = pendingAgent() else { return nil }
        return "\(agent.model) · 预计 \(agent.unitCost) 点"
    }

    private func compare(_ group: Group) -> [Int] {
        let a = request.left, b = request.right
        return group.rows.filter { i in
            !a.indices.contains(i) || !b.indices.contains(i) || !a[i].utf8.elementsEqual(b[i].utf8)
        }
    }

    /// A second algorithm checks the worker's complete coverage, including
    /// absent rows and UTF-8 differences hidden by Unicode canonical equivalence.
    private func verified(_ group: Group) -> Bool {
        let a = request.left, b = request.right
        var expected: [Int] = []
        for i in group.rows {
            let left = i < a.count ? Data(a[i].utf8) : nil
            let right = i < b.count ? Data(b[i].utf8) : nil
            if left != right { expected.append(i) }
        }
        return expected == group.changes
    }

    /// One pure, bounded state transition. Replaying a saved record never
    /// performs I/O, creates a room, talks to a model or confirms publication.
    mutating func apply(_ action: Action) throws {
        guard actions.count < 20 else { throw Problem.stopped }
        switch action {
        case .accept:
            guard canAccept else { throw Problem.stopped }
            phase = .accepted
            history.append("已确认本地核对表；未修改原文，未发群。")
        case .raiseLimit:
            guard needsBudget, limit < 20 else { throw Problem.stopped }
            limit = 20
            needsBudget = false
            history.append("模拟预算调至 20 点，已用点数不清零。")
        case .advance:
            guard canAdvance else { throw Problem.stopped }
            try step()
        }
        actions.append(action)
    }

    private mutating func step() throws {
        guard let actor = pendingAgent() else {
            phase = .stopped
            history.append("合格成员或复核额度不足，未继续。")
            return
        }
        if request.scenario == .depleted && actions.isEmpty {
            // Definitive pre-send rejection: no reservation, no call.
            groups[0].excluded.append(actor.model)
            counts[actor.model] = actor.quota
            history.append("\(actor.model) 发送前确认额度不足，自动改派；未占点。")
            return
        }
        guard spent + actor.unitCost <= limit else {
            if limit < 20 { needsBudget = true } else { phase = .stopped }
            history.append("预算不足，保留进度；本步未发出。")
            return
        }
        spent += actor.unitCost
        counts[actor.model, default: 0] += 1
        if request.scenario == .unknown && actions.isEmpty {
            phase = .uncertain
            history.append("\(actor.model) 可能已接单，保留点数；不自动重发或接力。")
            return
        }
        switch phase {
        case .work:
            guard let i = groups.firstIndex(where: { $0.author == nil }) else { throw Problem.invalid }
            var findings = compare(groups[i])
            if request.scenario == .missed && actions.isEmpty, let row = groups[i].rows.first {
                // Omit one change, or flag a false positive for identical input.
                if findings.contains(row) { findings.removeAll { $0 == row } }
                else { findings.insert(row, at: 0) }
            }
            groups[i].changes = findings
            groups[i].author = actor.model
            history.append("\(groups[i].title) · \(actor.model) 已提交。")
            if groups.allSatisfy({ $0.author != nil }) { phase = .review }
        case .review:
            if let i = groups.firstIndex(where: { !verified($0) }) {
                guard let author = groups[i].author else { throw Problem.invalid }
                groups[i].excluded.append(author)
                groups[i].author = nil
                groups[i].changes = []
                history.append("\(actor.model) 发现结果不符，仅改派第 \(i + 1) 组。")
                phase = .work
            } else {
                phase = .assemble
                history.append("\(actor.model) 独立核对通过。")
            }
        case .assemble:
            phase = .held
            history.append("\(actor.model) 已整理 \(changes.count) 处行差异，等待本人确认。")
        default: throw Problem.invalid
        }
    }

    func validate(trial: String, room: Int) throws {
        guard self.trial == trial, self.room == room, version == 1, actions.count <= 20 else {
            throw Problem.invalid
        }
        var replay = try Self(trial: trial, room: room, request: request, id: id)
        for action in actions { try replay.apply(action) }
        guard replay == self else { throw Problem.invalid }
    }

    var report: String? {
        guard showsReport else { return nil }
        let a = request.left, b = request.right
        var result = ["逐行核对 · 共 \(groups.flatMap(\.rows).count) 行，\(changes.count) 处不一致。"]
        for i in changes {
            let left = a.indices.contains(i) ? "「\(a[i])」" : "（缺行）"
            let right = b.indices.contains(i) ? "「\(b[i])」" : "（缺行）"
            result.append("第 \(i + 1) 行\n原文\(left)\n待核\(right)")
        }
        return result.joined(separator: "\n\n")
    }
}

/// Local-only, redacted receipts for already confirmed rehearsals.
/// Deliberately retains no original text, diff text, prompts or report.
struct TrialTeamAuditHistory: Codable, Equatable {
    static let capacity = 4

    enum Issue: Error, Equatable { case invalid, full }

    struct Receipt: Codable, Equatable, Identifiable {
        let id: UUID
        let scenario: TrialTeamAudit.Scenario
        let rowCount: Int
        let changedRows: [Int] // One-based line numbers, not the lines themselves.
        let spent: Int
        let limit: Int

        fileprivate init(_ run: TrialTeamAudit) {
            id = run.id
            scenario = run.request.scenario
            rowCount = run.groups.flatMap(\.rows).count
            changedRows = run.changes.map { $0 + 1 }
            spent = run.spent
            limit = run.limit
        }

        fileprivate var isValid: Bool {
            (1...24).contains(rowCount) && changedRows.count <= rowCount
                && changedRows == Array(Set(changedRows)).sorted()
                && changedRows.allSatisfy { (1...rowCount).contains($0) }
                && [6, 12, 20].contains(limit) && spent > 0 && spent <= limit
        }
    }

    private let version: Int
    private let trial: String
    private let room: Int
    private(set) var entries: [Receipt] = []

    init(trial: String, room: Int) {
        version = 1
        self.trial = trial
        self.room = room
    }

    func validate(trial: String, room: Int) throws {
        guard version == 1, !trial.isEmpty, room > 0,
              self.trial == trial, self.room == room,
              entries.count <= Self.capacity, Set(entries.map(\.id)).count == entries.count,
              entries.allSatisfy(\.isValid) else { throw Issue.invalid }
    }

    mutating func retain(_ run: TrialTeamAudit) throws {
        guard run.phase == .accepted else { throw Issue.invalid }
        try run.validate(trial: trial, room: room)
        let receipt = Receipt(run)
        guard receipt.isValid else { throw Issue.invalid }
        if let saved = entries.first(where: { $0.id == receipt.id }) {
            guard saved == receipt else { throw Issue.invalid }
            return // Archive write can predate a completed active-file replacement.
        }
        guard entries.count < Self.capacity else { throw Issue.full }
        entries.append(receipt)
    }
}
