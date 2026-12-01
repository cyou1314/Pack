import SwiftUI
import PackCore

/// Independent of the current Hub room or model credentials. Only local
/// metadata is loaded initially; the selected result is read on demand.
@MainActor
struct AgentExecutionHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var records: [AgentExecutionRecord] = []
    @State private var selection: UUID?
    @State private var response: AgentExecutionStoredResponse?
    @State private var errorMessage = ""
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("本机执行历史").font(.headline)
                Spacer()
                Button("刷新") { Task { await refresh() } }.disabled(loading)
                Button("关闭") { dismiss() }
            }
            Text("最近 100 条已完成的官方 API 执行（含协作任务）。不需要连接 Hub，不会重新调用模型或上传结果。")
                .font(.caption).foregroundStyle(.secondary)
            if !errorMessage.isEmpty {
                Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(alignment: .top, spacing: 10) {
                List(selection: $selection) {
                    ForEach(records, id: \.executionID) { record in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.modelID).font(.subheadline)
                            Text(record.updatedAt, style: .date).font(.caption)
                            Text(record.executionID.uuidString).font(.caption2).foregroundStyle(.secondary)
                        }.tag(record.executionID)
                    }
                }.frame(minWidth: 220, idealWidth: 260)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let response {
                            Text(response.providerID + " / " + response.modelID).font(.caption)
                            Text(verbatim: response.text).textSelection(.enabled)
                        } else {
                            Text(loading ? "正在读取本机记录…" : "请选择一条已完成记录。")
                                .foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }.frame(minHeight: 360)
        }
        .padding(16)
        .frame(minWidth: 660, idealWidth: 800, minHeight: 450)
        .task { await refresh() }
        .task(id: selection) { await loadSelected(selection) }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do {
            records = try await AgentManagementModel.shared.executionHistory()
            if !records.contains(where: { $0.executionID == selection }) {
                selection = records.first?.executionID
            }
            if selection == nil { response = nil }
        } catch {
            records = []
            selection = nil
            response = nil
            errorMessage = AgentManagementModel.describe(error)
        }
    }

    private func loadSelected(_ id: UUID?) async {
        response = nil
        errorMessage = ""
        guard let id else { return }
        do {
            let value = try await AgentManagementModel.shared.readExecutionResult(id)
            guard !Task.isCancelled, selection == id else { return }
            response = value
        } catch {
            guard !Task.isCancelled, selection == id else { return }
            errorMessage = "本机结果不可读或校验失败；原记录保留，不会重新请求模型。"
        }
    }
}
