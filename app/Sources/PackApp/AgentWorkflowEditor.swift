import SwiftUI
import PackCore

func workflowBudgetMicros(_ value: String) -> Int64? {
    guard let dollars = Double(value), dollars.isFinite, dollars > 0, dollars <= 10_000 else { return nil }
    let amount = Int64((dollars * 1_000_000).rounded())
    return amount > 0 ? amount : nil
}

@MainActor
struct AgentWorkflowEditor: View {
    let model: AgentCollaborationViewModel
    let template: AgentWorkflowTemplate?
    let onSaved: (AgentWorkflowTemplate) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var mode: String
    @State private var workerCount: Int
    @State private var budget: String
    @State private var instructions: [String: String]
    @State private var busy = false
    @State private var feedback = ""

    init(model: AgentCollaborationViewModel, template: AgentWorkflowTemplate?,
         onSaved: @escaping (AgentWorkflowTemplate) -> Void) {
        self.model = model
        self.template = template
        self.onSaved = onSaved
        _name = State(initialValue: template?.name ?? "")
        _mode = State(initialValue: template?.mode ?? "focus")
        _workerCount = State(initialValue: template?.workerCount ?? 0)
        _budget = State(initialValue: String(format: "%.6f", Double(template?.budgetMicrosUSD ?? 500_000) / 1_000_000))
        _instructions = State(initialValue: template?.instructions ?? [:])
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(template == nil ? "新建工作流模板" : "保存工作流新版本").font(.headline)
            Form {
                TextField("模板名称", text: $name)
                Picker("协作模式", selection: $mode) {
                    Text("单 Agent").tag("focus")
                    Text("独立对比").tag("compare")
                    Text("分工与审查").tag("team")
                }
                .onChange(of: mode) { _, current in
                    workerCount = AgentWorkflowTemplate.workers(for: current).lowerBound
                }
                if mode != "focus" {
                    Stepper("参与 Agent 数量 · \(workerCount)", value: $workerCount,
                            in: AgentWorkflowTemplate.workers(for: mode))
                }
                TextField("默认运行预算（美元）", text: $budget)
                ForEach(AgentWorkflowTemplate.roles(for: mode), id: \.self) { role in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(Self.roleLabel(role)).font(.subheadline)
                        TextEditor(text: Binding(get: { instructions[role] ?? "" },
                                                set: { instructions[role] = $0 }))
                            .frame(minHeight: 60)
                            .border(.secondary.opacity(0.25))
                    }
                }
                Text("每次运行使用选中的群主消息。Agent、依赖结果授权和发布由群主当次确认。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !feedback.isEmpty { Text(feedback).foregroundStyle(.red) }
            HStack {
                Button("取消") { dismiss() }.disabled(busy)
                Spacer()
                Button("保存版本") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              workflowBudgetMicros(budget) == nil)
            }
        }
        .padding(16).frame(minWidth: 510, minHeight: 430)
        .interactiveDismissDisabled(busy)
    }

    private static func roleLabel(_ role: String) -> String {
        switch role {
        case "worker": return "分工执行的要求"
        case "review": return "独立审查的要求"
        case "independent-analysis": return "独立分析的要求"
        case "synthesis": return "汇总与验收的要求"
        default: return "直接回答的要求"
        }
    }

    private func save() async {
        guard !busy, let amount = workflowBudgetMicros(budget) else { return }
        busy = true
        defer { busy = false }
        let activeInstructions = Dictionary(uniqueKeysWithValues: AgentWorkflowTemplate.roles(for: mode).map {
            ($0, instructions[$0] ?? "")
        })
        do {
            let saved = try await model.saveWorkflow(name: name, mode: mode, workerCount: workerCount,
                instructions: activeInstructions, budgetMicrosUSD: amount, revising: template?.id)
            onSaved(saved)
        } catch AgentWorkflowTemplateError.staleVersion {
            feedback = "已有更新版本，请从模板列表打开最新版本。"
        } catch AgentWorkflowTemplateError.invalidDefinition {
            feedback = "请补齐每个角色的要求，并检查名称和预算长度。"
        } catch {
            feedback = "无法保存模板，请检查本机模板库。"
        }
    }
}
