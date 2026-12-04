import SwiftUI
import PackCore

@MainActor
struct AgentExtensionCenterView: View {
    @ObservedObject var state: AppState
    let onStart: (AgentRoomReplyTarget, Int, AgentWorkflowVersion) -> Void

    private let catalog = AgentWorkflowCatalog()
    @State private var entries: [AgentWorkflowVersion] = []
    @State private var skills: [String] = []
    @State private var roomVersions: [AgentRoomExtension] = []
    @State private var target: AgentRoomReplyTarget?
    @State private var editor: Edit?
    @State private var launch: Launch?
    @State private var readyToOpen: (Launch, Int)?
    @State private var busy = false
    @State private var status = ""

    private struct Edit: Identifiable {
        let id = UUID()
        let draft: AgentExtensionDraft
    }

    private struct Launch: Identifiable {
        let id = UUID()
        let version: AgentWorkflowVersion
        let target: AgentRoomReplyTarget
    }

    private var latest: [AgentWorkflowVersion] {
        Dictionary(grouping: entries, by: { $0.template.familyKey }).values.compactMap {
            $0.max { $0.template.version < $1.template.version }
        }.sorted { $0.template.name.localizedStandardCompare($1.template.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("当前房间：\(state.currentRoom)").foregroundStyle(.secondary)
                Spacer()
                Button("从 GitHub 刷新") { Task { await refresh() } }
                Button("新建扩展…") { editor = .init(draft: .init()) }
                    .buttonStyle(.borderedProminent)
            }.disabled(busy)
            if busy { ProgressView().controlSize(.small) }
            if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(latest) { entry in extensionRow(entry) }
                    if latest.isEmpty, !busy { Text("暂无已加载的模板").foregroundStyle(.secondary) }
                }
            }
        }
        .padding(16)
        .task { await refresh() }
        .sheet(item: $editor) { edit in
            AgentExtensionEditorView(catalog: catalog, knownSkills: skills, draft: edit.draft) { saved in
                editor = nil
                entries.removeAll { $0.template.id == saved.template.id }
                entries.append(saved)
                status = "已保存 \(saved.template.name) v\(saved.template.version) 到 GitHub。"
            }
        }
        .sheet(item: $launch, onDismiss: openConfirmed) { item in
            AgentExtensionRunView(state: state, version: item.version, target: item.target) { source in
                readyToOpen = (item, source)
                launch = nil
            }
        }
    }

    private func extensionRow(_ entry: AgentWorkflowVersion) -> some View {
        let template = entry.template
        let release = roomVersions.first { $0.familyKey == template.familyKey }
        return GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Text(template.name).font(.headline)
                let defaultLabel = template.extensionConfig == nil ? "可复制的工作流" : "房间尚未启用"
                Text(release?.activeReference.map { "当前使用 v\(referenceVersion($0))" } ?? defaultLabel)
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("复制…") { editor = .init(draft: .init(from: template, copying: true)) }
                    if template.extensionConfig != nil {
                        Button("编辑新版本…") { editor = .init(draft: .init(from: template)) }
                        Button("启用 v\(template.version)") {
                            Task { await activate(reference: entry.id, family: template.familyKey, replacing: release?.activeReference) }
                        }.disabled(target == nil || release?.activeReference == entry.id)
                        if let active = release?.activeReference {
                            Button("打开功能…") { Task { await open(reference: active) } }
                                .buttonStyle(.borderedProminent)
                        }
                        if let release {
                            Menu("版本管理") {
                                if let active = release.activeReference {
                                    Button("停用") {
                                        Task { await activate(reference: nil, family: template.familyKey, replacing: active) }
                                    }
                                }
                                if let previous = release.previousReference, previous != release.activeReference {
                                    Button("恢复至 v\(referenceVersion(previous))") {
                                        Task { await activate(reference: previous, family: template.familyKey,
                                                              replacing: release.activeReference) }
                                    }
                                }
                            }
                        }
                    }
                }.disabled(busy)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity)
    }

    private func referenceVersion(_ ref: String) -> String {
        let descriptor = ref.split(separator: "@", maxSplits: 1).first ?? ""
        return descriptor.split(separator: ":").last.map { String($0) } ?? "?"
    }

    private func refresh() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            entries = try await catalog.latest()
            status = ""
        } catch {
            status = "暂时无法读取 GitHub 扩展目录。"
        }
        target = nil
        roomVersions = []
        guard let room = state.agentReplyTarget() else {
            if status.isEmpty { status = "连接当前房间后可启用扩展。" }
            return
        }
        do {
            let client = try state.collaborationClient(for: room)
            let roomReleases = try await client.roomExtensions(roomID: room.roomID)
            guard state.agentReplyTarget() == room, !Task.isCancelled else { return }
            target = room
            roomVersions = roomReleases
            skills = (try? await state.extensionSkillNames()) ?? []
        } catch {
            if status.isEmpty { status = "当前 Hub 暂时无法读取房间扩展。" }
        }
    }

    private func activate(reference: String?, family: String, replacing expected: String?) async {
        guard !busy, let target, state.agentReplyTarget() == target else { return }
        busy = true
        defer { busy = false }
        do {
            if let reference {
                let version = try await catalog.version(reference: reference)
                guard version.template.extensionConfig != nil, version.template.familyKey == family else {
                    throw AgentWorkflowCatalogError.invalidDraft
                }
            }
            let client = try state.collaborationClient(for: target)
            let saved = try await client.setRoomExtension(roomID: target.roomID, familyKey: family,
                                                         reference: reference, expected: expected)
            guard state.agentReplyTarget() == target else { return }
            roomVersions.removeAll { $0.familyKey == family }
            roomVersions.append(saved)
            status = reference == nil ? "已在当前房间停用。" : "当前房间已启用所选版本。"
        } catch {
            status = "启用状态待核对。请刷新后确认当前版本。"
        }
    }

    private func open(reference: String) async {
        guard !busy, let target, state.agentReplyTarget() == target else { return }
        busy = true
        defer { busy = false }
        do {
            let version = try await catalog.version(reference: reference)
            guard version.template.extensionConfig != nil, state.agentReplyTarget() == target else {
                throw AgentWorkflowCatalogError.invalidDraft
            }
            launch = .init(version: version, target: target)
        } catch {
            status = "暂时无法打开此启用版本。"
        }
    }

    private func openConfirmed() {
        guard let (item, source) = readyToOpen else { return }
        readyToOpen = nil
        guard state.agentReplyTarget() == item.target else { return }
        onStart(item.target, source, item.version)
    }
}

@MainActor
private struct AgentExtensionEditorView: View {
    let catalog: AgentWorkflowCatalog
    let knownSkills: [String]
    let onSave: (AgentWorkflowVersion) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: AgentExtensionDraft
    @State private var budget: String
    @State private var skillNames: String
    @State private var previewInput = ""
    @State private var token = ""
    @State private var busy = false
    @State private var status = ""

    init(catalog: AgentWorkflowCatalog, knownSkills: [String], draft: AgentExtensionDraft,
         onSave: @escaping (AgentWorkflowVersion) -> Void) {
        self.catalog = catalog
        self.knownSkills = knownSkills
        self.onSave = onSave
        _draft = State(initialValue: draft)
        _budget = State(initialValue: String(format: "%.6f", Double(draft.budgetMicrosUSD) / 1_000_000))
        _skillNames = State(initialValue: draft.skillNames.joined(separator: "、"))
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
                TextField("输入框名称", text: $draft.inputLabel)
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
                TextField("预览用输入", text: $previewInput, axis: .vertical).lineLimit(2...4)
                if let configured, let template = try? configured.definition(),
                   let body = try? template.extensionSource(input: previewInput) {
                    extensionRequestPreview(template, source: body)
                }
                SecureField("GitHub 令牌（此仓库 Contents 写权限）", text: $token)
                Text("模板会提交到公开的 Pack 目录。预览用输入和令牌仅用于本窗口。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(busy)
            if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            HStack {
                Button("关闭") { dismiss() }.disabled(busy)
                Spacer()
                Button("将新版本保存到 GitHub") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || token.isEmpty || configured.flatMap { try? $0.definition() } == nil)
            }
        }.padding(16).frame(minWidth: 560, minHeight: 490)
            .interactiveDismissDisabled(busy)
    }

    private func save() async {
        guard !busy, let configured, !token.isEmpty else { return }
        busy = true
        let credential = token
        token = ""
        status = "正在提交 GitHub 版本…"
        defer { busy = false }
        do {
            onSave(try await catalog.save(configured, token: credential))
        } catch AgentWorkflowCatalogError.invalidToken {
            status = "GitHub 拒绝写入，请核对令牌和仓库写权限。"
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
    let onConfirmed: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var pending: (id: UUID, body: String)?
    @State private var busy = false
    @State private var status = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(version.template.name) · v\(version.template.version)").font(.headline)
            Text("目标房间：\(target.room)").font(.caption)
            TextField(version.template.extensionConfig?.inputLabel ?? "任务资料", text: $input, axis: .vertical)
                .lineLimit(3...7)
                .disabled(busy || pending != nil)
            let body = pending?.body ?? (try? version.template.extensionSource(input: input))
            if let body {
                extensionRequestPreview(version.template, source: body)
            }
            if !status.isEmpty { Text(status).font(.caption) }
            HStack {
                Button("关闭") { dismiss() }.disabled(busy)
                Spacer()
                Button(pending == nil ? "发到群聊并打开协作" : "核对并继续") {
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
        let intent = pending ?? (id: UUID(), body: body)
        pending = intent
        do {
            let client = try state.collaborationClient(for: target)
            let source = try await client.postExtensionInput(roomID: target.roomID, reference: version.id,
                                                             operationID: intent.id, body: intent.body)
            await state.refresh()
            guard state.agentReplyTarget() == target else { return }
            onConfirmed(source)
        } catch {
            status = "发布回执待核对。请确认房间仍启用此版本，继续时将沿用同一次提交。"
        }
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
