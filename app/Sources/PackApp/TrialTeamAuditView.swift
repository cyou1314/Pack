import SwiftUI
import PackCore

@MainActor
struct TrialTeamAuditLauncher: View {
    @ObservedObject var state: AppState

    private struct Scope: Identifiable {
        let id = UUID()
        let session: PackTrialLaunch.Session
        let target: AgentRoomReplyTarget
    }

    @State private var scope: Scope?

    var body: some View {
        if let session = state.mediaTrialSession, state.currentRoom == "pack-main" {
            Button("协作核对…") {
                guard let target = state.agentReplyTarget() else { return }
                scope = Scope(session: session, target: target)
            }
            .disabled(state.agentReplyTarget() == nil || state.characterModeActive)
            .sheet(item: $scope) { item in
                TrialTeamAuditSheet(state: state, target: item.target,
                    ledger: TrialTeamAuditLedger(session: item.session, room: item.target.roomID))
            }
        }
    }
}

/// Each operation checks the on-disk checkpoint under lock. Independent windows
/// may open the same room but cannot both advance or confirm the same revision.
private actor TrialTeamAuditLedger {
    typealias Run = TrialTeamAudit
    private let store: TrialTeamAuditStore
    init(session: PackTrialLaunch.Session, room: Int) {
        store = TrialTeamAuditStore(session: session, room: room)
    }

    func load() throws -> Run? { try store.load() }
    func begin(_ request: Run.Request) throws -> Run { try store.begin(request) }
    func apply(_ action: Run.Action, to old: Run) throws -> Run { try store.apply(action, to: old) }
    func clear(_ old: Run) throws { try store.clear(old) }
}

@MainActor
private struct TrialTeamAuditSheet: View {
    typealias Run = TrialTeamAudit
    @ObservedObject var state: AppState
    let target: AgentRoomReplyTarget
    let ledger: TrialTeamAuditLedger

    @Environment(\.dismiss) private var dismiss
    @State private var original = ""
    @State private var candidate = ""
    @State private var scenario: Run.Scenario = .normal
    @State private var budget = 12
    @State private var run: Run?
    @State private var busy = false
    @State private var loaded = false
    @State private var failed = false
    @State private var clearing = false
    @State private var pause = false

    private var current: Bool {
        state.agentReplyTarget() == target && !state.characterModeActive
    }

    private var request: Run.Request {
        .init(original: original, candidate: candidate, scenario: scenario, budget: budget)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("协作核对 · \(target.room)").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.disabled(busy)
            }
            Text("离线逐行比对 · 使用本地规则模拟 AI 分工和额度，不读取聊天，不调用模型，不发群。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            if !current {
                Text("房间或连接已变化。请关闭，在原房间重新打开。")
            } else if failed {
                Text("未能确认本机保存结果。可能已在另一个窗口更新，或文件不可用。请重新读取，不要重复创建。")
                    .fixedSize(horizontal: false, vertical: true)
                Button("重新读取") { perform(.load) }.disabled(busy)
            } else if !loaded {
                ProgressView("读取本房间的核对进度…")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let run {
                            status(run)
                        } else {
                            editor
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                controls
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(minWidth: 610, minHeight: 505)
        .interactiveDismissDisabled(busy)
        .onAppear { if !loaded { perform(.load) } }
        .onDisappear { pause = true }
        .confirmationDialog("清除本房间的核对内容与检查点？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清除本地核对", role: .destructive) {
                if let run { perform(.clear(run)) }
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("把原始台词与分镜中的台词按相同行序粘贴。也可核对清单或提示词。")
            HStack(alignment: .top, spacing: 12) {
                input("原文", text: $original)
                input("待核文本", text: $candidate)
            }
            HStack {
                Button("试用台词样例") {
                    original = "No me mientas.\n¿Dónde está Mateo?\nAquí estoy."
                    candidate = "No me mientas.\n¿Dónde está Mateo?\nEstoy aquí."
                }.disabled(!original.isEmpty || !candidate.isEmpty)
                Spacer()
                Text("每栏最多 24 行、12 KiB").font(.caption)
            }
            Text("按行号逐字比对，不自动对齐插入行，不判断语义。忽略换行符类型，保留空行、空格和标点。")
                .font(.caption).foregroundStyle(.secondary)
            if let groups = try? request.groupPlan() {
                Text("计划：每 6 行一组，共 \(groups.count) 组 → 独立复核 → 整理差异 → 你确认。")
            } else if !original.isEmpty && !candidate.isEmpty {
                Text("请检查字节数、行数和空白内容。").foregroundStyle(.orange)
            }
            DisclosureGroup("模拟额度与故障") {
                Picker("模拟预算", selection: $budget) {
                    ForEach([6, 12, 20], id: \.self) { Text("\($0) 点").tag($0) }
                }
                Picker("执行情境", selection: $scenario) {
                    ForEach(Run.Scenario.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            Text("开始后两栏内容和进度会明文保存在当前试用目录，仅限 pack-main，不随工作空间备份。清除前，该工作空间不再是空白恢复目标。")
                .font(.caption).foregroundStyle(.secondary)
        }.disabled(busy)
    }

    private func input(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.subheadline)
            TextEditor(text: text).font(.body).frame(height: 128)
                .border(.quaternary).accessibilityLabel(Text(label))
        }
    }

    @ViewBuilder private func status(_ run: Run) -> some View {
        HStack {
            Text(run.needsBudget ? "模拟预算不足，已暂停" : run.phase.rawValue).font(.headline)
            Spacer()
            Text("模拟占用 \(run.spent) / \(run.limit) 点").monospacedDigit()
        }
        if let report = run.report {
            GroupBox("核对表") {
                Text(verbatim: report).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("确认只表示已查看核对表，不会替换原文或发送内容。")
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(run.groups, id: \.index) { group in
            HStack {
                Text(group.title)
                Spacer()
                Text(group.author ?? "未完成").foregroundStyle(.secondary)
            }
        }
        if let next = run.next {
            Text("下一步：\(next)").font(.callout)
        }
        Text("执行记录 · \(run.request.scenario.rawValue)").font(.subheadline)
        ForEach(run.history.indices, id: \.self) { i in
            Text("\(i + 1). \(run.history[i])").font(.callout)
        }
        DisclosureGroup("本次输入") {
            Text(verbatim: "原文\n" + run.request.original + "\n\n待核文本\n" + run.request.candidate)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var controls: some View {
        HStack {
            if let run {
                Button("清除本次…", role: .destructive) { clearing = true }.disabled(busy)
                Spacer()
                if busy {
                    Button(pause ? "本步保存后暂停" : "暂停") { pause = true }.disabled(pause)
                } else if run.canAccept {
                    Button("确认已查看") { perform(.action(.accept, run)) }.buttonStyle(.borderedProminent)
                } else if run.needsBudget {
                    Button("调至 20 模拟点并继续") { perform(.action(.raiseLimit, run)) }
                } else if run.canAdvance {
                    Button("继续核对") { perform(.action(.advance, run)) }.buttonStyle(.borderedProminent)
                }
            } else {
                Spacer()
                Button("开始并保存到本机") { perform(.begin(request)) }
                    .buttonStyle(.borderedProminent).disabled(busy || (try? request.groupPlan()) == nil)
            }
        }
    }

    private enum Operation {
        case load
        case clear(Run)
        case begin(Run.Request)
        case action(Run.Action, Run)
    }

    private func perform(_ op: Operation) {
        guard current, !busy else { return }
        busy = true
        failed = false
        pause = false
        Task { @MainActor in
            defer { busy = false }
            do {
                guard current, !pause else { return }
                switch op {
                case .load:
                    run = try await ledger.load()
                    loaded = true
                    return // Opening a saved checkpoint is not permission to continue.
                case .clear(let old):
                    try await ledger.clear(old)
                    run = nil
                    original = ""
                    candidate = ""
                    scenario = .normal
                    budget = 12
                    return
                case .begin(let request):
                    run = try await ledger.begin(request)
                    original = ""
                    candidate = ""
                case .action(let action, let old):
                    run = try await ledger.apply(action, to: old)
                }
                while current, !pause, let old = run, old.canAdvance {
                    run = try await ledger.apply(.advance, to: old)
                }
            } catch {
                failed = true
            }
        }
    }
}
