import SwiftUI
import PackCore

enum AgentCollaborationEntry {
    case room
    case source(Int)
    case extensionSource(Int, AgentWorkflowVersion)
    case task(Int)
}

/// Functional UI only; the workspace owns approvals, credentials and execution.
@MainActor
final class AgentCollaborationViewModel: ObservableObject {
    static let executionOptedIn = PackTrialLaunch.current.session != nil
        || ProcessInfo.processInfo.environment["PACK_EXPERIMENTAL_COLLABORATION_UI"] == "1"

    struct Candidate: Identifiable {
        let profile: AgentProfile
        let binding: AgentHubMemberBinding
        var id: UUID { profile.id }
    }

    struct AgentCheck: Identifiable {
        let id: UUID
        let name: String
        let problem: String?
    }

    let target: AgentRoomReplyTarget
    private let state: AppState
    private let agents = AgentManagementModel.shared
    private var workspace: AgentCollaborationWorkspace?
    private var client: HubClient?
    private var ownerID: Int?
    private var execution: Task<Void, Never>?
    private let workflowCatalog = AgentWorkflowCatalog()
    private var historicalWorkflow: AgentWorkflowVersion?
    private var recoveredSource: (id: Int, workflowRef: String, body: String)?

    @Published private(set) var candidates: [Candidate] = []
    @Published private(set) var agentChecks: [AgentCheck] = []
    @Published private(set) var workflows: [AgentWorkflowVersion] = []
    @Published private(set) var workflowReadFailed = false
    @Published private(set) var loadingWorkflows = false
    @Published private(set) var preview: AgentCollaborationPreview?
    @Published private(set) var review: AgentCollaborationReview?
    @Published private(set) var localRuns: [AgentCollaborationLocalRun] = []
    @Published private(set) var available = false
    @Published private(set) var busy = false
    @Published private(set) var running = false
    @Published private(set) var cancelling = false
    @Published private(set) var note = ""
    @Published private(set) var publicationReview: AgentCollaborationPublicationReview?
    @Published private(set) var publicationFormatProblem: UUID?
    @Published var prompts: [String: String] = [:]
    @Published private(set) var restoredRequests: [String: AgentChatRequest]?
    @Published var grants: [String: Set<String>] = [:]
    @Published var budgetUSD = "0.50"

    init(state: AppState, target: AgentRoomReplyTarget, preferredWorkflow: AgentWorkflowVersion? = nil) {
        self.state = state
        self.target = target
        historicalWorkflow = preferredWorkflow
    }

    var targetCurrent: Bool { state.agentReplyTarget() == target }

    var sources: [RoomMessage] {
        guard targetCurrent else { return [] }
        return state.messages.filter { $0.author == "owner" && $0.kind == "chat" && !$0.deleted }
    }

    private func sourceBody(_ id: Int, workflowRef: String?) -> String? {
        guard targetCurrent else { return nil }
        if let recoveredSource, recoveredSource.id == id, recoveredSource.workflowRef == workflowRef {
            return recoveredSource.body
        }
        return sources.first { $0.id == id }?.body
    }

    private func recoverExtensionSource(_ id: Int, reference: String, client: HubClient) async throws {
        let body = try await client.readExtensionSubmission(roomID: target.roomID, messageID: id, reference: reference)
        guard targetCurrent, !Task.isCancelled else { throw CancellationError() }
        recoveredSource = (id, reference, body)
    }

    func load() async {
        guard !busy, !running else { return }
        busy = true
        available = false
        ownerID = nil
        client = nil
        defer { busy = false }
        do {
            let connection = try state.collaborationClient(for: target)
            client = connection
            do {
                workspace = try agents.collaborationServices()
            } catch {
                available = false
                note = AgentManagementModel.describe(error)
                return
            }
            await refreshLocal()
            guard Self.executionOptedIn else {
                available = false
                note = "协作执行未开启。可以查看任务和已有记录。"
                return
            }
            await agents.refresh()
            guard targetCurrent else { throw CancellationError() }
            let hub = try AgentHubMemberBindingStore.canonicalHubURL(target.hubURL)
            let roster = try? await connection.roomTeamRoster(room: target.room)
            guard targetCurrent else { throw CancellationError() }
            let permitted = roster?.scoped == true ? Set(roster?.members.map(\.name) ?? []) : nil
            var ready: [Candidate] = []
            agentChecks = agents.profiles.filter { $0.mode == .officialAPI }.map { profile in
                let binding = agents.hubBindings.first { $0.hubURL == hub && $0.profileID == profile.id }
                let problem: String?
                if !profile.enabledCapabilities.contains(.chat) {
                    problem = "未启用文本能力"
                } else if agents.credentialAvailability[profile.id] != .available {
                    problem = "API Key 不可用"
                } else if agents.modelPrice(for: profile) != nil {
                    if let binding {
                        if permitted?.contains(binding.memberName) == false {
                            problem = "此 Agent 未加入当前房间"
                        } else {
                            ready.append(.init(profile: profile, binding: binding))
                            problem = nil
                        }
                    } else {
                        problem = "尚未绑定当前 Hub"
                    }
                } else {
                    problem = "模型缺少可用计价"
                }
                return .init(id: profile.id, name: profile.displayName, problem: problem)
            }
            candidates = ready.sorted { $0.binding.memberID < $1.binding.memberID }
            ownerID = try await connection.collaborationCapability()
            guard targetCurrent else { throw CancellationError() }
            available = true
            if candidates.isEmpty {
                note = "暂无可执行 Agent。请在设置里添加有计价的官方 API 模型，保存本机密钥，并登记到当前 Hub。"
            } else if sources.isEmpty {
                note = "请选择群主发出的原始消息。可以先在当前房间发送一条测试消息。"
            } else {
                note = "连接、群主身份与协作执行入口均已确认。模型调用需要单独确认。"
            }
        } catch is CancellationError {
            available = false
            note = "当前房间或连接已变化，请返回原任务重开。"
        } catch {
            available = false
            note = "Hub 未确认群主协作能力。请核对 Hub 版本、群主凭证及 Hub 的协作开关。"
        }
    }

    func refreshWorkflows() async {
        guard Self.executionOptedIn, !loadingWorkflows else { return }
        loadingWorkflows = true
        defer { loadingWorkflows = false }
        do {
            workflows = try await workflowCatalog.latest().filter { $0.template.extensionConfig == nil }
            workflowReadFailed = false
        } catch is CancellationError {
            return
        } catch {
            workflowReadFailed = true
        }
    }

    var workflowChoices: [AgentWorkflowVersion] {
        guard let historicalWorkflow, !workflows.contains(where: { $0.id == historicalWorkflow.id }) else {
            return workflows
        }
        return workflows + [historicalWorkflow]
    }

    func reserve(sourceID: Int, mode: String, leader: UUID?, workers: Set<UUID>,
                 reviewer: UUID?, workflow: AgentWorkflowVersion?, revisionOf: UUID?) async {
        guard available, Self.executionOptedIn, targetCurrent, !busy, !running, let client, let ownerID,
              sourceID > 0,
              let leader, let lead = candidates.first(where: { $0.id == leader }) else { return }
        let peers = candidates.filter { workers.contains($0.id) }
        if let template = workflow?.template, template.mode != mode || template.workerCount != peers.count {
            note = "此工作流需要 \(template.workerCount) 个参与 Agent。"
            return
        }
        let check = candidates.first { $0.id == reviewer }
        let peerIDs = Set(peers.map(\.id))
        guard peerIDs == workers, !workers.contains(leader),
              check.map({ $0.id != leader && !workers.contains($0.id) }) ?? true else {
            note = "同一 Agent 不能承担多个独立角色。"; return
        }
        let calls: Int
        switch mode {
        case "focus" where peers.isEmpty && reviewer == nil: calls = 1
        case "compare" where (1...2).contains(peers.count) && reviewer == nil: calls = peers.count + 2
        case "team" where (1...3).contains(peers.count) && check != nil: calls = peers.count + 2
        default: note = "请按协作模式选择不同 Agent。"; return
        }
        busy = true
        defer { busy = false }
        do {
            if sourceBody(sourceID, workflowRef: workflow?.id) == nil,
               let workflow, workflow.template.extensionConfig != nil, revisionOf == nil {
                try? await recoverExtensionSource(sourceID, reference: workflow.id, client: client)
            }
            guard targetCurrent, !Task.isCancelled, sourceBody(sourceID, workflowRef: workflow?.id) != nil else {
                note = "无法读取原提交。请刷新房间并核对表单的版本与消息。"
                return
            }
            let result = try await client.reserveCollaboration(room: target.room,
                sourceMessageID: sourceID, mode: mode, leader: lead.binding.memberName,
                workers: peers.map { $0.binding.memberName },
                reviewer: check?.binding.memberName ?? "", maxCalls: calls, workflowRef: workflow?.id, revisionOf: revisionOf)
            let selected = Set([lead.binding.memberID] + peers.map { $0.binding.memberID }
                + (check.map { [$0.binding.memberID] } ?? []))
            guard targetCurrent, result.roomID == target.roomID,
                  result.sourceMessageID == sourceID, result.ownerID == ownerID,
                  result.mode == mode, result.maxCalls == calls,
                  result.steps.count == calls, Set(result.steps.map(\.memberID)) == selected,
                  result.status == "active" else {
                note = "Hub 返回的任务与所选方案不一致，未调用模型。"; return
            }
            try await install(result)
            note = restoredRequests == nil ? "已预留任务卡。请检查每一步将发给服务商的完整请求。" : "已恢复本机原授权请求，请重新审阅确认。"
        } catch {
            note = "预留未获得可靠回执；请先核对群聊任务卡。未调用模型。"
        }
    }

    func read(runID: UUID) async {
        await read { client in
            let result = try await client.readCollaboration(runID: runID)
            guard result.runID == runID else { throw AgentCollaborationWorkspaceError.invalidPreview }
            return result
        }
    }

    func read(taskID: Int) async {
        let roomID = target.roomID
        await read(ownerFencedTaskLookup: true) { client in
            try await client.readCollaboration(taskID: taskID, roomID: roomID)
        }
    }

    private func read(ownerFencedTaskLookup: Bool = false,
                      _ fetch: (HubClient) async throws -> AgentCollaborationPreview) async {
        // The Hub task-ID lookup itself checks owner and room, even with the
        // executor transport disabled. UUID lookup still requires capability.
        guard ownerFencedTaskLookup || (available && ownerID != nil),
              targetCurrent, !busy, !running, let client else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await fetch(client)
            guard targetCurrent, result.roomID == target.roomID,
                  ownerID.map({ result.ownerID == $0 }) ?? ownerFencedTaskLookup else {
                note = "任务不属于当前已确认的群聊。"; return
            }
            try await install(result)
            if result.returnedForRevision {
                note = "交付已打回。可用新的群主消息发起修订。"
            } else if let messageID = result.publicationMessageID {
                note = "最终结果已发布 · 消息 #\(messageID)"
            } else if !available {
                note = "协作执行未开启。可以查看任务和已有记录。"
            } else if result.status == "succeeded" {
                note = "任务已完成。可审阅本机保存的结果。"
            } else if result.status != "active" {
                note = "任务已结束。可查看本机执行记录。"
            } else if restoredRequests != nil {
                note = "已恢复原授权请求、预算和依赖授权，请审阅后继续。"
            } else if result.workflowRef != nil, workflow(for: result) == nil {
                if let reference = result.workflowRef, AgentWorkflowVersion.privateRepositoryID(for: reference) != nil {
                    note = "请在扩展中心重新连接此任务所用的私有仓库，再打开原任务。"
                } else {
                    note = "暂时无法读取这次任务在 GitHub 上锁定的模板版本。"
                }
            } else if sourceBody(result.sourceMessageID, workflowRef: result.workflowRef) != nil {
                note = "请审阅将发给服务商的请求与预算。"
            } else {
                note = "原消息未在当前会话中加载，且本机没有已授权请求。请先打开原消息。"
            }
        } catch { note = "无法读取该任务或本机请求档案，请核对连接与原任务。" }
    }

    private func install(_ value: AgentCollaborationPreview) async throws {
        // Clear the previous plan before a potentially failing restore.
        publicationFormatProblem = nil
        preview = nil
        review = nil
        restoredRequests = nil
        await refreshLocal()
        let restored = try await workspace?.savedRequests(for: value)
        if let reference = value.workflowRef, !workflowChoices.contains(where: { $0.id == reference }) {
            historicalWorkflow = try? await state.workflowVersion(reference: reference)
        }
        let template = workflow(for: value)
        if restored == nil, value.status == "active", value.revisionOf == nil,
           template?.extensionConfig != nil, let reference = value.workflowRef, let client,
           sourceBody(value.sourceMessageID, workflowRef: reference) == nil {
            try? await recoverExtensionSource(value.sourceMessageID, reference: reference, client: client)
        }
        guard targetCurrent, !Task.isCancelled else { throw CancellationError() }
        preview = value
        let text = sourceBody(value.sourceMessageID, workflowRef: value.workflowRef) ?? ""
        prompts = Dictionary(uniqueKeysWithValues: value.steps.map { step in
            let prompt = value.workflowRef == nil
                ? Self.defaultPrompt(role: step.role, source: text)
                : (template?.prompt(role: step.role, source: text) ?? "")
            return (step.key, prompt)
        })
        if let restored {
            restoredRequests = restored
            // Display all messages and their roles; execution uses the exact
            // restored request, not this read-only presentation string.
            prompts = restored.mapValues { request in
                request.messages.map { "[\($0.role.rawValue)]\n\($0.text)" }.joined(separator: "\n\n")
            }
        }
        grants = [:]
        budgetUSD = template.map { String(format: "%.6f", Double($0.budgetMicrosUSD) / 1_000_000) } ?? "0.50"
        if let saved = localRuns.first(where: { $0.id == value.runID }) {
            budgetUSD = String(format: "%.6f", Double(saved.maxRunMicrosUSD) / 1_000_000)
            grants = Dictionary(uniqueKeysWithValues: saved.steps.map { ($0.id, $0.allowedDependencyOutputs) })
        }
    }

    private static func defaultPrompt(role: String, source: String) -> String {
        let instruction: String
        switch role {
        case "worker": instruction = "独立完成分配的任务，给出结论及依据。"
        case "independent-analysis": instruction = "独立分析问题，不假设其他 Agent 的观点。"
        case "review": instruction = "审查任务及明确授权提供的参考结果，指出错误和缺口。"
        case "synthesis": instruction = "综合任务及明确授权提供的参考结果，给出最终结论。"
        default: instruction = "直接完成任务，给出可执行的答案。"
        }
        return source.isEmpty ? "" : instruction + "\n\n任务：\n" + source
    }

    private func workflowVersion(for preview: AgentCollaborationPreview) -> AgentWorkflowVersion? {
        workflowChoices.first { $0.id == preview.workflowRef && $0.template.mode == preview.mode }
    }

    func workflow(for preview: AgentCollaborationPreview) -> AgentWorkflowTemplate? {
        workflowVersion(for: preview)?.template
    }

    var hasRequestSource: Bool {
        guard let preview else { return false }
        if restoredRequests != nil { return true }
        guard preview.workflowRef == nil || workflow(for: preview) != nil else { return false }
        return sourceBody(preview.sourceMessageID, workflowRef: preview.workflowRef) != nil
    }

    func prepareReview() async {
        guard available, targetCurrent, !busy, !running, let preview, let workspace,
              publicationReview == nil, preview.status == "active",
              hasRequestSource,
              let micros = workflowBudgetMicros(budgetUSD) else {
            note = "请确认原始群聊消息、任务状态和有效预算。"; return
        }
        busy = true
        defer { busy = false }
        do {
            var requests: [String: AgentChatRequest]
            if let restoredRequests {
                requests = restoredRequests
            } else {
                requests = prompts.mapValues { AgentChatRequest(messages: [.init(role: .user, text: $0)]) }
                if sourceBody(preview.sourceMessageID, workflowRef: preview.workflowRef)?.contains("【技能：") == true {
                    guard let client else { throw AgentCollaborationSkillError.unavailable }
                    let skills = try await client.readCollaborationSkills(preview)
                    requests = try skills.applying(to: requests)
                }
            }
            let result = try await workspace.review(preview, requests: requests, grants: grants,
                maxRunMicrosUSD: micros)
            guard targetCurrent else { note = "群聊或连接已变化。"; return }
            review = result
            note = "确认后才会配对本机设备并调用模型。"
        } catch AgentCollaborationSkillError.unassigned(let names) {
            note = "以下技能未指派给本次任务的任何 Agent：\(names.joined(separator: "、"))。请先在 Hub 确认指派。"
        } catch is AgentCollaborationSkillError {
            note = "无法确认 Hub 技能。请检查技能引用、成员指派和当前 Hub 版本。"
        } catch let error as AgentCostBudgetError {
            note = AgentManagementModel.describe(error)
        } catch {
            note = "授权预览失败。请检查 Agent、模型价格、凭证、请求文本和依赖授权。"
        }
    }

    func discardReview() { if !running { review = nil } }

    func stopLocalIfScopeChanged() {
        guard !targetCurrent else { return }
        available = false
        review = nil
        publicationReview = nil
        execution?.cancel()
        note = "群聊或连接已变化。本机已请求停止；已发送的请求或 Hub 认领仍需核对。"
    }

    func stopLocalOnDisappear() {
        execution?.cancel()
    }

    func execute() {
        guard available, Self.executionOptedIn, targetCurrent, !busy, !running, !cancelling,
              publicationReview == nil, preview?.status == "active", let review, let workspace, let client,
              hasRequestSource else { return }
        running = true
        note = "执行中。结果仅保存在本机。"
        execution = Task { [weak self] in
            guard let self else { return }
            defer { self.running = false; self.execution = nil }
            do {
                _ = try await workspace.executeApproved(review,
                    pair: { device, key in
                        try Task.checkCancellation()
                        guard await self.targetCurrent else { throw CancellationError() }
                        try await client.pairCollaborationExecutor(executorID: device,
                            publicKey: key, hubURL: review.preview.hubURL)
                    },
                    transport: { command in
                        guard await self.targetCurrent else { throw CancellationError() }
                        return try await client.isolatedCollaborationCommand(command)
                    })
                self.note = "已完成；模型输出保存在本机，不会自动发送到群聊。"
            } catch is CancellationError {
                self.note = "本机执行已请求停止；已发出的服务商请求可能仍计费。"
            } catch AgentCollaborationCoordinatorError.authorizationRevoked {
                self.note = "Hub 授权或技能版本已变化。请核对指派和原任务，再决定是否发起新任务。"
            } catch {
                self.note = "执行中断。请打开原任务并审阅请求后继续；结果不明的模型调用需要先核对。"
            }
            await self.refreshLocal()
            await self.refreshRemoteStatus()
            self.review = nil
        }
    }

    func cancel() async {
        guard available, !cancelling, targetCurrent, let preview, let client else { return }
        cancelling = true
        defer { cancelling = false }
        execution?.cancel()
        do {
            let cancelled = try await client.cancelCollaboration(runID: preview.runID)
            guard targetCurrent, cancelled.runID == preview.runID,
                  cancelled.roomID == target.roomID, cancelled.ownerID == preview.ownerID else {
                note = "未取得匹配的取消回执；请核对 Hub。"; return
            }
            self.preview = cancelled
            note = "Hub 状态：\(cancelled.status)。已发出的请求可能仍执行或计费。"
        } catch {
            note = "本机已请求停止，Hub 取消回执未知；请核对原任务，勿重复发起。"
        }
        await refreshLocal()
    }

    func returnDelivery() async {
        guard available, Self.executionOptedIn, targetCurrent, !busy, !running, !cancelling,
              let preview, preview.status == "succeeded", preview.publicationMessageID == nil,
              !preview.returnedForRevision, let client else { return }
        busy = true
        defer { busy = false }
        do {
            try await client.returnCollaboration(runID: preview.runID, roomID: target.roomID, room: target.room)
            publicationReview = nil
            await refreshRemoteStatus()
            note = "交付已打回。可用新的群主消息发起修订。"
        } catch {
            await refreshRemoteStatus()
            if self.preview?.returnedForRevision == true { publicationReview = nil }
            note = "请以原任务上的打回状态为准。"
        }
    }

    func openRevision(_ previous: AgentCollaborationPreview) {
        guard !busy, preview == previous, previous.returnedForRevision, targetCurrent else { return }
        preview = nil
        publicationReview = nil
        review = nil
        note = "选择新的群主消息作为修订输入，重新确认 Agent 和预算。"
    }

    func preparePublication(runID: UUID, stepKey: String) async {
        guard available, targetCurrent, !busy, !running, !cancelling,
              review == nil, publicationReview == nil, let client, let workspace, let ownerID else { return }
        busy = true
        defer { busy = false }
        do {
            let remote = try await client.readCollaboration(runID: runID)
            guard targetCurrent, remote.roomID == target.roomID, remote.ownerID == ownerID,
                  remote.runID == runID else { throw CancellationError() }
            if let messageID = remote.publicationMessageID {
                preview = remote
                note = "最终结果已发布 · 消息 #\(messageID)"
                return
            }
            let workflow = workflowVersion(for: remote)
            let review = try await workspace.preparePublication(remote, stepKey: stepKey, receiptBacked: true,
                                                                workflow: workflow)
            guard targetCurrent, !Task.isCancelled else { throw CancellationError() }
            preview = remote
            publicationFormatProblem = nil
            publicationReview = review
            note = "请审阅以下完整最终结果，确认后才会发布。"
        } catch AgentExtensionFormError.invalidOutput(let expected) {
            publicationFormatProblem = runID
            note = "最终结果未填齐 \(expected) 个栏目。可查看原文并打回修订。"
        } catch {
            note = "暂时无法核对本机结果、工作流版本或 Hub 回执。"
        }
    }

    func discardPublication() { if !busy { publicationReview = nil } }

    func confirmPublication() async {
        guard available, targetCurrent, !busy, !running, !cancelling,
              let review = publicationReview, let client, let workspace, let ownerID else { return }
        busy = true
        defer { busy = false; publicationReview = nil }
        let publication: AgentReplyPublication
        do {
            let remote = try await client.readCollaboration(runID: review.runID)
            guard targetCurrent, remote.roomID == target.roomID, remote.ownerID == ownerID,
                  remote.runID == review.runID else { throw CancellationError() }
            preview = remote
            if let messageID = remote.publicationMessageID {
                note = "最终结果已发布 · 消息 #\(messageID)"
                return
            }
            publication = try await workspace.authorizePublication(review, preview: remote,
                                                                   workflow: workflowVersion(for: remote))
        } catch {
            note = "未能确认发布授权。请在原任务重新打开结果审阅。"
            return
        }
        guard targetCurrent, !Task.isCancelled else {
            note = "群聊或连接已变化。请回到原任务继续。"
            await refreshLocal()
            return
        }
        do {
            let id = try await client.publishCollaboration(runID: review.runID,
                executionID: review.executionID, roomID: target.roomID, room: target.room,
                body: publication.body)
            note = "最终结果已发布 · 消息 #\(id)"
            if targetCurrent { await state.refresh() }
        } catch {
            note = "未收到发布回执。请在当前任务核对发布状态。"
        }
        await refreshRemoteStatus()
        await refreshLocal()
    }

    func refreshLocal() async {
        guard let workspace else { return }
        do {
            localRuns = try await workspace.localRuns(hubURL: target.hubURL, roomID: target.roomID)
        } catch { note = "本机协作日志读取失败，已保留原记录。" }
    }

    private func refreshRemoteStatus() async {
        guard let preview, let client, targetCurrent else { return }
        if let updated = try? await client.readCollaboration(runID: preview.runID),
           targetCurrent, updated.runID == preview.runID,
           updated.roomID == target.roomID, updated.ownerID == preview.ownerID {
            self.preview = updated
        }
    }
}

@MainActor
struct AgentCollaborationSheet: View {
    @ObservedObject var state: AppState
    @StateObject private var model: AgentCollaborationViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var sourceID = 0
    @State private var mode = "focus"
    @State private var leader: UUID?
    @State private var workers: Set<UUID> = []
    @State private var reviewer: UUID?
    @State private var runIDText = ""
    @State private var workflowRef: String?
    @State private var revisionSource: AgentCollaborationPreview?
    @State private var confirmReturn = false

    let entry: AgentCollaborationEntry

    init(state: AppState, target: AgentRoomReplyTarget, entry: AgentCollaborationEntry) {
        self.state = state
        self.entry = entry
        switch entry {
        case .extensionSource(let id, let version):
            _model = StateObject(wrappedValue:
                AgentCollaborationViewModel(state: state, target: target, preferredWorkflow: version))
            _sourceID = State(initialValue: id)
            _workflowRef = State(initialValue: version.id)
            _mode = State(initialValue: version.template.mode)
        default:
            _model = StateObject(wrappedValue: AgentCollaborationViewModel(state: state, target: target))
            if case .source(let id) = entry { _sourceID = State(initialValue: id) }
        }
    }

    @ViewBuilder
    var body: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains(AgentCollaborationCodexFixture.flag) {
            AgentCollaborationCodexFixtureView(state: state, room: model.target)
        } else {
            normalBody
        }
        #else
        normalBody
        #endif
    }

    private var normalBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Agent 协作").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.disabled(model.running || model.busy || model.cancelling)
            }
            Text("目标群聊：\(model.target.room) · #\(model.target.roomID)")
                .foregroundStyle(.secondary)
            Text(model.note).font(.caption).textSelection(.enabled)
            if !model.targetCurrent { Text("群聊或连接已变化，请关闭后重新进入。").foregroundStyle(.red) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if model.preview == nil, model.publicationReview == nil {
                        readiness
                        workflows
                        setup
                    } else if !model.available {
                        readiness
                    }
                    if let publication = model.publicationReview {
                        publicationSection(publication)
                    } else if let review = model.review {
                        reviewSection(review)
                    } else if let preview = model.preview {
                        if preview.status == "succeeded" { deliverySection(preview) }
                        else { planSection(preview) }
                    }
                    localResults
                }
            }
        }
        .padding(16)
        .frame(minWidth: 580, idealWidth: 680, minHeight: 540)
        .interactiveDismissDisabled(model.running || model.busy || model.cancelling)
        .task {
            await model.load()
            if case .task(let taskID) = entry, !Task.isCancelled { await model.read(taskID: taskID) }
        }
        .task { await model.refreshWorkflows() }
        .onChange(of: workflowRef) { _, _ in
            if let chosenWorkflow { mode = chosenWorkflow.template.mode; workers = []; reviewer = nil }
        }
        .onChange(of: model.workflows) { _, _ in
            if revisionSource == nil, workflowRef != nil, chosenWorkflow == nil { workflowRef = nil }
        }
        .confirmationDialog("把这份交付打回修订？", isPresented: $confirmReturn, titleVisibility: .visible) {
            Button("确认打回", role: .destructive) { Task { await model.returnDelivery() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本次结果会保留在本机。新的修订任务需要重新确认执行和发布。")
        }
        .onChange(of: state.collaborationScope) { _, _ in model.stopLocalIfScopeChanged() }
        .onChange(of: state.connected) { _, _ in model.stopLocalIfScopeChanged() }
        .onDisappear { model.stopLocalOnDisappear() }
        .task(id: model.running) {
            guard model.running else { return }
            while !Task.isCancelled {
                await model.refreshLocal()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private var parsedRunID: UUID? {
        let raw = runIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: raw) { return id }
        guard raw.utf8.count == 32, raw.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0)
        }) else { return nil }
        var offset = raw.startIndex
        let formatted = [8, 4, 4, 4, 12].map { length -> String in
            let end = raw.index(offset, offsetBy: length)
            defer { offset = end }
            return String(raw[offset..<end])
        }.joined(separator: "-")
        return UUID(uuidString: formatted)
    }

    private var isExtensionSource: Bool {
        if case .extensionSource = entry { return revisionSource == nil }
        return false
    }

    private var chosenWorkflow: AgentWorkflowVersion? {
        model.workflowChoices.first { $0.id == workflowRef }
    }

    private var readiness: some View {
        GroupBox("运行前检查") {
            VStack(alignment: .leading, spacing: 8) {
                Text(model.available ? "Hub 已就绪" : "Hub 协作尚未就绪")
                Text("可用 API Agent · \(model.candidates.count)").font(.caption)
                ForEach(model.agentChecks) { check in
                    Text("\(check.name) · \(check.problem ?? "已就绪")").font(.caption)
                }
                Button("打开 Agent 设置") {
                    state.selection = "settings"
                    dismiss()
                }
                .disabled(model.busy || model.running)
            }
        }
    }

    private var workflows: some View {
        GroupBox("工作流模板") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("模板", selection: $workflowRef) {
                    Text("手动配置").tag(String?.none)
                    ForEach(model.workflowChoices) { entry in
                        Text("\(entry.template.name) · v\(entry.template.version)").tag(Optional(entry.id))
                    }
                }.disabled(revisionSource != nil || isExtensionSource)
                if let template = chosenWorkflow?.template {
                    Text("需要 \(template.workerCount) 个独立参与 Agent。群主消息作为本次输入。")
                        .font(.caption)
                }
                if model.workflowReadFailed {
                    Text("暂时无法读取 GitHub 模板目录。").font(.caption)
                }
                HStack {
                    Link("在 GitHub 编辑模板", destination: AgentWorkflowCatalog.editURL)
                    Button(model.loadingWorkflows ? "读取中…" : "从 GitHub 刷新") {
                        Task { await model.refreshWorkflows() }
                    }
                    .disabled(model.loadingWorkflows)
                }
            }
        }
    }

    private var setup: some View {
        GroupBox("任务预留与恢复") {
            VStack(alignment: .leading, spacing: 8) {
                if let previous = revisionSource {
                    Text("修订任务 · \(previous.runID.uuidString.prefix(8))").font(.caption)
                    Button("返回原任务") {
                        revisionSource = nil
                        Task { await model.read(runID: previous.runID) }
                    }
                }
                if isExtensionSource {
                    LabeledContent("已提交表单", value: "消息 #\(sourceID)")
                } else {
                    Picker("群主消息", selection: $sourceID) {
                        Text(revisionSource == nil ? "选择原始消息" : "选择新的修订消息").tag(0)
                        ForEach(model.sources.filter { $0.id > (revisionSource?.sourceMessageID ?? 0) }) { message in
                            Text("#\(message.id) " + String(message.body.prefix(64))).tag(message.id)
                        }
                    }
                }
                Picker("协作模式", selection: $mode) {
                    Text("单 Agent").tag("focus")
                    Text("独立对比").tag("compare")
                    Text("分工与审查").tag("team")
                }.disabled(chosenWorkflow != nil || revisionSource != nil)
                    .onChange(of: mode) { _, _ in workers = []; reviewer = nil }
                Picker("负责人", selection: $leader) {
                    Text("选择 Agent").tag(UUID?.none)
                    ForEach(model.candidates) { item in Text(item.profile.displayName).tag(Optional(item.id)) }
                }.onChange(of: leader) { _, value in
                    if let value { workers.remove(value) }
                    if reviewer == value { reviewer = nil }
                }
                if mode != "focus" {
                    Text("独立参与 Agent").font(.caption)
                    ForEach(model.candidates.filter { $0.id != leader }) { item in
                        Toggle(item.profile.displayName, isOn: Binding(
                            get: { workers.contains(item.id) },
                            set: { if $0 { workers.insert(item.id) } else { workers.remove(item.id) } }))
                    }
                }
                if mode == "team" {
                    Picker("审查者", selection: $reviewer) {
                        Text("选择 Agent").tag(UUID?.none)
                        ForEach(model.candidates.filter { $0.id != leader && !workers.contains($0.id) }) { item in
                            Text(item.profile.displayName).tag(Optional(item.id))
                        }
                    }
                }
                Button("预留任务卡（不调用模型）") {
                    Task { await model.reserve(sourceID: sourceID, mode: mode, leader: leader,
                                               workers: workers, reviewer: reviewer, workflow: chosenWorkflow,
                                               revisionOf: revisionSource?.runID) }
                }.disabled(sourceID == 0 || leader == nil || model.preview != nil ||
                           (chosenWorkflow.map { $0.template.workerCount != workers.count } ?? (workflowRef != nil)) ||
                           (mode == "team" && (workers.isEmpty || reviewer == nil)) ||
                           (mode == "compare" && workers.isEmpty))
                HStack {
                    TextField("已预留任务的 UUID", text: $runIDText)
                    Button("读取任务") {
                        if let id = parsedRunID {
                            Task { await model.read(runID: id) }
                        }
                    }.disabled(parsedRunID == nil)
                }
            }
            .disabled(!model.available || !model.targetCurrent || model.busy || model.running || model.cancelling || model.review != nil || model.publicationReview != nil)
        }
    }

    private func planSection(_ plan: AgentCollaborationPreview) -> some View {
        GroupBox("执行方案") {
            VStack(alignment: .leading, spacing: 8) {
                Text("任务：\(plan.runID.uuidString)").font(.caption).textSelection(.enabled)
                Text("Hub 状态：\(plan.status) · 已认领 \(plan.callsUsed)/\(plan.maxCalls)")
                if let template = model.workflow(for: plan) {
                    Text("\(template.name) · v\(template.version)").font(.caption)
                }
                if let previous = plan.revisionOf { Text("修订自 \(previous.prefix(8))").font(.caption) }
                TextField("本次共享预算（美元，估算上限）", text: $model.budgetUSD)
                    .disabled(!model.available || model.review != nil || model.running || model.busy ||
                              model.restoredRequests != nil || plan.status != "active")
                ForEach(plan.steps) { step in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(step.key) · \(step.role) · 成员 #\(step.memberID) · \(step.status)").font(.subheadline)
                        TextEditor(text: Binding(get: { model.prompts[step.key] ?? "" },
                            set: { model.prompts[step.key] = $0 }))
                            .frame(minHeight: 80)
                            .border(Color.secondary.opacity(0.3))
                            .disabled(!model.available || model.review != nil || model.running || model.busy ||
                                      model.restoredRequests != nil || plan.status != "active")
                        ForEach(step.after, id: \.self) { dependency in
                            Toggle("允许向此 Agent 的服务商发送 \(dependency) 的本机结果", isOn: Binding(
                                get: { model.grants[step.key]?.contains(dependency) ?? false },
                                set: { enabled in
                                    var allowed = model.grants[step.key] ?? []
                                    if enabled { allowed.insert(dependency) } else { allowed.remove(dependency) }
                                    model.grants[step.key] = allowed
                                }))
                                .disabled(!model.available || model.review != nil || model.running || model.busy ||
                                      model.restoredRequests != nil || plan.status != "active")
                        }
                    }
                }
                HStack {
                    Button("审阅实际请求与预算") { Task { await model.prepareReview() } }
                        .disabled(!model.available || !model.targetCurrent || model.busy || model.running ||
                                  !model.hasRequestSource || model.review != nil || plan.status != "active")
                    Spacer()
                    Button("取消此任务", role: .destructive) { Task { await model.cancel() } }
                        .disabled(!model.available || model.cancelling || model.busy ||
                                  !model.targetCurrent || plan.status != "active")
                }
            }
        }
    }

    private func deliverySection(_ preview: AgentCollaborationPreview) -> some View {
        GroupBox("最终交付") {
            VStack(alignment: .leading, spacing: 8) {
                if let template = model.workflow(for: preview) {
                    Text("\(template.name) · v\(template.version)").font(.caption)
                }
                if let messageID = preview.publicationMessageID {
                    Text("已发布到群聊 · 消息 #\(messageID)")
                } else if preview.returnedForRevision {
                    Text("已打回待修订")
                    if model.sources.contains(where: { $0.id > preview.sourceMessageID }) {
                        Button("发起修订…") {
                            revisionSource = preview
                            workflowRef = preview.workflowRef
                            mode = preview.mode
                            sourceID = 0
                            workers = []
                            reviewer = nil
                            model.openRevision(preview)
                        }
                        .disabled(model.busy || !model.available ||
                                  (preview.workflowRef != nil && model.workflow(for: preview) == nil))
                    } else {
                        Text("请先在原群聊写一条修订要求，再打开此任务。").font(.caption)
                    }
                } else if let finalKey = preview.finalDeliveryStep?.key,
                          let final = model.localRuns.first(where: { $0.id == preview.runID })?.steps.first(where: {
                              $0.id == finalKey && $0.state == .completed
                          }) {
                    if final.publicationAttempted && !final.receiptBackedPublication {
                        Text("这次发布使用旧版协议，请在原群聊核对。")
                    } else if model.publicationFormatProblem == preview.runID {
                        Button("打回修订…", role: .destructive) { confirmReturn = true }
                            .disabled(model.busy || !model.targetCurrent)
                    } else {
                        Button(final.publicationAttempted ? "核对发布状态…" : "审阅结果并发布…") {
                            Task { await model.preparePublication(runID: preview.runID, stepKey: final.id) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.available || model.busy || !model.targetCurrent)
                    }
                } else {
                    Text("请在保存本次执行记录的设备上审阅结果。")
                }
            }
        }
    }

    private func reviewSection(_ review: AgentCollaborationReview) -> some View {
        GroupBox("最终授权确认") {
            VStack(alignment: .leading, spacing: 8) {
                Text("确认后将使用所选 Agent 的官方 API，可能产生费用。原授权请求正文会保存到本机私有目录，供异常恢复；不会上传 Hub。预算是本机估算限制，不是账单保证。")
                Text(String(format: "共享预算：$%.6f", Double(review.maxRunMicrosUSD) / 1_000_000))
                ForEach(review.steps) { step in
                    Text("\(step.key) · \(step.displayName) · \(step.providerID)/\(step.modelID)").bold()
                    if let rate = step.request.approvedPricing {
                        Text("计价 \(rate.pricingVersion) · 每百万 Token 输入 \(usd(rate.inputMicrosUSDPerMillionTokens)) · 输出 \(usd(rate.outputMicrosUSDPerMillionTokens))")
                            .font(.caption)
                    }
                    if let hold = step.baseHoldMicrosUSD {
                        Text("基础请求预留 " + usd(hold) + "，加入已授权的依赖结果后会再核算。")
                            .font(.caption)
                    }
                    ForEach(Array(step.request.messages.enumerated()), id: \.offset) { item in
                        Text(item.element.role == .system ? "系统指令 · 会发给此服务商" : item.element.role.rawValue)
                            .font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: item.element.text).textSelection(.enabled)
                    }
                    Text("输出上限：\(step.request.maxOutputTokens) tokens · 超时：\(step.request.timeoutSeconds, specifier: "%.0f") 秒").font(.caption)
                    Text("允许的依赖结果：" + (step.allowedDependencyOutputs.isEmpty
                         ? "无" : step.allowedDependencyOutputs.sorted().joined(separator: "、")))
                        .font(.caption)
                }
                Text("加入已授权依赖结果后会重新核算预算，模型结果默认保存在本机。")
                    .font(.caption)
                HStack {
                    if model.running {
                        Button("取消此任务", role: .destructive) { Task { await model.cancel() } }
                            .disabled(model.cancelling || !model.targetCurrent)
                    } else {
                        Button("返回修改") { model.discardReview() }
                    }
                    Spacer()
                    Button(model.running ? "执行中…" : "确认执行") { model.execute() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.running || model.cancelling || !model.targetCurrent)
                }
            }
        }
    }

    private func publicationSection(_ review: AgentCollaborationPublicationReview) -> some View {
        GroupBox("最终结果发布确认") {
            VStack(alignment: .leading, spacing: 8) {
                Text("目标群聊：\(model.target.room) · #\(model.target.roomID)")
                Text("仅发送下方完整结果和来源标记；不会附带原始请求、凭证或其他步骤的结果。发送后成员可读取。").font(.caption)
                Text(verbatim: review.publication.body).textSelection(.enabled)
                HStack {
                    Button("返回") { model.discardPublication() }.disabled(model.busy)
                    Button("打回修订…", role: .destructive) { confirmReturn = true }
                        .disabled(model.busy || !model.targetCurrent)
                    Spacer()
                    Button("确认发布") { Task { await model.confirmPublication() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || model.running || !model.targetCurrent)
                }
            }
        }
    }

    private var localResults: some View {
        GroupBox("本机执行记录与结果（不上传）") {
            VStack(alignment: .leading, spacing: 8) {
                Button("刷新本机记录") { Task { await model.refreshLocal() } }
                if model.localRuns.isEmpty { Text("暂无本机协作执行记录。").foregroundStyle(.secondary) }
                ForEach(model.localRuns) { run in
                    DisclosureGroup {
                        ForEach(run.steps) { step in
                            Text("\(step.id)：\(step.state?.rawValue ?? "尚未开始")")
                            if let cost = step.cost {
                                if let actual = cost.actualMicrosUSD {
                                    Text("按回执估算 " + usd(actual)).font(.caption)
                                } else {
                                    Text("预算占用 " + usd(cost.reservedMicrosUSD) + " · 费用待核对").font(.caption)
                                }
                            }
                            if let response = step.response {
                                Text("请求模型 \(step.requestedModelID ?? response.modelID) · 回执模型 \(response.reportedModelID ?? "未报告")")
                                    .font(.caption)
                                Text(verbatim: response.text).textSelection(.enabled)
                                Text("指定模型 \(step.requestedModelID ?? "未记录") · 返回模型 \(response.reportedModelID ?? "未报告")")
                                    .font(.caption).textSelection(.enabled)
                                Text("输入 \(response.inputTokens.map(String.init) ?? "—") · 输出 \(response.outputTokens.map(String.init) ?? "—") tokens")
                                    .font(.caption)
                                if let cost = step.cost {
                                    let amount = cost.actualMicrosUSD.map {
                                        String(format: "估算 $%.6f", Double($0) / 1_000_000)
                                    } ?? "费用待核实"
                                    Text("\(amount) · 计价版本 \(cost.pricingVersion)").font(.caption)
                                }
                                if step.publicationAttempted && !step.receiptBackedPublication {
                                    Text("旧版发布回执待核对。").font(.caption)
                                }
                            }
                        }
                        Button("读取原任务") { Task { await model.read(runID: run.id) } }
                            .disabled(!model.available || model.running || model.busy || model.review != nil ||
                                      model.publicationReview != nil || !model.targetCurrent)
                    } label: {
                        Text(run.id.uuidString).font(.caption).textSelection(.enabled)
                    }
                }
            }
        }
    }
}

private func usd(_ micros: Int64) -> String {
    String(format: "$%.6f", Double(micros) / 1_000_000)
}

private func workflowBudgetMicros(_ value: String) -> Int64? {
    guard let dollars = Double(value), dollars.isFinite, dollars > 0, dollars <= 10_000 else { return nil }
    let amount = Int64((dollars * 1_000_000).rounded())
    return amount > 0 ? amount : nil
}

