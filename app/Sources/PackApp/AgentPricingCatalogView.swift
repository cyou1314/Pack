import SwiftUI
import PackCore

@MainActor
struct AgentPricingCatalogView: View {
    @ObservedObject var model: AgentManagementModel
    @State private var candidate: AgentPricingRelease?
    @State private var busy = false
    @State private var status = ""

    var body: some View {
        GroupBox("模型计价目录") {
            VStack(alignment: .leading, spacing: 8) {
                if model.pricingStorageUnavailable {
                    Text("本机计价目录无法读取。请核对该目录后再执行预算内任务。")
                        .font(.caption)
                } else {
                    Text(model.activePricingRelease.map { "当前使用 GitHub 第 \($0.revision) 版" } ?? "当前使用内置计价")
                        .font(.caption)
                }
                HStack {
                    Button("检查 GitHub 更新") { Task { await check() } }
                    if model.canRollbackPricing {
                        Button("恢复上一版") { Task { await restore() } }
                    }
                    Link("查看发布目录", destination: AgentPricingDirectory.publishedFile)
                }
                .disabled(busy || model.pricingStorageUnavailable)
                if let candidate {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("待确认 GitHub 第 \(candidate.revision) 版 · \(candidate.gitObject.prefix(12))")
                            .font(.caption.monospaced())
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(candidate.rates.enumerated()), id: \.offset) { row in
                                    rateRow(row.element)
                                }
                            }
                        }
                        .frame(maxHeight: 180)
                        Text("美元 / 百万 Token。应用后的费率用于新的任务审批。")
                            .font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("取消") { self.candidate = nil }
                            Button("应用这个版本") { Task { await apply(candidate) } }
                                .buttonStyle(.borderedProminent)
                        }.disabled(busy || model.pricingStorageUnavailable)
                    }
                }
                if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func rateRow(_ rate: AgentModelPricing) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(rate.providerID) · \(rate.modelID)").font(.caption.bold())
            Text("输入 \(money(rate.inputMicrosUSDPerMillionTokens)) · 输出 \(money(rate.outputMicrosUSDPerMillionTokens))")
                .font(.caption)
            HStack {
                Text(rate.effectiveUntil.map { "\(rate.effectiveFrom) 至 \($0)（不含）" } ?? "\(rate.effectiveFrom) 起")
                if let url = URL(string: rate.sourceURL) { Link("费率来源", destination: url) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func money(_ value: Int64) -> String {
        String(format: "$%.6f", Double(value) / 1_000_000)
    }

    private func check() async {
        guard !busy else { return }
        busy = true
        candidate = nil
        defer { busy = false }
        do {
            let release = try await model.checkPricingUpdate()
            if release == model.activePricingRelease {
                status = "已使用该版本。"
            } else {
                candidate = release
                status = ""
            }
        } catch {
            status = AgentManagementModel.describe(error)
        }
    }

    private func apply(_ release: AgentPricingRelease) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await model.applyPricing(release)
            candidate = nil
            status = "已应用 GitHub 第 \(release.revision) 版。"
        } catch {
            status = AgentManagementModel.describe(error)
        }
    }

    private func restore() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await model.rollbackPricing()
            candidate = nil
            status = "已恢复上一版计价。"
        } catch {
            status = AgentManagementModel.describe(error)
        }
    }
}
