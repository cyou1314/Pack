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
                return "等待另设复核所需材料 · \(reviewReady)/\(reviewTotal) 已冻结"
            }
            if child == .waiting && handoffAwaiting { return "等待领取接力；子群尚未回传" }
            if child == .waiting { return "等待子群回传" }
            if handoffAwaiting { return "等待已指派成员领取接力" }
            if status == "blocked" { return "已阻塞，需检查原任务" }
            if reviewTotal > 0 { return status == "open" ? "复核材料已冻结，待另设复核成员领取" : "另设复核尚未交付" }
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

    enum FrozenText: String, Decodable {
        case sameText = "same_text"
        case changed
        case notDelivered = "not_delivered"
        case excerptOnly = "excerpt_only"
        case unknown
    }

    struct BatchRow: Decodable, Equatable, Identifiable {
        let taskID: Int
        let progress: Observation
        let frozenText: FrozenText?
        var id: Int { taskID }
        enum CodingKeys: String, CodingKey {
            case taskID = "task_id", progress, frozenText = "frozen_text"
        }
    }

    struct BatchScope: Decodable, Equatable {
        let hubID: String
        let actorID: Int
        let roomID: Int
        let operationID: String

        enum CodingKeys: String, CodingKey {
            case hubID = "hub_id", actorID = "actor_id", roomID = "room_id", operationID = "operation_id"
        }
    }

    let version: Int
    let roomID: Int
    let taskID: Int
    let progress: Observation?
    let batch: [BatchRow]?
    let batchScope: BatchScope?

    /// A frozen review can predate a revision. Never promote a text
    /// comparison to approval; older Hubs provide no comparison at all.
    var reviewWarning: String? {
        guard let batch, let review = batch.last?.progress,
              review.reviewTotal > 0 else { return nil }
        guard review.reviewReady == review.reviewTotal else {
            if review.reviewReady > 0 || ["review", "done"].contains(review.status) {
                return "复核材料记录不完整，无法比对本批交稿。"
            }
            return nil
        }
        let warnings = batch.dropLast().compactMap { row -> String? in
            let item = "分工 #\(row.taskID)"
            switch row.frozenText ?? .unknown {
            case .changed: return "\(item) 与复核时的文字不同，请核对新版。"
            case .notDelivered: return "\(item) 当前未交稿，不能沿用旧复核。"
            case .excerptOnly: return "\(item) 复核材料仅有节选，全文未比对。"
            case .unknown: return "\(item) 无法比对复核时的文字。"
            case .sameText: return nil
            }
        }
        return warnings.isEmpty ? nil : warnings.joined(separator: "\n")
    }

    /// Copyable metadata only. Never interpret an AI result as a command,
    /// reconstruct a missing receipt, or report a prior review as new approval.
    var deliveryText: String? {
        guard let batch, !batch.isEmpty else { return nil }
        let work = batch.filter { $0.progress.reviewTotal == 0 }
        let reviewer = batch.first { $0.progress.reviewTotal > 0 }
        let accepted = work.filter { $0.progress.status == "done" }.count
        let waiting = work.filter { $0.progress.status == "review" }.count
        var lines = ["分工 \(work.count) 项 · \(accepted) 项已验收 · \(waiting) 项已交稿，待验收"]
        if let reviewWarning { lines.append(reviewWarning) }
        for row in batch {
            let label = row.progress.reviewTotal > 0 ? "另设复核" : "分工"
            let status = row.progress.status == "done" ? "Hub 标记已验收" : row.progress.stage
            lines.append("\(label) #\(row.taskID)：\(status)\n\(row.progress.dispatchNote)")
        }
        if let reviewer, reviewer.progress.reviewReady == reviewer.progress.reviewTotal {
            lines.append("复核材料是当时冻结的版本，后续改稿不能视为已复核。比对仅限任务标题和交稿文字，不含附件，也不代表验收。")
        } else if reviewer == nil {
            lines.append("本批未另设复核。")
        }
        if reviewer != nil {
            lines.append("这里只显示 Hub 记录的分工。是否为不同真实人员、账号或模型，以及旧任务的实际独立性，均未核实。")
        }
        return lines.joined(separator: "\n\n")
    }

    enum CodingKeys: String, CodingKey {
        case version, progress, batch
        case roomID = "room_id", taskID = "task_id", batchScope = "batch_scope"
    }

    static func read(_ client: HubClient, room: Int, task: Int, proof: RoomTeamBatchProof? = nil) async throws -> Self {
        var arguments: [String: Any] = ["room_id": room, "task_id": task]
        if let proof {
            guard proof.valid, proof.scope.roomID == room, proof.taskIDs.contains(task) else {
                throw HubError.badResponse("invalid originating dispatch")
            }
            arguments["expected_hub_id"] = proof.scope.hubID
            arguments["expected_actor_id"] = proof.scope.actorID
            arguments["expected_operation_id"] = proof.operationKey
        }
        let data = try await client.roomWorkerCall("room_team_progress", arguments)
        let decoder = JSONDecoder()
        // Nested fields are machine identifiers, not localized user text.
        let payload = try JSONSerialization.data(withJSONObject: data)
        let value = try decoder.decode(Self.self, from: payload)
        guard value.version == 1, value.roomID == room, value.taskID == task,
              data.keys.contains("progress") else {
            throw HubError.badResponse("invalid team progress receipt")
        }
        func valid(_ p: Observation) -> Bool {
            p.reviewTotal >= 0 && p.reviewTotal <= 5 && (0...p.reviewTotal).contains(p.reviewReady)
                && (p.checkpointRevision.map({ $0 > 0 }) ?? true)
        }
        if let p = value.progress {
            guard valid(p), !p.handoffAwaiting || p.assignee?.isEmpty == false else {
                throw HubError.badResponse("invalid team progress fields")
            }
        }
        guard (value.batch != nil) == (proof != nil), (value.batchScope != nil) == (proof != nil) else {
            throw HubError.badResponse("unverified team batch")
        }
        if let batch = value.batch, let scope = value.batchScope, let proof {
            guard scope.hubID == proof.scope.hubID, scope.actorID == proof.scope.actorID,
                  scope.roomID == room, scope.operationID == proof.operationKey,
                  batch.map(\.taskID) == proof.taskIDs else { throw HubError.badResponse("team batch scope changed") }
            let ids = batch.map(\.taskID)
            let reviewers = batch.filter { $0.progress.reviewTotal > 0 }
            guard value.progress != nil, (1...6).contains(ids.count), ids.contains(task),
                  ids.allSatisfy({ $0 > 0 }), ids.count == Set(ids).count,
                  batch.allSatisfy({ $0.progress.assignee == nil && valid($0.progress) }),
                  reviewers.count <= 1,
                  reviewers.first.map({ $0.taskID == ids.last && $0.progress.reviewTotal == ids.count - 1 }) ?? true
            else { throw HubError.badResponse("invalid team delivery") }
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
                            if let warning = receipt.reviewWarning {
                                Label(warning, systemImage: "exclamationmark.triangle")
                                    .foregroundStyle(.orange)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if let report = receipt.deliveryText {
                                DisclosureGroup("本批交付单") {
                                    Text(verbatim: report)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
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
                    let response = try await state.readScopedRoomTeamProgress(target: requested.target, taskID: requested.taskID)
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
