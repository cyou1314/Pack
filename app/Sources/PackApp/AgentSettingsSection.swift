import SwiftUI
import PackCore

@MainActor
struct AgentSettingsSection: View {
    @ObservedObject private var model = AgentSettingsModel.shared
    @State private var provider = "openai"
    @State private var name = ""
    @State private var modelID = ""
    @State private var key = ""
    @State private var selectedID: UUID?

    private var selected: AgentProfile? {
        model.profiles.first { $0.id == selectedID }
    }

    var body: some View {
        GroupBox("Agent 管理 · 本机") {
            VStack(alignment: .leading, spacing: DesignTokens.settingsGap) {
                HStack {
                    Text("官方 API 连接").font(DesignTokens.fontTitle)
                    Spacer()
                    if model.busy { ProgressView().controlSize(.small) }
                    if model.testing {
                        Button("停止测试") { model.cancelTest() }
                    }
                    Button("刷新") { model.refresh() }.disabled(model.busy)
                }
                Text("此处配置独立 API Agent。个人账号、原生会话及群聊任务接入暂未开放，不影响现有 Muse 成员。")
                    .font(DesignTokens.fontSmall).foregroundStyle(DesignTokens.subText)
                if !model.notice.isEmpty {
                    Text(verbatim: model.notice).font(DesignTokens.fontSmall)
                }
                if let pending = model.pending {
                    recovery(pending)
                }
                if model.ready {
                    VStack(alignment: .leading, spacing: DesignTokens.detailSpacing) {
                        if model.profiles.isEmpty {
                            Text("尚未添加 Agent").foregroundStyle(DesignTokens.subText)
                        } else {
                            Picker("已保存 Agent", selection: $selectedID) {
                                Text("请选择").tag(nil as UUID?)
                                ForEach(model.profiles) { profile in
                                    Text(verbatim: profile.displayName).tag(Optional(profile.id))
                                }
                            }
                            if let selected {
                                AgentProfileSettings(model: model, profile: selected)
                                    .id(selected.id)
                            }
                        }
                        Divider()
                        addForm
                    }
                    .disabled(model.busy)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { model.refresh() }
        .onChange(of: model.profiles) { _, profiles in
            if let selectedID, !profiles.contains(where: { $0.id == selectedID }) {
                self.selectedID = nil
            }
        }
        .onDisappear { key = "" }
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: DesignTokens.detailSpacing) {
            Text("添加 API Agent").font(DesignTokens.fontTitle)
            Picker("服务商", selection: $provider) {
                Text("OpenAI API").tag("openai")
                Text("Gemini API").tag("gemini-api")
            }
            TextField("显示名称", text: $name).textFieldStyle(.roundedBorder)
            TextField("模型 ID（填写账户实际可用的模型）", text: $modelID)
                .textFieldStyle(.roundedBorder)
            SecureField("API Key", text: $key).textFieldStyle(.roundedBorder)
            Text("密钥保存在本机钥匙串。保存不会向服务商发出请求，也不会导入个人账号记忆。")
                .font(DesignTokens.fontSmall).foregroundStyle(DesignTokens.subText)
            Button("添加 Agent") {
                guard !model.busy else { return }
                model.add(provider: provider, name: name, model: modelID, key: key)
                key = ""
            }
            .disabled(model.pending != nil || key.isEmpty ||
                      !AgentSettingsModel.validFields(name: name, model: modelID))
        }
        .onChange(of: provider) { _, _ in key = ""; modelID = "" }
    }

    private func recovery(_ intent: AgentProvisioningIntent) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.detailSpacing) {
            Text("存在待处理的凭证恢复记录").foregroundStyle(DesignTokens.amber)
            Text(verbatim: intent.providerID + " · " + intent.profileID.uuidString)
                .font(DesignTokens.fontSmall).textSelection(.enabled)
            switch model.recoveryState {
            case .credentialAbsent, .registeredCredentialAvailable, .registeredCredentialMissing:
                Text("记录已满足安全清理条件；清理后仍可保留 Agent 或恢复缺失密钥。")
                    .font(DesignTokens.fontSmall)
                Button("确认清理恢复记录") {
                    model.acknowledge(operationID: intent.operationID)
                }.disabled(model.busy)
            case .orphanCredentialPresent:
                AgentOrphanSettings(model: model, intent: intent)
                    .id(intent.operationID)
            case .identityConflict:
                Text("身份冲突：已阻止自动处理，请勿重复创建。").font(DesignTokens.fontSmall)
            case nil:
                Text("暂无法确认恢复状态，请检查钥匙串权限后刷新。").font(DesignTokens.fontSmall)
            }
        }
    }
}

@MainActor
private struct AgentProfileSettings: View {
    @ObservedObject var model: AgentSettingsModel
    let profile: AgentProfile
    @State private var name: String
    @State private var modelID: String
    @State private var key = ""
    @State private var confirmation: Confirmation?
    @State private var showConfirmation = false

    private enum Confirmation {
        case replaceKey
        case disconnect
        case delete
        case test

        var label: String {
            switch self {
            case .replaceKey: return "替换本地密钥"
            case .disconnect: return "断开本地凭证"
            case .delete: return "永久删除本机 Agent 配置"
            case .test: return "发送在线测试"
            }
        }

        var explanation: String {
            switch self {
            case .replaceKey: return "替换此 Agent 的本地密钥，不撤销服务商侧旧密钥。"
            case .disconnect: return "仅删除本地密钥，保留 Agent 配置；不撤销服务商密钥。"
            case .delete: return "仅删除已断开的本机 Agent 配置，不删除服务商账户或历史。"
            case .test: return "向所选服务商发送固定文本 Reply with OK.，可能产生 API 费用。不发送群聊消息、记忆或文件。"
            }
        }
    }

    init(model: AgentSettingsModel, profile: AgentProfile) {
        self.model = model
        self.profile = profile
        _name = State(initialValue: profile.displayName)
        _modelID = State(initialValue: profile.modelID ?? "")
    }

    private var availability: AgentCredentialAvailability? {
        model.availability[profile.id]
    }

    private var blocked: Bool {
        model.pending?.profileID == profile.id
    }

    private var supported: Bool {
        AgentSettingsModel.supportedProviders.contains(profile.providerID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.detailSpacing) {
            Text(verbatim: profile.providerID + " · " +
                 (profile.mode == .officialAPI ? "官方 API" : "个人账号"))
                .font(DesignTokens.fontSmall).foregroundStyle(DesignTokens.subText)
            if profile.mode == .officialAPI {
                Text(statusText).font(DesignTokens.fontSmall)
                if blocked {
                    Text("此 Agent 需要先完成恢复核验。").foregroundStyle(DesignTokens.amber)
                }
                VStack(alignment: .leading, spacing: DesignTokens.detailSpacing) {
                    TextField("显示名称", text: $name).textFieldStyle(.roundedBorder)
                    TextField("模型 ID", text: $modelID).textFieldStyle(.roundedBorder)
                    Button("保存配置") { model.edit(id: profile.id, name: name, model: modelID) }
                        .disabled(!AgentSettingsModel.validFields(name: name, model: modelID))
                    SecureField("新 API Key", text: $key).textFieldStyle(.roundedBorder)
                    HStack {
                        Button("恢复密钥") {
                            guard !model.busy else { return }
                            model.setKey(id: profile.id, key: key, replacing: false)
                            key = ""
                        }.disabled(key.isEmpty || availability != .missing)
                        Button("替换密钥") { confirm(.replaceKey) }
                            .disabled(key.isEmpty || availability != .available)
                        Spacer()
                        Button("断开") { confirm(.disconnect) }
                            .disabled(availability != .available)
                        Button("删除配置", role: .destructive) { confirm(.delete) }
                            .disabled(availability != .missing)
                    }
                    Button("在线测试连接") { confirm(.test) }
                        .disabled(!supported || availability != .available ||
                                  !profile.enabledCapabilities.contains(.chat) ||
                                  (profile.modelID ?? "").isEmpty)
                    if !supported {
                        Text("该服务商尚无可用 API Adapter。").font(DesignTokens.fontSmall)
                    }
                }.disabled(blocked)
                if model.testProfileID == profile.id, let result = model.testResult {
                    Text("测试响应").font(DesignTokens.fontTitle)
                    Text(verbatim: result).textSelection(.enabled)
                }
            } else {
                Text("原生账号连接尚未在此页面开放。").font(DesignTokens.fontSmall)
            }
        }
        .onChange(of: profile) { _, updated in
            name = updated.displayName
            modelID = updated.modelID ?? ""
            key = ""
        }
        .onDisappear { key = "" }
        .alert(confirmation?.label ?? "确认操作", isPresented: $showConfirmation) {
            Button("取消", role: .cancel) { confirmation = nil }
            if let action = confirmation {
                Button(action.label, role: action == .delete || action == .disconnect ? .destructive : nil) {
                    execute(action)
                    confirmation = nil
                }
            }
        } message: {
            Text(confirmation?.explanation ?? "")
        }
    }

    private var statusText: String {
        switch availability {
        case .available: return "本地密钥已保存（不代表在线有效）"
        case .missing: return "缺少本地密钥"
        case nil: return "凭证状态未知或不可读取"
        }
    }

    private func confirm(_ action: Confirmation) {
        confirmation = action
        showConfirmation = true
    }

    private func execute(_ action: Confirmation) {
        guard !model.busy, model.pending?.profileID != profile.id,
              model.profiles.contains(where: { $0.id == profile.id }) else { return }
        switch action {
        case .replaceKey:
            model.setKey(id: profile.id, key: key, replacing: true)
            key = ""
        case .disconnect: model.disconnect(id: profile.id)
        case .delete: model.remove(id: profile.id)
        case .test: model.test(id: profile.id)
        }
    }
}


@MainActor
private struct AgentOrphanSettings: View {
    @ObservedObject var model: AgentSettingsModel
    let intent: AgentProvisioningIntent
    @State private var key = ""
    @State private var name = ""
    @State private var modelID = ""
    @State private var confirmDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.detailSpacing) {
            Text("重新输入原密钥核验身份。无法核验时请保留记录；不会自动接管或删除。")
                .font(DesignTokens.fontSmall)
            SecureField("原 API Key", text: $key).textFieldStyle(.roundedBorder)
            TextField("恢复后的显示名称", text: $name).textFieldStyle(.roundedBorder)
            TextField("恢复后的模型 ID", text: $modelID).textFieldStyle(.roundedBorder)
            HStack {
                Button("恢复为 Agent") { resolve(discard: false) }
                    .disabled(key.isEmpty || !AgentSettingsModel.validFields(name: name, model: modelID))
                Button("删除孤立凭证", role: .destructive) { confirmDiscard = true }
                    .disabled(key.isEmpty)
            }
        }
        .disabled(model.busy)
        .onDisappear { key = "" }
        .alert("删除孤立凭证？", isPresented: $confirmDiscard) {
            Button("取消", role: .cancel) {}
            Button("核验并删除本地凭证", role: .destructive) { resolve(discard: true) }
        } message: {
            Text("仅删除与当前恢复记录和输入密钥匹配的本地孤立凭证。不撤销服务商密钥。")
        }
    }

    private func resolve(discard: Bool) {
        guard !model.busy, model.pending == intent else { return }
        model.resolveOrphan(intent: intent, key: key, name: name, model: modelID, discard: discard)
        key = ""
    }
}
