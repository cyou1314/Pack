import SwiftUI
import PackCore

struct RoomTeamProgress: Decodable, Equatable {
    enum Dispatch: String, Decodable {
        case notClaimed = "not_claimed"
        case uncertain
        case executionRecorded = "execution_recorded"
        case resultRecorded = "result_recorded"
    }
    enum Child: String, Decodable { case none, waiting, returned }
    struct Observation: Decodable, Equatable {
        let status: String
        let assignee: String?
        let handoffAwaiting: Bool
        let checkpointRevision: Int?
        let dispatch: Dispatch
        let reviewTotal: Int
        let reviewReady: Int
        let child: Child

        enum CodingKeys: String, CodingKey {
            case status, assignee, dispatch, child
            case handoffAwaiting = "handoff_awaiting"
            case checkpointRevision = "checkpoint_revision"
            case reviewTotal = "review_total", reviewReady = "review_ready"
        }

        var stage: String {
            switch status {
            case "done": return "已验收"
            case "review": return "已交付，待本人验收"
            case "cancelled": return "已取消，取消不证明未扣费"
            default: break
            }
            if reviewTotal > 0 && reviewReady < reviewTotal {
                return "等待独立复核材料 · \(reviewReady)/\(reviewTotal) 已冻结"
            }
            if child == .waiting && handoffAwaiting { return "等待领取接力；子群尚未回传" }
            if child == .waiting { return "等待子群回传" }
            if handoffAwaiting { return "等待已指派成员领取接力" }
            if status == "blocked" { return "已阻塞，需检查原任务" }
            if reviewTotal > 0 { return status == "open" ? "复核材料已冻结，待独立成员领取" : "独立复核尚未交付" }
            return status == "open" ? "等待执行" : "尚未交付"
        }

        var dispatchNote: String {
            switch dispatch {
            case .notClaimed: return "Hub 记录：尚未认领，无执行登记。"
            case .uncertain: return "未确认外部是否发送或扣费。请核对原任务，不要重新派发。"
            case .executionRecorded: return "Hub 已记录执行。回执或费用仍待核对，不要重新派发。"
            case .resultRecorded: return "Hub 已记录结果；这不是服务商费用收据。"
            }
        }
    }

    let version: Int
    let roomID: Int
    let taskID: Int
    let progress: Observation?

    enum CodingKeys: String, CodingKey {
        case version, progress
        case roomID = "room_id", taskID = "task_id"
    }

    static func read(_ client: HubClient, room: Int, task: Int) async throws -> Self {
        let data = try await client.roomWorkerCall("room_team_progress", ["room_id": room, "task_id": task])
        let decoder = JSONDecoder()
        // Nested fields are machine identifiers, not localized user text.
        let payload = try JSONSerialization.data(withJSONObject: data)
        let value = try decoder.decode(Self.self, from: payload)
        guard value.version == 1, value.roomID == room, value.taskID == task,
              data.keys.contains("progress") else {
            throw HubError.badResponse("invalid team progress receipt")
        }
        if let p = value.progress {
            guard p.reviewTotal >= 0, p.reviewTotal <= 5, (0...p.reviewTotal).contains(p.reviewReady),
                  p.checkpointRevision.map({ $0 > 0 }) ?? true,
                  !p.handoffAwaiting || p.assignee?.isEmpty == false else {
                throw HubError.badResponse("invalid team progress fields")
            }
        }
        return value
    }
}

@MainActor
struct RoomTeamProgressCard: View {
    @ObservedObject var state: AppState
    let task: PackTask

    private struct Scope: Equatable {
        let target: AgentRoomReplyTarget
        let taskID: Int
        let updated: Double
        let refresh: UUID
    }

    @State private var expanded = false
    @State private var refresh = UUID()
    @State private var result: (Scope, RoomTeamProgress?)?

    private var scope: Scope? {
        guard expanded, state.mediaTrialSession != nil, state.tasks.contains(where: { $0.id == task.id }),
              let target = state.agentReplyTarget() else { return nil }
        return Scope(target: target, taskID: task.id, updated: task.updatedAt, refresh: refresh)
    }

    var body: some View {
        if state.mediaTrialSession != nil && state.agentReplyTarget() != nil, !task.isCollaborationTask {
            DisclosureGroup("协作恢复状态 · 只读", isExpanded: $expanded) {
                if let scope, let result, scope == result.0 {
                    if let receipt = result.1 {
                        if let p = receipt.progress {
                            Text(p.stage).font(.callout)
                            if let assignee = p.assignee { Text("当前指派：\(assignee)") }
                            if let revision = p.checkpointRevision { Text("已保存检查点 · 第 \(revision) 版") }
                            if p.child == .returned { Text("子群已回传") }
                            Text(p.dispatchNote).foregroundStyle(.secondary)
                        } else {
                            Text("普通任务，没有群内分工记录。").foregroundStyle(.secondary)
                        }
                    } else {
                        Text("无法确认进度，也不能判断是否已派发。请勿重复派发。").foregroundStyle(.secondary)
                    }
                    Button("刷新此任务进度") { refresh = UUID() }
                } else {
                    Text("读取当前房间的任务记录…").foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            .task(id: scope) {
                result = nil
                guard let requested = scope else { return }
                do {
                    let client = try state.collaborationClient(for: requested.target)
                    let response = try await RoomTeamProgress.read(client, room: requested.target.roomID, task: requested.taskID)
                    guard !Task.isCancelled, scope == requested else { return }
                    result = (requested, response)
                } catch {
                    if !Task.isCancelled, scope == requested { result = (requested, nil) }
                }
            }
            .onDisappear { result = nil }
        }
    }
}
