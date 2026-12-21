import SwiftUI
import PackCore

@MainActor
struct AgentExtensionCenterView: View {
    @ObservedObject var state: AppState
    let onStart: (AgentRoomReplyTarget, Int, AgentWorkflowVersion) -> Void

    private let catalog = AgentWorkflowCatalog()
    @State private var entries: [AgentWorkflowVersion] = []
    @State private var publicCatalogRateLimited = false
    @State private var catalogStatus = ""
    @State private var catalogAppearance: UUID?
    @State private var catalogReading: CatalogReadScope?
    @State private var catalogPublished: CatalogReadScope?
    @State private var catalogTask: Task<Void, Never>?
    @State private var catalogRefreshQueued = false

    private struct CatalogReadScope: Equatable {
        let appearance: UUID
        let settings: UUID
    }
    @State private var skills: [String] = []
    @State private var releaseReadback = AgentExtensionRoomReadback()
    @State private var submissions: [HubClient.ExtensionSubmission] = []
    @State private var localPending: [AgentExtensionSubmissionStore.Pending] = []
    @State private var target: AgentRoomReplyTarget?
    @State private var editor: Edit?
    @State private var releaseSheet: ReleaseSheet?

    private struct PrivateReleaseScope {
        let catalog: CatalogReadScope
        let reference: String
        let requiresListedEntry: Bool
    }

    private struct ReleaseSheet: Identifiable {
        let id = UUID()
        let target: AgentRoomReplyTarget
        let review: AgentExtensionReleaseReview
        let proof: HubClient.ExtensionReleaseProof
        let privateScope: PrivateReleaseScope?
    }

    @State private var authoring = false
    @State private var showPrivateRepository = false
    @State private var authoredDraft: AgentExtensionDraft?
    @State private var launch: Launch?
    @State private var readyToOpen: (Launch, Int)?
    @State private var submissionScope: AgentExtensionSubmissionScope?
    @State private var busy = false
    @State private var status = ""

    private struct Edit: Identifiable {
        let id = UUID()
        let draft: AgentExtensionDraft
        var expectedRepositoryID: Int64? = nil
    }

    private struct Launch: Identifiable {
        let id = UUID()
        let version: AgentWorkflowVersion
        let target: AgentRoomReplyTarget
        let scope: AgentExtensionSubmissionScope
        let pending: AgentExtensionSubmissionIntent?
    }

    private var catalogScope: CatalogReadScope? {
        catalogAppearance.map { .init(appearance: $0, settings: state.privateExtensionCatalogGeneration) }
    }

    private var catalogIsCurrent: Bool {
        guard let catalogScope else { return false }
        return catalogPublished == catalogScope
    }

    private var visibleEntries: [AgentWorkflowVersion] { catalogIsCurrent ? entries : [] }
    private var displayStatus: String { status.isEmpty && catalogIsCurrent ? catalogStatus : status }

    private func privateReleaseScope(_ reference: String, displayed: CatalogReadScope?,
                                     requiresListedEntry: Bool) -> PrivateReleaseScope? {
        guard AgentWorkflowVersion.privateRepositoryID(for: reference) != nil, let displayed else { return nil }
        return .init(catalog: displayed, reference: reference, requiresListedEntry: requiresListedEntry)
    }

    // Internal trial only: a view-side pin does not verify the Hub send boundary.
    private static let trialPrivateReleaseUnavailable = "私有扩展的启用和恢复暂不可用（待传输验证）。"

    private func allowsTrialReleaseTarget(_ reference: String?) -> Bool {
        guard let reference else { return true } // Owner review can still disable a room release.
        // A private pin uses the repository suffix. Reject malformed private-marked pins too.
        return AgentWorkflowVersion.privateRepositoryID(for: reference) == nil && !reference.contains("~")
    }

    private func allowsPrivateRelease(_ pinned: PrivateReleaseScope?, reference: String?) -> Bool {
        guard let reference, let repositoryID = AgentWorkflowVersion.privateRepositoryID(for: reference)
        else { return pinned == nil }
        guard let pinned, pinned.reference == reference, pinned.catalog == catalogScope,
              state.privateExtensionCatalog?.privateRepositoryID == repositoryID else { return false }
        return !pinned.requiresListedEntry || visibleEntries.contains { $0.id == reference }
    }

    private var latest: [AgentWorkflowVersion] {
        Dictionary(grouping: visibleEntries, by: { entry in
            "\(entry.repositoryID ?? 0):\(entry.template.familyKey)"
        }).values.compactMap {
            $0.max { $0.template.version < $1.template.version }
        }.sorted { $0.template.name.localizedStandardCompare($1.template.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("当前房间：\(state.currentRoom)").foregroundStyle(.secondary)
                Spacer()
                Button("刷新目录与房间状态") { requestCatalogRefresh(force: true) }
                Button("仅核对房间状态") { Task { await refreshOnlyRoom() } }
                Button(state.privateExtensionCatalog?.privateRepositoryName ?? "连接私有扩展仓库…") {
                    showPrivateRepository = true
                }
                Menu("从示例创建") {
                    Button("资料审阅") { editor = .init(draft: .documentReviewExample()) }
                    Button("GitHub 变更审阅") { editor = .init(draft: .githubReviewExample()) }
                    Button("用对话起草…") { authoring = true }
                }
                Button("新建扩展…") {
                    var draft = AgentExtensionDraft()
                    draft.inputFields = [.init(label: "任务资料", kind: .paragraph)]
                    editor = .init(draft: draft)
                }.buttonStyle(.borderedProminent)
            }.disabled(busy)
            if busy { ProgressView().controlSize(.small) }
            if catalogIsCurrent, publicCatalogRateLimited {
                Text("GitHub 已限制公开目录的读取。请稍后刷新，无需登录或提供令牌。")
                    .font(.caption).textSelection(.enabled)
                let names = AgentWorkflowCatalog.shippedPublicSampleNames()
                if !names.isEmpty {
                    Text("随包只读示例（不是实时目录，不能在此启用或运行）：\(names.joined(separator: "、"))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if !displayStatus.isEmpty { Text(displayStatus).font(.caption).textSelection(.enabled) }
            if !canManageRoomRelease {
                Text(roomSummary().label + "。核对版本不会重试启用或停用。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("已保存的目录版本不等于已启用。审批只对本次审阅有效，重开后需重新确认。")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !localPending.isEmpty, state.agentReplyTarget() == target { localPendingSubmissions }
                    if !submissions.isEmpty, canManageRoomRelease { pendingSubmissions }
                    ForEach(latest) { entry in extensionRow(entry) }
                    if canManageRoomRelease {
                        ForEach(unlistedActive) { release in unavailableRelease(release) }
                    }
                    if latest.isEmpty, unlistedActive.isEmpty, !busy {
                        Text("暂无已加载的模板").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(16)
        .onAppear { catalogAppeared() }
        .onDisappear { catalogDisappeared() }
        .onChange(of: state.privateExtensionCatalogGeneration) { _, _ in
            if let item = releaseSheet, !allowsPrivateRelease(item.privateScope, reference: item.review.version?.id) {
                releaseSheet = nil
            }
            requestCatalogRefresh()
        }
        .onChange(of: state.agentReplyTarget()) { _, newTarget in
            // A reconnect may come back with the same generation; an
            // observation from before the interruption still needs refresh.
            if newTarget != target { releaseReadback.forgetObservation() }
        }
        .sheet(isPresented: $showPrivateRepository) {
            AgentPrivateExtensionRepositoryView(state: state)
        }
        .sheet(isPresented: $authoring, onDismiss: {
            if let draft = authoredDraft {
                authoredDraft = nil
                editor = .init(draft: draft)
            }
        }) {
            AgentExtensionAuthoringView { draft in
                authoredDraft = draft
                authoring = false
            }
        }
        .sheet(item: $editor) { edit in
            AgentExtensionEditorView(state: state, knownSkills: skills, draft: edit.draft,
                                     expectedRepositoryID: edit.expectedRepositoryID) { saved in
                editor = nil
                catalogDidSave(saved, settings: state.privateExtensionCatalogGeneration)
            }
        }
        .sheet(item: $releaseSheet) { item in
            AgentExtensionReleaseSheet(state: state, target: item.target, review: item.review,
                                       seconds: item.proof.seconds, deadline: item.proof.deadline) { checked in
                releaseSheet = nil
                Task { await applyRelease(item, checked: checked) }
            }.id(item.id)
        }
        .sheet(item: $launch, onDismiss: openConfirmed) { item in
            AgentExtensionRunView(state: state, version: item.version, target: item.target,
                                  scope: item.scope, pending: item.pending) { source in
                readyToOpen = (item, source)
                launch = nil
            }
        }
    }

    private var currentRoomScope: AgentExtensionSubmissionScope? {
        guard let target, state.agentReplyTarget() == target, submissionScope?.roomID == target.roomID else { return nil }
        return submissionScope
    }

    private func roomSummary(_ family: String? = nil) -> AgentExtensionRoomReadback.Summary {
        releaseReadback.summary(current: currentRoomScope, family: family)
    }

    private var roomVersions: [AgentRoomExtension] { releaseReadback.records(current: currentRoomScope) }
    private var canManageRoomRelease: Bool { roomSummary().canManage }

    // A disconnected private catalog must not strand an active release.
    // Disabling depends on the scoped room record only, never a catalog read.
    private var unlistedActive: [AgentRoomExtension] {
        let families = Set(visibleEntries.filter { $0.template.extensionConfig != nil }.map { $0.template.familyKey })
        return roomVersions.filter { $0.activeReference != nil && !families.contains($0.familyKey) }
    }

    private func unavailableRelease(_ release: AgentRoomExtension) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text("已启用的版本不在当前目录").font(.headline)
                Text(verbatim: release.activeReference ?? "").font(.caption.monospaced()).textSelection(.enabled)
                Button("核对并停用…") {
                    Task { await activate(reference: nil, family: release.familyKey, replacing: release.activeReference) }
                }.disabled(busy)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func extensionRow(_ entry: AgentWorkflowVersion) -> some View {
        let template = entry.template
        let release = roomVersions.first { $0.familyKey == template.familyKey }
        let displayed = catalogScope
        let listedPrivateScope = privateReleaseScope(entry.id, displayed: displayed, requiresListedEntry: true)
        let allowsEnable = allowsTrialReleaseTarget(entry.id)
        let previous = release?.previousReference
        let defersRestore = previous != release?.activeReference && !allowsTrialReleaseTarget(previous)
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(template.name).font(.headline)
                let directory = entry.repositoryID == nil ? "示例目录" : "私有目录已读取"
                Text("\(directory) · v\(template.version)").font(.caption).foregroundStyle(.secondary)
                if template.extensionConfig != nil {
                    Text(roomSummary(template.familyKey).label).font(.caption).foregroundStyle(.secondary)
                    if !allowsEnable || defersRestore {
                        Text(Self.trialPrivateReleaseUnavailable).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("可复制的工作流").font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("复制…") { editor = .init(draft: .init(from: template, copying: true)) }
                    if template.extensionConfig != nil {
                        if let repositoryID = entry.repositoryID,
                           repositoryID == state.privateExtensionCatalog?.privateRepositoryID {
                            Button("编辑新版本…") {
                                editor = .init(draft: .init(from: template), expectedRepositoryID: repositoryID)
                            }
                        }
                        Button("启用 v\(template.version)") {
                            Task {
                                await activate(reference: entry.id, family: template.familyKey,
                                               replacing: release?.activeReference, privateScope: listedPrivateScope)
                            }
                        }.disabled(!allowsEnable || !canManageRoomRelease || release?.activeReference == entry.id)
                        if canManageRoomRelease, let active = release?.activeReference {
                            Button("打开功能…") { Task { await open(reference: active) } }
                                .buttonStyle(.borderedProminent)
                        }
                        if canManageRoomRelease, let release {
                            Menu("版本管理") {
                                if let active = release.activeReference {
                                    Button("停用") {
                                        Task { await activate(reference: nil, family: template.familyKey, replacing: active) }
                                    }
                                }
                                if let previous = release.previousReference, previous != release.activeReference {
                                    let previousScope = privateReleaseScope(previous, displayed: displayed,
                                                                           requiresListedEntry: false)
                                    Button("恢复至 v\(referenceVersion(previous))") {
                                        Task { await activate(reference: previous, family: template.familyKey,
                                                              replacing: release.activeReference, restoring: true,
                                                              privateScope: previousScope) }
                                    }.disabled(!allowsTrialReleaseTarget(previous))
                                }
                            }
                        }
                    }
                }.disabled(busy)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity)
    }

    private var localPendingSubmissions: some View {
        GroupBox("待核对的本机提交") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(localPending) { item in
                    HStack {
                        Text("v\(referenceVersion(item.reference)) · \(item.intent.operationID.prefix(8))")
                        Spacer()
                        Button("仅核对回执") { Task { await checkPendingReceipt(item) } }.disabled(busy)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity)
    }

    private func checkPendingReceipt(_ item: AgentExtensionSubmissionStore.Pending) async {
        guard !busy, let target, let scope = submissionScope, state.agentReplyTarget() == target else { return }
        busy = true
        defer { finishBusy() }
        do {
            let client = try state.collaborationClient(for: target)
            let id = try await client.lookupExtensionSubmission(operationID: item.intent.operationID,
                reference: item.reference, scope: scope)
            guard state.agentReplyTarget() == target, !Task.isCancelled else { return }
            if let id {
                let isActive = roomVersions.contains { $0.activeReference == item.reference }
                if !canManageRoomRelease {
                    status = "已核实原表单为消息 #\(id)，未重发。房间版本仍需核对。"
                } else {
                    status = isActive ? "已核实原表单为消息 #\(id)。可从「已提交表单」继续，未重发。" :
                        "已核实旧版表单为消息 #\(id)，未重发。若要开始新的协作任务，请先恢复原版本。"
                }
                await refreshSubmissions(client, in: target)
            } else {
                status = "Hub 未返回原提交的回执。本机保留原编号，未发送任何表单。"
            }
        } catch {
            guard state.agentReplyTarget() == target, !Task.isCancelled else { return }
            status = "无法核实原回执。本机记录仍保留，未发送任何表单。"
        }
    }

    private var pendingSubmissions: some View {
        GroupBox("已提交表单") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(submissions) { submission in
                    let templateID = submission.reference.split(separator: "@", maxSplits: 1).first.map { String($0) }
                    let name = visibleEntries.first { $0.template.id == templateID }?.template.name ?? "扩展"
                    HStack {
                        Text("\(name) · v\(referenceVersion(submission.reference)) · 消息 #\(submission.id)")
                        Spacer()
                        Button("继续预留任务…") {
                            Task { await open(reference: submission.reference, sourceID: submission.id) }
                        }.disabled(busy)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity)
    }

    private func referenceVersion(_ ref: String) -> String {
        let descriptor = ref.split(separator: "@", maxSplits: 1).first ?? ""
        return descriptor.split(separator: ":").last.map { String($0) } ?? "?"
    }

    private func catalogAppeared() {
        guard catalogAppearance == nil else { return }
        catalogAppearance = UUID()
        requestCatalogRefresh()
    }

    private func catalogDisappeared() {
        catalogAppearance = nil
        catalogPublished = nil
        catalogRefreshQueued = false
        catalogTask?.cancel()
    }

    private func requestCatalogRefresh(force: Bool = false) {
        guard let scope = catalogScope else { return }
        if busy {
            guard catalogReading != scope else { return }
            catalogRefreshQueued = true
            catalogTask?.cancel()
            return
        }
        guard force || catalogPublished != scope else { return }
        catalogRefreshQueued = false
        catalogReading = scope
        catalogPublished = nil
        busy = true
        status = ""
        catalogTask = Task { await refreshCatalog(scope) }
    }

    private func finishBusy() {
        busy = false
        guard catalogRefreshQueued else { return }
        catalogRefreshQueued = false
        requestCatalogRefresh(force: true)
    }

    private func catalogDidSave(_ saved: AgentWorkflowVersion, settings: UUID) {
        guard catalogScope?.settings == settings,
              saved.repositoryID != nil,
              saved.repositoryID == state.privateExtensionCatalog?.privateRepositoryID else { return }
        if catalogReading != nil {
            // A listing started before the saved version was confirmed.
            catalogRefreshQueued = true
            catalogTask?.cancel()
        } else if catalogIsCurrent {
            entries.removeAll { $0.repositoryID == saved.repositoryID && $0.template.id == saved.template.id }
            entries.append(saved)
        } else {
            requestCatalogRefresh()
        }
        status = "已保存 \(saved.template.name) v\(saved.template.version) 到私有 GitHub 仓库。"
    }

    private func refreshCatalog(_ scope: CatalogReadScope) async {
        defer {
            catalogTask = nil
            catalogReading = nil
            finishBusy()
        }
        guard catalogScope == scope, !Task.isCancelled else { return }
        let privateCatalog = state.privateExtensionCatalog
        var publicEntries: [AgentWorkflowVersion] = []
        var limited = false
        var message = ""
        do {
            publicEntries = try await catalog.latest()
        } catch is AgentPublicCatalogThrottled {
            limited = true
        } catch {
            message = "暂时无法读取公开扩展示例。"
        }
        guard catalogScope == scope, !Task.isCancelled else { return }
        entries = publicEntries
        publicCatalogRateLimited = limited
        catalogStatus = message
        catalogPublished = scope
        if let privateCatalog {
            do {
                let privateEntries = try await privateCatalog.latest()
                guard catalogScope == scope, !Task.isCancelled else { return }
                entries += privateEntries
            } catch {
                guard catalogScope == scope, !Task.isCancelled else { return }
                catalogStatus = "暂时无法读取已连接的私有目录。请核对仓库和令牌。"
            }
        }
        await refreshRoomState()
    }

    private func refreshOnlyRoom() async {
        guard !busy else { return }
        busy = true
        defer { finishBusy() }
        status = ""
        await refreshRoomState()
    }

    private func refreshRoomState() async {
        releaseReadback.forgetObservation()
        target = nil
        submissionScope = nil
        localPending = []
        submissions = []
        guard let room = state.agentReplyTarget() else {
            if displayStatus.isEmpty { status = "连接当前房间后可启用扩展。" }
            return
        }
        do {
            let client = try state.collaborationClient(for: room)
            let (roomReleases, scope) = try await client.scopedRoomExtensions(roomID: room.roomID)
            guard state.agentReplyTarget() == room, !Task.isCancelled else { return }
            target = room
            submissionScope = scope
            releaseReadback.acceptMatchedObservation(scope, current: currentRoomScope, releases: roomReleases)
            await refreshSubmissions(client, in: room)
            let names = (try? await state.extensionSkillNames()) ?? []
            guard state.agentReplyTarget() == room, !Task.isCancelled else { return }
            skills = names
        } catch {
            guard state.agentReplyTarget() == room, !Task.isCancelled else { return }
            if displayStatus.isEmpty { status = "无法核实当前 Hub 的扩展提交身份。请确认 Hub 与 App 版本匹配。" }
        }
    }

    private func refreshSubmissions(_ client: HubClient, in room: AgentRoomReplyTarget) async {
        let pending = try? await client.roomExtensionSubmissions(roomID: room.roomID)
        guard state.agentReplyTarget() == room, !Task.isCancelled else { return }
        submissions = pending ?? []
        if let scope = submissionScope {
            do { localPending = try AgentManagementModel.shared.extensionSubmissionStore().intents(scope: scope) }
            catch {
                localPending = []
                if displayStatus.isEmpty { status = "无法读取本机待核对的表单记录。" }
            }
        }
        if pending == nil, displayStatus.isEmpty { status = "当前 Hub 暂时无法读取待继续的表单。" }
    }

    private func activate(reference: String?, family: String, replacing expected: String?,
                          restoring: Bool = false, privateScope: PrivateReleaseScope? = nil) async {
        guard !busy, canManageRoomRelease, let target, let scope = submissionScope, target.roomID == scope.roomID,
              state.agentReplyTarget() == target else { return }
        guard allowsTrialReleaseTarget(reference) else {
            status = Self.trialPrivateReleaseUnavailable
            return
        }
        guard allowsPrivateRelease(privateScope, reference: reference) else {
            status = "私有扩展目录已变化，请刷新后重新核对。"
            return
        }
        let current = roomVersions.first { $0.familyKey == family }
        guard current?.activeReference == expected else {
            status = "当前版本已变化，请刷新后重试。"
            return
        }
        busy = true
        defer { finishBusy() }
        do {
            let client = try state.collaborationClient(for: target)
            let (entries, fresh) = try await client.scopedRoomExtensions(roomID: target.roomID, requireReleaseChecks: true)
            guard fresh == scope, entries.first(where: { $0.familyKey == family }) == current,
                  state.agentReplyTarget() == target, !Task.isCancelled else {
                releaseReadback.forgetObservation()
                status = "房间身份或版本已变化，请仅核对房间状态后重试。"
                return
            }
            guard allowsPrivateRelease(privateScope, reference: reference) else { return }
            var version: AgentWorkflowVersion?
            if let reference {
                version = try await state.workflowVersion(reference: reference)
                guard version?.id == reference else { throw AgentWorkflowCatalogError.invalidDraft }
            }
            guard state.agentReplyTarget() == target, submissionScope == scope, !Task.isCancelled,
                  allowsPrivateRelease(privateScope, reference: reference) else { return }
            let review = try AgentExtensionReleaseReview(scope: scope, family: family, current: current,
                                                         version: version, restoring: restoring)
            let proof = try await client.prepareRoomExtension(review)
            guard state.agentReplyTarget() == target, submissionScope == scope, !Task.isCancelled,
                  allowsPrivateRelease(privateScope, reference: reference) else { return }
            releaseSheet = ReleaseSheet(target: target, review: review, proof: proof, privateScope: privateScope)
        } catch {
            releaseReadback.forgetObservation()
            status = "未改动房间，暂不能核实当前版本。请核对房间状态，并确认 Hub 与 App 匹配。"
        }
    }

    private func applyRelease(_ item: ReleaseSheet, checked: Set<Int>) async {
        let review = item.review
        guard !busy, canManageRoomRelease, target == item.target, state.agentReplyTarget() == item.target,
              submissionScope == review.scope, ContinuousClock.now < item.proof.deadline,
              allowsPrivateRelease(item.privateScope, reference: review.version?.id) else {
            status = "确认已过期或房间已变化，请刷新后重新核对。"
            return
        }
        guard allowsTrialReleaseTarget(review.version?.id) else {
            status = Self.trialPrivateReleaseUnavailable
            return
        }
        busy = true
        defer { finishBusy() }
        var requesting = false
        do {
            var version: AgentWorkflowVersion?
            if let reference = review.version?.id {
                version = try await state.workflowVersion(reference: reference)
            }
            let current = roomVersions.first { $0.familyKey == review.family }
            guard !Task.isCancelled, let scope = submissionScope, state.agentReplyTarget() == item.target,
                  let ticket = try? review.approve(checked: checked, scope: scope, current: current, version: version) else {
                status = "确认已失效，请重新核对版本和权限。"
                return
            }
            let client = try state.collaborationClient(for: item.target)
            let lastObservation = roomVersions.filter { $0.familyKey != review.family }
            guard allowsPrivateRelease(item.privateScope, reference: review.version?.id) else {
                status = "私有扩展目录已变化，请刷新后重新核对。"
                return
            }
            guard allowsTrialReleaseTarget(ticket.reference) else {
                status = Self.trialPrivateReleaseUnavailable
                return
            }
            requesting = true
            releaseReadback.beginWrite()
            let saved = try await client.setRoomExtension(ticket, proof: item.proof)
            guard state.agentReplyTarget() == item.target, submissionScope == scope, !Task.isCancelled else { return }
            releaseReadback.acceptMatchedObservation(review.scope, current: currentRoomScope,
                                                     releases: lastObservation + [saved])
            status = "已在当前房间\(review.action)。未运行模型。"
            await refreshSubmissions(client, in: item.target)
        } catch {
            status = requesting ? "版本变更未确认。请刷新后核对，不会自动重试。" : "无法核对所选版本，未改动房间。"
        }
    }

    private func open(reference: String, sourceID: Int? = nil) async {
        guard !busy, canManageRoomRelease, let target, let scope = submissionScope,
              scope.roomID == target.roomID, state.agentReplyTarget() == target else { return }
        busy = true
        defer { finishBusy() }
        do {
            let version = try await state.workflowVersion(reference: reference)
            guard version.template.extensionConfig != nil, state.agentReplyTarget() == target else {
                throw AgentWorkflowCatalogError.invalidDraft
            }
            let store = try AgentManagementModel.shared.extensionSubmissionStore()
            if let sourceID {
                let client = try state.collaborationClient(for: target)
                let operation = try await client.extensionSubmissionOperation(
                    messageID: sourceID, reference: reference, scope: scope)
                guard state.agentReplyTarget() == target, !Task.isCancelled else { return }
                try store.complete(scope: scope, reference: reference, operationID: operation)
                localPending = try store.intents(scope: scope)
                onStart(target, sourceID, version)
            } else {
                let pending = try store.intent(scope: scope, reference: reference)
                launch = .init(version: version, target: target, scope: scope, pending: pending)
            }
        } catch {
            status = "无法打开此版本或核实本机待提交记录。未发送新表单。"
        }
    }

    private func openConfirmed() {
        if let (item, source) = readyToOpen {
            readyToOpen = nil
            guard state.agentReplyTarget() == item.target else { return }
            localPending = (try? AgentManagementModel.shared.extensionSubmissionStore().intents(scope: item.scope)) ?? []
            onStart(item.target, source, item.version)
        } else if let target {
            Task { await reconcileSubmissions(in: target) }
        }
    }

    private func reconcileSubmissions(in room: AgentRoomReplyTarget) async {
        guard !busy, state.agentReplyTarget() == room,
              let client = try? state.collaborationClient(for: room) else { return }
        busy = true
        defer { finishBusy() }
        await refreshSubmissions(client, in: room)
    }
}

@MainActor
private struct AgentPrivateExtensionRepositoryView: View {
    @ObservedObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var repository = PackPreferences.current.string(forKey: "workspace.repository") ?? ""
    @State private var token = ""
    @State private var busy = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("GitHub 私有扩展仓库").font(.headline)
            if let name = state.privateExtensionCatalog?.privateRepositoryName {
                Text("当前连接 \(name)").foregroundStyle(.secondary)
            }
            TextField("仓库所有者/仓库名", text: $repository)
            SecureField("GitHub 令牌", text: $token)
            Text("令牌需具备该仓库的 Contents 读写权限，仅用于本次 App 会话。保存版本前会显示目标仓库。")
                .font(.caption).foregroundStyle(.secondary)
            if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            HStack {
                Button("关闭") { dismiss() }
                if state.privateExtensionCatalog != nil {
                    Button("断开连接") {
                        state.privateExtensionCatalog = nil
                        PackPreferences.current.removeObject(forKey: "workspace.repository")
                        dismiss()
                    }
                }
                Spacer()
                Button("核验并连接") { Task { await connect() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(repository.isEmpty || token.isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 460)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
    }

    private func connect() async {
        guard !busy else { return }
        busy = true
        status = "正在核验仓库…"
        let credential = token
        token = ""
        defer { busy = false }
        do {
            state.privateExtensionCatalog = try await AgentWorkflowCatalog.connectPrivate(repository: repository,
                                                                                           token: credential)
            PackPreferences.current.set(state.privateExtensionCatalog?.privateRepositoryName, forKey: "workspace.repository")
            dismiss()
        } catch AgentWorkflowCatalogError.privateRepositoryRequired {
            status = "请选择你有权限的 GitHub 私有仓库。"
        } catch AgentWorkflowCatalogError.invalidRepository {
            status = "请用「仓库所有者/仓库名」填写一个可用仓库。"
        } catch {
            status = "连接未确认。请检查仓库和令牌访问权限。"
        }
    }
}

@MainActor
private struct AgentExtensionReleaseSheet: View {
    @ObservedObject var state: AppState
    let target: AgentRoomReplyTarget
    let review: AgentExtensionReleaseReview
    let seconds: Int
    let deadline: ContinuousClock.Instant
    let apply: (Set<Int>) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var checked: Set<Int> = []
    @State private var expired = false
    @State private var targetWasLost = false

    private var targetChanged: Bool { targetWasLost || state.agentReplyTarget() != target }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(review.action)前核对").font(.headline)
            Text("房间 #\(review.scope.roomID) · 所有者 #\(review.scope.ownerID)")
            Text(targetChanged ? "房间或连接已变化。关闭后重新核对，不会沿用此次勾选。"
                 : expired ? "本次审阅已过期。关闭后重新核对，不会沿用此次勾选。"
                           : "此审阅只在 \(seconds) 秒内有效。更新版本或重连后，请重新核对。")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    Group {
                        Text(verbatim: "Hub 实例：\(review.scope.instanceID)")
                        Text(verbatim: "当前：\(review.current?.activeReference ?? "未启用")")
                        Text(verbatim: "上次：\(review.current?.previousReference ?? "无")")
                        Text(verbatim: "目标：\(review.version?.id ?? "停用")")
                    }.font(.caption.monospaced()).textSelection(.enabled)
                    GroupBox("若变更成功 · 本房间最多保留一个恢复目标") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: review.recoveryPreview.summary)
                            if let warning = review.recoveryPreview.warning {
                                Label {
                                    Text(verbatim: warning)
                                } icon: {
                                    Image(systemName: "exclamationmark.triangle")
                                }
                            }
                        }.font(.callout).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let version = review.version, let preview = review.rehearsal {
                        Text(verbatim: version.template.name).bold()
                        Text("本机模拟已通过。以下为合成样例，不代表真实模型结果或外部服务已连接。")
                            .font(.caption).foregroundStyle(.secondary)
                        extensionRequestPreview(version.template, source: preview.source)
                        Text(verbatim: preview.delivery).font(.callout).textSelection(.enabled)
                    }
                    Divider()
                    Text("逐项确认").bold()
                    ForEach(review.acknowledgements.indices, id: \.self) { index in
                        Toggle(isOn: Binding(
                            get: { checked.contains(index) },
                            set: { value in
                                if value { checked.insert(index) } else { checked.remove(index) }
                            })) {
                                Text(verbatim: review.acknowledgements[index]).fixedSize(horizontal: false, vertical: true)
                            }
                    }
                    Text("仅更新此房间的版本记录。不会自动读取外部资料、运行代码或授予账号权限。")
                        .font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("确认\(review.action)") {
                    guard !targetChanged else { return }
                    if ContinuousClock.now < deadline { apply(checked) } else { expired = true }
                }
                    .disabled(targetChanged || expired || checked != Set(review.acknowledgements.indices))
                    .buttonStyle(.borderedProminent)
            }
        }.padding(18).frame(width: 600, height: 550)
            .onChange(of: state.agentReplyTarget()) { _, latest in
                if latest != target { targetWasLost = true }
            }
            .task {
                do {
                    try await ContinuousClock().sleep(until: deadline)
                    expired = true
                } catch { }  // The sheet closed before the deadline.
            }
    }
}

@MainActor
struct AgentExtensionRehearsalView: View {
    let template: AgentWorkflowTemplate
    var rehearsal: AgentExtensionRehearsal? = nil

    var body: some View {
        if let preview = rehearsal ?? (try? AgentExtensionRehearsal(template: template)) {
            DisclosureGroup("本机演练通过 · 查看权限与模拟交付") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("仅用合成表单和模拟回执检查流程，不读外部资料、不调用模型。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(preview.disclosures.indices, id: \.self) { index in
                        Text(verbatim: preview.disclosures[index])
                    }
                    extensionRequestPreview(template, source: preview.source)
                    Text(verbatim: preview.delivery).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("本机演练未通过，无法保存。请检查表单、资料步骤和交付栏目。")
        }
    }
}

@MainActor
struct AgentExtensionEditorView: View {
    @ObservedObject var state: AppState
    let knownSkills: [String]
    let expectedRepositoryID: Int64?
    let onSave: (AgentWorkflowVersion) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: AgentExtensionDraft
    @State private var budget: String
    @State private var skillNames: String
    @State private var previewInput = ""
    @State private var previewValues: [UUID: String] = [:]
    @State private var previewEvidence: AgentGitHubReviewEvidence?
    @State private var previewPreparation: AgentExtensionPreparationRun?
    @State private var lab: Lab?
    @State private var showPrivateRepository = false
    @State private var busy = false
    @State private var status = ""

    private struct Lab: Identifiable {
        let id = UUID()
        let template: AgentWorkflowTemplate
        let sample: String
    }

    init(state: AppState, knownSkills: [String], draft: AgentExtensionDraft,
         expectedRepositoryID: Int64?, onSave: @escaping (AgentWorkflowVersion) -> Void) {
        self.state = state
        self.knownSkills = knownSkills
        self.expectedRepositoryID = expectedRepositoryID
        self.onSave = onSave
        _draft = State(initialValue: draft)
        _budget = State(initialValue: String(format: "%.6f", Double(draft.budgetMicrosUSD) / 1_000_000))
        _skillNames = State(initialValue: draft.skillNames.joined(separator: "、"))
    }

    private var catalog: AgentWorkflowCatalog? {
        guard let catalog = state.privateExtensionCatalog,
              expectedRepositoryID == nil || catalog.privateRepositoryID == expectedRepositoryID else { return nil }
        return catalog
    }

    private var configured: AgentExtensionDraft? {
        guard let dollars = Double(budget), dollars.isFinite, (0.000001...10_000).contains(dollars) else { return nil }
        var value = draft
        value.budgetMicrosUSD = Int64((dollars * 1_000_000).rounded())
        value.skillNames = skillNames.split(whereSeparator: { "、，,\n".contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("编辑扩展").font(.headline)
            Form {
                TextField("功能名称", text: $draft.name)
                inputEditor
                toolEditor
                AgentExtensionPreparationEditor(steps: $draft.preparationSteps, githubEnabled: draft.githubReview != nil)
                outputEditor
                HStack {
                    TextField("Hub 技能（用顿号分隔）", text: $skillNames)
                    if !knownSkills.isEmpty {
                        Menu("添加技能") {
                            ForEach(knownSkills, id: \.self) { skill in
                                Button(skill) {
                                    let selected = configured?.skillNames ?? []
                                    guard !selected.contains(skill) else { return }
                                    skillNames = (selected + [skill]).joined(separator: "、")
                                }
                            }
                        }
                    }
                }
                Picker("协作方式", selection: $draft.mode) {
                    Text("单 Agent").tag("focus")
                    Text("独立对比").tag("compare")
                    Text("分工与复核").tag("team")
                }.onChange(of: draft.mode) { _, mode in
                    draft.workerCount = AgentWorkflowTemplate.workers(for: mode).lowerBound
                }
                if draft.mode != "focus" {
                    Stepper("参与 Agent 数量 · \(draft.workerCount)", value: $draft.workerCount,
                            in: AgentWorkflowTemplate.workers(for: draft.mode))
                }
                TextField("默认预算（美元）", text: $budget)
                ForEach(AgentWorkflowTemplate.roles(for: draft.mode), id: \.self) { role in
                    TextField(extensionRoleLabel(role), text: Binding(
                        get: { draft.instructions[role, default: ""] },
                        set: { draft.instructions[role] = $0 }), axis: .vertical)
                        .lineLimit(2...5)
                }
                Section("试填与预览") {
                    if let configured, let template = try? configured.definition() {
                        AgentExtensionRehearsalView(template: template)
                        AgentExtensionFormFields(config: template.extensionConfig,
                                                 legacyInput: $previewInput, values: $previewValues)
                        if let plan = try? template.extensionPreparationPlan(values: previewValues) {
                            AgentExtensionPreparationView(plan: plan, run: $previewPreparation)
                        } else if template.extensionConfig?.preparationSteps == nil, let step = template.extensionConfig?.githubReview {
                            AgentExtensionGitHubPreview(step: step,
                                request: try? template.extensionGitHubRequest(values: previewValues),
                                evidence: $previewEvidence)
                        }
                        let result = extensionFormSource(template, input: previewInput, values: previewValues,
                                                         evidence: previewEvidence,
                                                         preparation: previewPreparation)
                        switch result {
                        case .success(let source):
                            extensionRequestPreview(template, source: source)
                        case .failure(let error):
                            Text(extensionFormMessage(error)).font(.caption).foregroundStyle(.secondary)
                        }
                        Button("用样例对比模型…") {
                            lab = .init(template: template, sample: (try? result.get()) ?? "")
                        }
                        if let columns = template.extensionConfig?.outputSections {
                            LabeledContent("交付栏目", value: columns.map(\.title).joined(separator: " · "))
                        }
                        Button("重置试填") {
                            previewInput = ""
                            previewValues = [:]
                            previewEvidence = nil
                            previewPreparation = nil
                        }
                    } else {
                        Text("请填写名称和角色指令，并检查表单、工具与结果栏目配置。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("保存位置") {
                    if let name = catalog?.privateRepositoryName {
                        Text("保存到 \(name)。版本包含角色指令、表单字段和默认值。")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if expectedRepositoryID != nil {
                        Text("重新连接此版本原来的私有仓库后继续编辑。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button(catalog == nil ? "连接 GitHub 私有仓库…" : "更换或重新连接仓库…") {
                        showPrivateRepository = true
                    }
                }
            }
            .disabled(busy)
            if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            HStack {
                Button("关闭") { dismiss() }.disabled(busy)
                Spacer()
                Button("保存到私有仓库") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || catalog == nil || !canRehearse)
            }
        }.padding(16).frame(minWidth: 560, minHeight: 490)
            .interactiveDismissDisabled(busy)
            .sheet(isPresented: $showPrivateRepository) {
                AgentPrivateExtensionRepositoryView(state: state)
            }
            .sheet(item: $lab) { item in
                AgentExtensionComparisonView(template: item.template, sample: item.sample)
            }
    }

    private var inputEditor: some View {
        Section("表单字段") {
            if draft.inputFields.isEmpty {
                TextField("单一输入框名称", text: $draft.inputLabel)
            }
            ForEach($draft.inputFields) { $field in
                let id = field.id
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("字段名称", text: $field.label)
                        Button("上移") { moveField(id) }
                            .disabled(draft.inputFields.first?.id == id)
                        Button("删除", role: .destructive) {
                            draft.inputFields.removeAll { $0.id == id }
                            previewValues.removeValue(forKey: id)
                            if draft.githubReview?.linkFieldID == id { draft.githubReview?.linkFieldID = nil }
                        }
                    }
                    Picker("类型", selection: Binding(get: { field.kind }, set: { kind in
                        field.kind = kind
                        field.options = []
                        field.defaultValue = ""
                        previewValues.removeValue(forKey: id)
                        if kind != .shortText, draft.githubReview?.linkFieldID == id {
                            draft.githubReview?.linkFieldID = nil
                        }
                    })) {
                        ForEach(AgentExtensionInputField.Kind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    Toggle("必填", isOn: $field.required)
                        .onChange(of: field.required) { _, required in
                            if !required, draft.githubReview?.linkFieldID == id {
                                draft.githubReview?.linkFieldID = nil
                            }
                        }
                    if field.kind == .choice {
                        TextField("选项，每行一项", text: Binding(
                            get: { field.options.joined(separator: "\n") },
                            set: { field.options = $0.components(separatedBy: .newlines) }), axis: .vertical)
                            .lineLimit(2...5)
                    }
                    TextField("默认值", text: $field.defaultValue)
                }.buttonStyle(.borderless)
            }
            Button("添加字段") { draft.inputFields.append(.init(label: "")) }
                .disabled(draft.inputFields.count >= AgentExtensionDraft.fieldLimit)
        }
    }

    private var toolEditor: some View {
        Section("公开资料工具") {
            Toggle("读取 GitHub PR", isOn: Binding(
                get: { draft.githubReview != nil },
                set: { enabled in
                    draft.githubReview = enabled ? .init(repository: "") : nil
                    if enabled, !draft.preparationSteps.isEmpty {
                        if draft.preparationSteps.count < 5 {
                            draft.preparationSteps.insert(.init(kind: .github, label: "GitHub PR 资料"), at: 0)
                        }
                    } else if !enabled {
                        draft.preparationSteps.removeAll { $0.kind == .github }
                        draft.preparationSteps.removeUnavailableUpstreamReferences()
                    }
                    previewEvidence = nil
                    previewPreparation = nil
                })).disabled(draft.githubReview == nil && draft.preparationSteps.count >= 5)
            if draft.githubReview != nil {
                TextField("允许的仓库（所有者/仓库）", text: Binding(
                    get: { draft.githubReview?.repository ?? "" },
                    set: { draft.githubReview?.repository = $0 }))
                Picker("PR 链接来自", selection: Binding(
                    get: { draft.githubReview?.linkFieldID },
                    set: { draft.githubReview?.linkFieldID = $0 })) {
                    Text("选择一个必填短文本字段").tag(UUID?.none)
                    ForEach(draft.inputFields.filter { $0.required && $0.kind == .shortText }) { field in
                        Text(field.label.isEmpty ? "未命名字段" : field.label).tag(Optional(field.id))
                    }
                }
                Toggle("包含有限的公开 Diff 片段", isOn: Binding(
                    get: { draft.githubReview?.includeDiffExcerpts ?? false },
                    set: { draft.githubReview?.includeDiffExcerpts = $0 }))
            }
        }
    }

    private var outputEditor: some View {
        Section("结果格式") {
            if draft.outputSections.isEmpty {
                Text("自由文本").foregroundStyle(.secondary)
            }
            ForEach($draft.outputSections) { $section in
                let id = section.id
                HStack {
                    TextField("栏目名称", text: $section.title)
                    Button("上移") { moveSection(id) }
                        .disabled(draft.outputSections.first?.id == id)
                    Button("删除", role: .destructive) { draft.outputSections.removeAll { $0.id == id } }
                }.buttonStyle(.borderless)
            }
            Button("添加栏目") { draft.outputSections.append(.init(title: "")) }
                .disabled(draft.outputSections.count >= AgentExtensionDraft.sectionLimit)
        }
    }

    private func moveField(_ id: UUID) {
        guard let index = draft.inputFields.firstIndex(where: { $0.id == id }), index > 0 else { return }
        draft.inputFields.swapAt(index, index - 1)
    }

    private func moveSection(_ id: UUID) {
        guard let index = draft.outputSections.firstIndex(where: { $0.id == id }), index > 0 else { return }
        draft.outputSections.swapAt(index, index - 1)
    }

    private var canRehearse: Bool {
        guard let configured, let template = try? configured.definition() else { return false }
        return (try? AgentExtensionRehearsal(template: template)) != nil
    }

    private func save() async {
        guard !busy, let configured, let catalog, canRehearse else { return }
        busy = true
        status = "正在提交 GitHub 版本…"
        defer { busy = false }
        do {
            let settings = state.privateExtensionCatalogGeneration
            let saved = try await catalog.savePrivate(configured)
            guard settings == state.privateExtensionCatalogGeneration else {
                status = "版本已保存到原仓库，当前目录未改动。"
                return
            }
            onSave(saved)
        } catch AgentWorkflowCatalogError.invalidToken {
            status = "GitHub 拒绝写入。请检查当前令牌的 Contents 写权限。"
        } catch AgentWorkflowCatalogError.privateRepositoryRequired, AgentWorkflowCatalogError.repositoryChanged {
            status = "仓库身份、可见性或默认分支已变化。请在扩展中心核对后重新连接。"
        } catch AgentWorkflowCatalogError.conflict {
            status = "GitHub 目录已变化。请刷新并从最新版本重新编辑。"
        } catch {
            status = "暂未确认保存结果。保留当前草稿，可再次提交同一版本以核对。"
        }
    }
}

@MainActor
private struct AgentExtensionRunView: View {
    @ObservedObject var state: AppState
    let version: AgentWorkflowVersion
    let target: AgentRoomReplyTarget
    let scope: AgentExtensionSubmissionScope
    @State private var pending: AgentExtensionSubmissionIntent?
    let onConfirmed: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var values: [UUID: String] = [:]
    @State private var evidence: AgentGitHubReviewEvidence?
    @State private var preparation: AgentExtensionPreparationRun?
    @State private var busy = false
    @State private var status = ""

    init(state: AppState, version: AgentWorkflowVersion, target: AgentRoomReplyTarget,
         scope: AgentExtensionSubmissionScope, pending: AgentExtensionSubmissionIntent?,
         onConfirmed: @escaping (Int) -> Void) {
        self.state = state
        self.version = version
        self.target = target
        self.scope = scope
        self._pending = State(initialValue: pending)
        self.onConfirmed = onConfirmed
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(version.template.name) · v\(version.template.version)").font(.headline)
            Text("目标房间：\(target.room)").font(.caption)
            let result = extensionFormSource(version.template, input: input, values: values,
                                             evidence: evidence, preparation: preparation)
            let body = pending?.body ?? (try? result.get())
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    AgentExtensionFormFields(config: version.template.extensionConfig, legacyInput: $input, values: $values)
                        .disabled(busy || pending != nil)
                    if let plan = try? version.template.extensionPreparationPlan(values: values) {
                        AgentExtensionPreparationView(plan: plan, run: $preparation)
                            .disabled(busy || pending != nil || state.agentReplyTarget() != target)
                    } else if version.template.extensionConfig?.preparationSteps == nil,
                              let step = version.template.extensionConfig?.githubReview {
                        AgentExtensionGitHubPreview(step: step,
                            request: try? version.template.extensionGitHubRequest(values: values), evidence: $evidence)
                            .disabled(busy || pending != nil || state.agentReplyTarget() != target)
                    }
                    if let body {
                        extensionRequestPreview(version.template, source: body)
                    } else if case .failure(let error) = result {
                        Text(extensionFormMessage(error)).font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if !status.isEmpty {
                Text(status).font(.caption)
            } else if pending != nil {
                Text("上次回执待核对。「核对并继续」会沿用原提交。").font(.caption)
            }
            HStack {
                Button("关闭") { dismiss() }.disabled(busy)
                Spacer()
                let includesEvidence = version.template.extensionConfig?.githubReview != nil
                    || version.template.extensionConfig?.preparationSteps != nil
                let sendLabel = includesEvidence ? "将表单和预览资料发到群聊" : "发到群聊并打开协作"
                Button(pending == nil ? sendLabel : "核对并继续") {
                    if let body { Task { await start(body: body) } }
                }.buttonStyle(.borderedProminent)
                    .disabled(busy || body == nil || state.agentReplyTarget() != target)
            }
        }.padding(16).frame(minWidth: 540, minHeight: 330)
            .interactiveDismissDisabled(busy)
    }

    private func start(body: String) async {
        guard !busy, state.agentReplyTarget() == target else { return }
        busy = true
        defer { busy = false }
        let store: AgentExtensionSubmissionStore
        let intent: AgentExtensionSubmissionIntent
        let client: HubClient
        do {
            client = try state.collaborationClient(for: target)
            store = try AgentManagementModel.shared.extensionSubmissionStore()
            intent = try store.stage(scope: scope, reference: version.id, body: body)
        } catch {
            status = "无法保存或恢复提交编号。本次没有发送新表单。"
            return
        }
        pending = intent
        do {
            let source = try await client.postExtensionInput(roomID: target.roomID, reference: version.id,
                                                             operationID: intent.id, body: intent.body, scope: scope)
            try store.complete(scope: scope, reference: version.id, operationID: intent.operationID)
            await state.refresh()
            guard state.agentReplyTarget() == target else { return }
            onConfirmed(source)
        } catch {
            status = "发布回执待核对。请确认房间仍启用此版本，继续时将沿用同一次提交。"
        }
    }
}

@MainActor
private struct AgentExtensionGitHubPreview: View {
    let step: AgentGitHubReviewStep
    let request: AgentGitHubReviewRequest?
    @Binding var evidence: AgentGitHubReviewEvidence?
    @State private var loading = false
    @State private var status = ""
    @State private var fetchID: UUID?
    @State private var fetchTask: Task<Void, Never>?
    @State private var showEvidence = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent("GitHub 仓库范围", value: step.repository)
            if let request {
                Text(verbatim: request.pullRequestURL).font(.caption).textSelection(.enabled)
                HStack {
                    Button(loading ? "正在读取…" : "从 GitHub 读取并预览") {
                        read(request)
                    }.disabled(loading)
                    if loading { Button("停止读取") { cancelRead() } }
                }
                if let evidence, evidence.request == request {
                    DisclosureGroup("已读取的公开资料", isExpanded: $showEvidence) {
                        ScrollView {
                            Text(verbatim: evidence.sourceText).font(.caption).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 220)
                    }
                }
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
        }.onChange(of: request) { _, _ in
            cancelRead()
            evidence = nil
            showEvidence = false
            status = ""
        }.onDisappear { cancelRead() }
    }

    private func cancelRead() {
        fetchID = nil
        fetchTask?.cancel()
        fetchTask = nil
        loading = false
    }

    private func read(_ request: AgentGitHubReviewRequest) {
        guard !loading else { return }
        let id = UUID()
        fetchID = id
        evidence = nil
        status = ""
        loading = true
        fetchTask = Task { await performRead(request, id: id) }
    }

    private func performRead(_ request: AgentGitHubReviewRequest, id: UUID) async {
        defer {
            if fetchID == id {
                loading = false
                fetchTask = nil
            }
        }
        do {
            let result = try await AgentGitHubReviewClient().read(request)
            guard fetchID == id, !Task.isCancelled else { return }
            evidence = result
            showEvidence = true
            status = "已读取提交 \(result.headSHA.prefix(10))。展开可审阅将使用的资料。"
        } catch {
            guard fetchID == id, !Task.isCancelled else { return }
            switch error as? AgentGitHubReviewError {
            case .rateLimited: status = "GitHub 暂时限制公开读取，请稍后重试。"
            case .pullRequestChanged: status = "读取期间 PR 有更新。请重新读取新提交。"
            case .responseTooLarge: status = "GitHub 响应超过本次预览支持的大小。"
            default: status = "公开 PR 资料暂不可用。请核对链接和 GitHub 连接。"
            }
        }
    }
}

private extension AgentExtensionInputField.Kind {
    var displayName: String {
        switch self {
        case .shortText: return "短文本"
        case .paragraph: return "多行文本"
        case .choice: return "下拉选项"
        }
    }
}

private struct AgentExtensionFormFields: View {
    let config: AgentExtensionConfiguration?
    @Binding var legacyInput: String
    @Binding var values: [UUID: String]

    var body: some View {
        if let fields = config?.inputFields {
            ForEach(fields) { field in
                let label = field.required ? field.label + "（必填）" : field.label
                let value = Binding(get: { values[field.id] ?? field.defaultValue },
                                    set: { values[field.id] = $0 })
                switch field.kind {
                case .shortText, .paragraph:
                    VStack(alignment: .leading, spacing: 4) {
                        Text(label).font(.caption)
                        if field.kind == .paragraph {
                            TextField(field.label, text: value, axis: .vertical).lineLimit(3...7)
                        } else {
                            TextField(field.label, text: value)
                        }
                    }
                case .choice:
                    Picker(label, selection: value) {
                        Text("请选择").tag("")
                        ForEach(field.options, id: \.self) { Text($0).tag($0) }
                    }
                }
            }
        } else {
            TextField(config?.inputLabel ?? "任务资料", text: $legacyInput, axis: .vertical).lineLimit(3...7)
        }
    }
}

private func extensionFormSource(_ template: AgentWorkflowTemplate, input: String,
                                 values: [UUID: String],
                                 evidence: AgentGitHubReviewEvidence?,
                                 preparation: AgentExtensionPreparationRun?) -> Result<String, Error> {
    Result {
        if let fields = template.extensionConfig?.inputFields {
            let currentIDs = Set(fields.map(\.id))
            let filtered = values.filter { currentIDs.contains($0.key) }
            let request = try template.extensionGitHubRequest(values: filtered)
            let matchingEvidence = evidence?.request == request ? evidence : nil
            return try template.extensionSource(values: filtered, githubEvidence: matchingEvidence,
                                                preparation: preparation)
        }
        return try template.extensionSource(input: input)
    }
}

private func extensionFormMessage(_ error: Error) -> String {
    if error is AgentExtensionPreparationError { return "请先完成并审阅所有资料步骤。" }
    switch error as? AgentGitHubReviewError {
    case .invalidLink: return "请填写授权仓库内的公开 GitHub PR 链接。"
    case .evidenceRequired: return "请先读取并审阅此 PR 的公开资料。"
    default: break
    }
    switch error as? AgentExtensionFormError {
    case .required(let label): return "请填写「\(label)」。"
    case .invalidField(let label): return "请检查「\(label)」的选项、长度或换行。"
    case .inputTooLarge: return "表单内容太长，请缩短后再试。"
    default: return "无法预览当前表单。"
    }
}

private func extensionRoleLabel(_ role: String) -> String {
    switch role {
    case "worker": return "分工执行"
    case "review": return "独立复核"
    case "independent-analysis": return "独立分析"
    case "synthesis": return "汇总与验收"
    default: return "直接执行"
    }
}

private func extensionRequestPreview(_ template: AgentWorkflowTemplate, source: String) -> some View {
    DisclosureGroup("预览各角色请求") {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(String(format: "默认预算 $%.6f", Double(template.budgetMicrosUSD) / 1_000_000))
                    .font(.caption)
                ForEach(AgentWorkflowTemplate.roles(for: template.mode), id: \.self) { role in
                    Text(extensionRoleLabel(role)).bold()
                    Text(template.prompt(role: role, source: source) ?? "").textSelection(.enabled)
                }
                if let skills = template.extensionConfig?.skillNames, !skills.isEmpty {
                    Text("声明的 Hub 技能：\(skills.joined(separator: "、"))").font(.caption)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxHeight: 190)
    }
}
