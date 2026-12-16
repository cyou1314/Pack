import SwiftUI
import PackCore

/// A trial entry point independent of a connected Hub or a visible roster.
@MainActor
struct TrialRoomTeamRecoveryButton: View {
    @ObservedObject var state: AppState
    @State private var showing = false

    var body: some View {
        if state.mediaTrialSession != nil {
            Button("派发保护…") { showing = true }
                .sheet(isPresented: $showing) {
                    RoomTeamRecoverySheet(state: state)
                }
        }
    }
}

@MainActor
private struct RoomTeamRecoverySheet: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var pending: RoomTeamPendingDispatch?
    @State private var unavailable = false
    @State private var loading = true

    func load() {
        do {
            pending = try state.localRoomTeamPendingDispatch()
            unavailable = false
        } catch {
            pending = nil
            unavailable = true
        }
        loading = false
    }

    var body: some View {
        VStack(alignment: .leading) {
            RoomTeamRecoveryPanel(state: state, pending: pending, unavailable: unavailable,
                                  loading: loading, reload: load, resolved: load)
            Button("关闭") { dismiss() }.frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(18)
        .frame(minWidth: 430)
        .task(id: state.collaborationScope) { load() }
    }
}

@MainActor
struct RoomTeamRecoveryPanel: View {
    @ObservedObject var state: AppState
    let pending: RoomTeamPendingDispatch?
    let unavailable: Bool
    let loading: Bool
    let reload: () -> Void
    let resolved: () -> Void
    @State private var busy = false
    @State private var seen: [Int]?
    @State private var note = ""

    var body: some View {
        GroupBox(pending == nil ? "派发保护" : "原派发待核对 · 已阻止新派发") {
            VStack(alignment: .leading, spacing: 6) {
                if let pending {
                    Text("提交编号 \(pending.operationKey.prefix(8))…")
                    if pending.stage == .prepared {
                        Text("只做了本机预留，未进入派发调用。可安全撤销这次预留。")
                        Button("撤销未发出的本机预留") { cancelPrepared(pending) }.disabled(busy)
                    } else {
                        if let seen, !seen.isEmpty {
                            Text("原 Hub 已记录任务 \(seen.map { "#\($0)" }.joined(separator: "、"))。请查看原房间的任务。")
                            Button("确认原批次已记录，解除保护") { lookUp(pending, acknowledge: true) }
                                .disabled(busy || !state.connected)
                        } else if seen != nil {
                            Text("原编号暂无可靠回执。这不代表未派发，保护仍在。")
                        }
                        if !state.connected { Text("Hub 未连接。暂只能查看本机状态，不会重发。") }
                        Button("只读核对原提交") { lookUp(pending, acknowledge: false) }
                            .disabled(busy || !state.connected)
                    }
                } else if loading {
                    Text("读取本机派发保护记录…")
                } else if unavailable {
                    Text("无法确认本机记录。请保留原目录，不要重复派发。")
                } else {
                    Text("当前没有待核对的本机派发。")
                }
                if !note.isEmpty { Text(note).foregroundStyle(.secondary) }
                Button("重新读取本机记录") { reload() }.disabled(busy)
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: pending) { _, _ in seen = nil; note = "" }
        .onChange(of: state.collaborationScope) { _, _ in seen = nil; note = "" }
        .onChange(of: state.connected) { _, _ in seen = nil; note = "" }
    }

    private func cancelPrepared(_ pending: RoomTeamPendingDispatch) {
        do { try state.cancelPreparedRoomTeamDispatch(pending); resolved() }
        catch { note = "原状态已变化或无法写入，未解除保护。请重新读取。"; reload() }
    }

    private func lookUp(_ pending: RoomTeamPendingDispatch, acknowledge: Bool) {
        guard !busy else { return }
        busy = true
        note = ""
        Task {
            defer { busy = false }
            do {
                if acknowledge {
                    guard let seen, !seen.isEmpty else { return }
                    try await state.acknowledgeRoomTeamPendingDispatch(pending, observedIDs: seen)
                    resolved()
                } else {
                    seen = try await state.readRoomTeamPendingDispatch(pending)
                }
            } catch {
                seen = nil
                note = "未确认原提交。核对原 Hub 和登录状态；派发保护仍在。"
            }
        }
    }
}
