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
    @State private var scopeID = UUID()
    private let budgetMicrosUSD: Int64 = 500_000
    @State private var busy = false
    @State private var note = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("用对话起草扩展").font(.headline)
            TextField("你想让 Pack 做什么？", text: $brief, axis: .vertical).lineLimit(4...9)
                .disabled(busy)
            HStack {
                Text("本机样例").foregroundStyle(.secondary)
                Button("客户进度日报") { brief = "客户进度日报" }
                Button("短剧资产核对") { brief = "短剧资产核对" }
                Spacer()
                if let local = AgentExtensionAuthoring.localDraft(brief: brief) {
                    Button("本机起草「\(local.name)」") { onUse(local) }.buttonStyle(.borderedProminent)
                }
            }.disabled(busy)
            Text("本机仅支持这两类固定模板，不调用模型。使用手填资料，不连接 Notion 或 Google Drive，不定时群发。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("其他需求可选择调用模型起草（可能收费）").font(.subheadline)
            ExtensionModelPicker(title: "起草 Agent", profiles: agents.extensionLabProfiles, selection: $profileID)
                .disabled(busy)
            if agents.extensionLabProfiles.isEmpty {
                Text("如需模型起草，请在 Agent 设置中配置 OpenAI 或 Gemini API 凭证和计价。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let selected, let pricing = agents.modelPrice(for: selected) {
                Text("计价 \(pricing.pricingVersion)").font(.caption).foregroundStyle(.secondary)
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
            Text("此窗口累计起草预算上限 \(money(budgetMicrosUSD))。")
                .font(.caption).foregroundStyle(.secondary)
            ExtensionLabChargeNotice(agents: agents).disabled(busy)
            HStack {
                Button("关闭") { dismiss() }.disabled(busy)
                Spacer()
                if let generated {
                    Button("在编辑器打开草稿") { onUse(generated) }.buttonStyle(.borderedProminent)
                } else {
                    Button(busy ? "正在生成…" : "确认调用模型并生成") { Task { await generate() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || !agents.extensionLabCharges.isEmpty
                                  || selected == nil || (try? AgentExtensionAuthoring.request(brief: brief)) == nil)
                }
            }
        }
        .padding(18).frame(minWidth: 570)
        .interactiveDismissDisabled(busy)
        .onChange(of: brief) { _, _ in generated = nil; receipt = nil; note = "" }
        .onChange(of: profileID) { _, _ in generated = nil; receipt = nil; note = "" }
        .task { await agents.refresh(); await agents.refreshExtensionLabCharges() }
    }

    private var selected: AgentProfile? { agents.extensionLabProfiles.first { $0.id == profileID } }

    private func generate() async {
        guard !busy, let profile = selected,
              agents.extensionLabCharges.isEmpty,
              var request = try? AgentExtensionAuthoring.request(brief: brief),
              let pricing = agents.modelPrice(for: profile) else { return }
        request.approvedPricing = pricing
        busy = true
        defer { busy = false }
        note = ""
        do {
            let result = try await agents.runExtensionLab(request, profile: profile,
                scopeID: scopeID, budgetMicrosUSD: budgetMicrosUSD)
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
    @State private var run: AgentExtensionComparisonRun?
    @State private var scopeID = UUID()
    @State private var busy = false
    @State private var confirmingReset = false
    @State private var confirmingClose = false

    init(template: AgentWorkflowTemplate, sample: String) {
        self.template = template
        _firstSample = State(initialValue: sample)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("用相同样例评估最终角色").font(.headline)
                Group {
                    TextField("样例一", text: $firstSample, axis: .vertical).lineLimit(3...6)
                    TextField("样例二（选填）", text: $secondSample, axis: .vertical).lineLimit(2...5)
                    ExtensionModelPicker(title: "Agent A", profiles: agents.extensionLabProfiles, selection: $firstID)
                    ExtensionModelPicker(title: "Agent B", profiles: agents.extensionLabProfiles, selection: $secondID)
                }.disabled(busy || run != nil)
                if let requests {
                    Text("本次最多发送 \(run?.remaining.count ?? requests.count * 2) 个调用。此窗口累计共享预算 \(money(template.budgetMicrosUSD))。")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("查看每个样例的实际请求") { requestPreview(requests) }
                }
                if run == nil, let pair {
                    ForEach(pair) { profile in
                        if let pricing = agents.modelPrice(for: profile) {
                            Text("\(profile.displayName) · \(pricing.pricingVersion)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                ExtensionLabChargeNotice(agents: agents).disabled(busy)
                HStack {
                    Button("关闭") {
                        if run == nil { dismiss() } else { confirmingClose = true }
                    }.disabled(busy)
                        .confirmationDialog("关闭当前对比？", isPresented: $confirmingClose) {
                            Button("关闭并清除结果", role: .destructive) { dismiss() }
                            Button("取消", role: .cancel) {}
                        } message: {
                            Text("当前结果只保留在此窗口，账单和待核对记录不会清除。")
                        }
                    if run != nil {
                        Button("重新设置对比…") { confirmingReset = true }.disabled(busy)
                            .confirmationDialog("清除当前对比结果？", isPresented: $confirmingReset) {
                                Button("清除结果并重新设置", role: .destructive) { run = nil }
                                Button("取消", role: .cancel) {}
                            } message: {
                                Text("不会立即调用模型，也不会重置此窗口的累计预算。重新开始并确认调用后，之前成功的项也可能再次计费。")
                            }
                    }
                    Spacer()
                    Button(busy ? "评估中…" : (run == nil ? "确认调用并对比" : "继续未完成项")) {
                        if run == nil, let requests, let pair {
                            run = .init(requests: requests, profiles: pair, rates: agents.activePricingRates)
                        }
                        Task { await compare() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || !agents.extensionLabCharges.isEmpty ||
                        (run?.remaining.isEmpty ?? (pair == nil || requests == nil)))
                }
                ForEach(run?.items ?? []) { row in
                    GroupBox("样例 \(row.sample) · \(row.profile.displayName)") {
                        VStack(alignment: .leading, spacing: 6) {
                            switch row.outcome {
                            case .completed(let receipt):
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
                            case .pending:
                                Text("尚未调用。").font(.caption)
                            case .retryable(let error):
                                Text(error).textSelection(.enabled)
                            case .outcomeUnknown(let error):
                                Text(error).textSelection(.enabled)
                                Text("本项的请求结果不明，继续时不会重发本项。").font(.caption)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }.padding(18)
        }.frame(minWidth: 600, minHeight: 460)
            .interactiveDismissDisabled(busy || run != nil)
            .task { await agents.refresh(); await agents.refreshExtensionLabCharges() }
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
        guard !busy, agents.extensionLabCharges.isEmpty, let pending = run?.remaining, !pending.isEmpty else { return }
        busy = true
        defer { busy = false }
        for item in pending {
            guard !Task.isCancelled else { return }
            do {
                let receipt = try await agents.runExtensionLab(item.request, profile: item.profile,
                    executionID: item.executionID, scopeID: scopeID,
                    budgetMicrosUSD: template.budgetMicrosUSD)
                run?.record(id: item.id, outcome: .completed(receipt))
                if receipt.needsBillingReview { return }
            } catch {
                let message = AgentManagementModel.describe(error)
                if (error as? AgentExtensionLabError) == .outcomeUnknown {
                    run?.record(id: item.id, outcome: .outcomeUnknown(message))
                    return
                }
                run?.record(id: item.id, outcome: .retryable(message))
                if !agents.extensionLabCharges.isEmpty || Task.isCancelled { return }
            }
        }
    }
}

@MainActor
private struct ExtensionLabChargeNotice: View {
    @ObservedObject var agents: AgentManagementModel
    @State private var confirming = false
    @State private var reviewedIDs: Set<UUID> = []
    @State private var message = ""
    @State private var saving = false

    var body: some View {
        if !agents.extensionLabCharges.isEmpty {
            GroupBox("扩展试跑已暂停") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("请先到服务商核对待确认的调用和费用。")
                    ForEach(agents.extensionLabCharges, id: \.executionID) { charge in
                        Text("\(charge.updatedAt.formatted()) · 预留 \(money(charge.reservedMicrosUSD)) · \(charge.executionID.uuidString)")
                            .font(.caption).textSelection(.enabled)
                    }
                    if !message.isEmpty { Text(message).font(.caption) }
                    Button("我已核对账单…") {
                        reviewedIDs = Set(agents.extensionLabCharges.map(\.executionID))
                        confirming = true
                    }.disabled(saving)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .confirmationDialog("解除新的试跑暂停？", isPresented: $confirming) {
                Button("确认已核对") { Task { await acknowledge() } }
                Button("返回", role: .cancel) {}
            } message: {
                Text("本次确认会保留原费用记录与预留。下一次模型调用仍需单独确认。")
            }
        }
    }

    private func acknowledge() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await agents.acknowledgeExtensionLabCharges(reviewedIDs)
            message = ""
        } catch {
            await agents.refreshExtensionLabCharges()
            message = "待核对记录有变化，请刷新后再确认。"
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
    let price = receipt.pricingVersion.map { " · \($0)" } ?? ""
    return "\(model) · \(String(format: "%.2f", receipt.elapsedSeconds)) 秒 · \(usage.inputTokens.map(String.init) ?? "—") / \(usage.outputTokens.map(String.init) ?? "—") tokens · 估算 \(cost)\(price)"
}
