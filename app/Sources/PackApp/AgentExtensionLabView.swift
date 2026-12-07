import SwiftUI
import PackCore

@MainActor
private struct ExtensionModelPicker: View {
    let title: String
    let profiles: [AgentProfile]
    @Binding var selection: UUID?

    var body: some View {
        Picker(title, selection: $selection) {
            Text("选择官方 API Agent").tag(UUID?.none)
            ForEach(profiles) { profile in
                Text("\(profile.displayName) · \(profile.modelID ?? "")").tag(Optional(profile.id))
            }
        }
    }
}

@MainActor
struct AgentExtensionAuthoringView: View {
    let onUse: (AgentExtensionDraft) -> Void
    @ObservedObject private var agents = AgentManagementModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var brief = ""
    @State private var profileID: UUID?
    @State private var generated: AgentExtensionDraft?
    @State private var receipt: AgentExtensionLabReceipt?
    @State private var busy = false
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("用对话起草扩展").font(.headline)
            TextField("你想让 Pack 做什么？", text: $brief, axis: .vertical).lineLimit(4...9)
                .disabled(busy)
            ExtensionModelPicker(title: "起草 Agent", profiles: agents.extensionLabProfiles, selection: $profileID)
                .disabled(busy)
            if agents.extensionLabProfiles.isEmpty {
                Text("在 Agent 设置中准备已配置凭证和计价的 OpenAI 或 Gemini API Agent。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let request = try? AgentExtensionAuthoring.request(brief: brief) {
                DisclosureGroup("查看将发送给模型的请求") {
                    requestPreview([request])
                }
            }
            if let generated, let receipt {
                GroupBox(generated.name) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(generated.inputFields.map(\.label).joined(separator: "、"))
                        Text(generated.outputSections.map(\.title).joined(separator: "、"))
                        Text(labMetrics(receipt)).font(.caption)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !note.isEmpty { Text(note).font(.caption).textSelection(.enabled) }
            HStack {
                Button("关闭") { dismiss() }.disabled(busy)
                Spacer()
                if let generated {
                    Button("在编辑器打开草稿") { onUse(generated) }.buttonStyle(.borderedProminent)
                } else {
                    Button(busy ? "正在生成…" : "确认调用模型并生成") { Task { await generate() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || selected == nil || (try? AgentExtensionAuthoring.request(brief: brief)) == nil)
                }
            }
        }
        .padding(18).frame(minWidth: 570)
        .interactiveDismissDisabled(busy)
        .onChange(of: brief) { _, _ in generated = nil; receipt = nil; note = "" }
        .onChange(of: profileID) { _, _ in generated = nil; receipt = nil; note = "" }
        .task { await agents.refresh() }
    }

    private var selected: AgentProfile? { agents.extensionLabProfiles.first { $0.id == profileID } }

    private func generate() async {
        guard !busy, let profile = selected,
              let request = try? AgentExtensionAuthoring.request(brief: brief) else { return }
        busy = true
        defer { busy = false }
        note = ""
        do {
            let result = try await agents.runExtensionLab(request, profile: profile,
                scopeID: UUID(), budgetMicrosUSD: 500_000)
            guard !Task.isCancelled else { return }
            generated = try AgentExtensionAuthoring.draft(from: result.response.text)
            receipt = result
        } catch AgentExtensionLabError.invalidDraft {
            note = "模型返回的草稿未通过格式检查。可以修改描述后重新确认调用。"
        } catch {
            note = AgentManagementModel.describe(error)
        }
    }
}

@MainActor
struct AgentExtensionComparisonView: View {
    let template: AgentWorkflowTemplate
    @ObservedObject private var agents = AgentManagementModel.shared
    @Environment(\.dismiss) private var dismiss
    @State private var firstSample: String
    @State private var secondSample = ""
    @State private var firstID: UUID?
    @State private var secondID: UUID?
    @State private var results: [ResultRow] = []
    @State private var busy = false

    private struct ResultRow: Identifiable {
        let id = UUID()
        let sample: Int
        let profile: AgentProfile
        let receipt: AgentExtensionLabReceipt?
        let error: String?
    }

    init(template: AgentWorkflowTemplate, sample: String) {
        self.template = template
        _firstSample = State(initialValue: sample)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("用相同样例评估最终角色").font(.headline)
                TextField("样例一", text: $firstSample, axis: .vertical).lineLimit(3...6).disabled(busy)
                TextField("样例二（选填）", text: $secondSample, axis: .vertical).lineLimit(2...5).disabled(busy)
                ExtensionModelPicker(title: "Agent A", profiles: agents.extensionLabProfiles, selection: $firstID)
                    .disabled(busy)
                ExtensionModelPicker(title: "Agent B", profiles: agents.extensionLabProfiles, selection: $secondID)
                    .disabled(busy)
                if let requests {
                    Text("本次最多调用 \(requests.count * 2) 次。共享预算 \(money(template.budgetMicrosUSD))。")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("查看每个样例的实际请求") { requestPreview(requests) }
                }
                HStack {
                    Button("关闭") { dismiss() }.disabled(busy)
                    Spacer()
                    Button(busy ? "评估中…" : "确认调用并对比") { Task { await compare() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || pair == nil || requests == nil)
                }
                ForEach(results) { row in
                    GroupBox("样例 \(row.sample) · \(row.profile.displayName)") {
                        VStack(alignment: .leading, spacing: 6) {
                            if let receipt = row.receipt {
                                Text(labMetrics(receipt)).font(.caption)
                                if let output = try? template.extensionDelivery(receipt.response.text) {
                                    if template.extensionConfig?.outputSections != nil {
                                        Text("交付栏目完整").font(.caption)
                                    }
                                    Text(verbatim: output).textSelection(.enabled)
                                } else {
                                    Text("结果需要修订").font(.caption)
                                    Text(verbatim: receipt.response.text).textSelection(.enabled)
                                }
                            } else if let error = row.error {
                                Text(error).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.padding(18)
        }.frame(minWidth: 600, minHeight: 460)
            .interactiveDismissDisabled(busy)
            .task { await agents.refresh() }
    }

    private var pair: [AgentProfile]? {
        guard let first = agents.extensionLabProfiles.first(where: { $0.id == firstID }),
              let second = agents.extensionLabProfiles.first(where: { $0.id == secondID }),
              first.id != second.id else { return nil }
        return [first, second]
    }

    private var requests: [AgentChatRequest]? {
        let samples = secondSample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? [firstSample] : [firstSample, secondSample]
        return try? AgentExtensionComparison.requests(template: template, samples: samples)
    }

    private func compare() async {
        guard !busy, let pair, let requests else { return }
        busy = true
        defer { busy = false }
        results = []
        let scope = UUID()
        for (index, request) in requests.enumerated() {
            for profile in pair {
                guard !Task.isCancelled else { return }
                do {
                    let receipt = try await agents.runExtensionLab(request, profile: profile,
                        scopeID: scope, budgetMicrosUSD: template.budgetMicrosUSD)
                    results.append(.init(sample: index + 1, profile: profile, receipt: receipt, error: nil))
                } catch {
                    results.append(.init(sample: index + 1, profile: profile, receipt: nil,
                                         error: AgentManagementModel.describe(error)))
                }
            }
        }
    }
}

private func requestPreview(_ requests: [AgentChatRequest]) -> some View {
    VStack(alignment: .leading, spacing: 10) {
        ForEach(Array(requests.enumerated()), id: \.offset) { _, request in
            Text(verbatim: request.messages.map { "[\($0.role.rawValue)]\n\($0.text)" }.joined(separator: "\n\n"))
                .font(.caption).textSelection(.enabled)
        }
    }
}

private func money(_ micros: Int64) -> String {
    String(format: "$%.6f", Double(micros) / 1_000_000)
}

private func labMetrics(_ receipt: AgentExtensionLabReceipt) -> String {
    let response = receipt.response
    let model = response.reportedModelID ?? response.modelID
    let usage = response.usage
    let cost = receipt.estimatedMicrosUSD.map(money) ?? "待核实"
    return "\(model) · \(String(format: "%.2f", receipt.elapsedSeconds)) 秒 · \(usage.inputTokens.map(String.init) ?? "—") / \(usage.outputTokens.map(String.init) ?? "—") tokens · 估算 \(cost)"
}
