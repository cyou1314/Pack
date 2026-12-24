import SwiftUI
import PackCore

/// Independent of the current Hub room or model credentials. Only local
/// metadata is loaded initially; the selected result is read on demand.
@MainActor
struct AgentExecutionHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var records: [AgentExecutionRecord] = []
    @State private var storage: AgentResultStorageStatus?
    @State private var uncommittedIDs: Set<UUID> = []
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
            Text("最近 100 条已完成记录及最多 100 条待核对结果。不需要连接 Hub，不会重新调用模型或上传结果。")
                .font(.caption).foregroundStyle(.secondary)
            if let storage {
                Text("结果存储：\(ByteCountFormatter.string(fromByteCount: storage.bytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: storage.byteLimit, countStyle: .file)) · \(storage.fileCount)/\(storage.fileLimit) 个文件")
                    .font(.caption).foregroundStyle(.secondary)
                Text("未提交对象 \(storage.uncommittedCount) · 缺失已提交对象 \(storage.missingCommittedCount)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !errorMessage.isEmpty {
                Text(errorMessage).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack(alignment: .top, spacing: 10) {
                List(selection: $selection) {
                    ForEach(records, id: \.executionID) { record in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.modelID).font(.subheadline)
                            if uncommittedIDs.contains(record.executionID) {
                                Text("待核对 · 未提交").font(.caption).foregroundStyle(.orange)
                            }
                            Text(record.updatedAt, style: .date).font(.caption)
                            Text(record.executionID.uuidString).font(.caption2).foregroundStyle(.secondary)
                        }.tag(record.executionID)
                    }
                }.frame(minWidth: 220, idealWidth: 260)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if let response {
                            if let selection, uncommittedIDs.contains(selection) {
                                Text("未提交的本机结果，缺少已提交的完整性哈希。仅供人工核对，不代表任务成功，不会用于自动恢复或重发。")
                                    .font(.caption).foregroundStyle(.orange)
                            }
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
            let completed = try await AgentManagementModel.shared.executionHistory()
            let uncommitted = try await AgentManagementModel.shared.uncommittedExecutionHistory()
            storage = try await AgentManagementModel.shared.executionStorageStatus()
            uncommittedIDs = Set(uncommitted.map(\.executionID))
            records = completed + uncommitted
            if !records.contains(where: { $0.executionID == selection }) {
                selection = records.first?.executionID
            }
            if selection == nil { response = nil }
            else { await loadSelected(selection) }
        } catch {
            records = []
            storage = nil
            uncommittedIDs = []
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
            let value: AgentExecutionStoredResponse
            if uncommittedIDs.contains(id) {
                value = try await AgentManagementModel.shared.inspectUncommittedExecutionResult(id)
            } else {
                value = try await AgentManagementModel.shared.readExecutionResult(id)
            }
            guard !Task.isCancelled, selection == id else { return }
            response = value
        } catch {
            guard !Task.isCancelled, selection == id else { return }
            errorMessage = "本机结果不可读或校验失败；原记录保留，不会重新请求模型。"
        }
    }
}
