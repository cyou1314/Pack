import SwiftUI
import PackCore

struct PackRoomTeam: Codable, Identifiable {
    struct Member: Codable, Identifiable {
        let id: Int
        let name: String
        let displayName: String?
        let provider: String?
        let kind: String?
        let accessMode: String?
        let localAPI: Bool

        enum CodingKeys: String, CodingKey {
            case id, name, provider, kind
            case displayName = "display_name"
            case accessMode = "access_mode"
            case localAPI = "local_api"
        }

        var title: String {
            let label = displayName.flatMap { $0.isEmpty ? nil : $0 } ?? name
            guard let provider, !provider.isEmpty else { return label }
            let platform: String
            switch provider.lowercased() {
            case "muse", "muse4ai": platform = "Muse4AI"
            case "openai": platform = "OpenAI"
            case "gemini", "gemini-api": platform = "Gemini"
            case "doubao": platform = "豆包"
            case "chatgpt": platform = "ChatGPT"
            case "claude": platform = "Claude"
            default: platform = provider
            }
            return label.localizedCaseInsensitiveContains(platform) ? label : "\(label) · \(platform)"
        }
    }

    let id: Int
    let scoped: Bool
    let archived: Bool
    let members: [Member]

    enum CodingKeys: String, CodingKey {
        case id = "room_id"
        case scoped, archived, members
    }
}

struct PackRoomWorkItem: Identifiable {
    let id = UUID()
    var member = ""
    var work = ""
    var backups = [String]()

    var arguments: [String: Any] {
        ["member": member, "work": work, "backups": backups]
    }
}

@MainActor
struct RoomTeamButton: View {
    @ObservedObject var state: AppState
    @State private var roster: PackRoomTeam?
    @State private var selected: PackRoomTeam?

    var body: some View {
        TrialTeamAuditLauncher(state: state)
        Group {
            if let roster, roster.scoped, !roster.archived {
                Button("群内分工…") { selected = roster }
            }
        }
        .task(id: "\(state.collaborationScope):\(state.connected)") {
            roster = nil
            if let result = try? await state.roomTeam(), !Task.isCancelled { roster = result }
        }
        .sheet(item: $selected, onDismiss: { Task { await state.refresh() } }) { team in
            RoomTeamComposer(state: state, team: team)
        }
    }
}

@MainActor
private struct RoomTeamComposer: View {
    @ObservedObject var state: AppState
    let team: PackRoomTeam
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var agents = AgentManagementModel.shared
    @State private var budget: Int64 = 1_000_000
    @State private var approved = false
    @ObservedObject private var google = PackGoogleAccount.shared
    @State private var showTransfer = false
    @State private var transfer: RoomTransfer?
    @State private var subject = ""
    @State private var title = ""
    @State private var brief = ""
    @State private var lanes = [PackRoomWorkItem()]
    @State private var delegate = false
    @State private var reviewer = ""
    @State private var busy = false
    @State private var uncertain = false
    @State private var operation = UUID()
    @State private var error = ""

    private func target(_ member: PackRoomTeam.Member) -> RoomAPITarget? {
        guard transfer == nil, member.localAPI, member.accessMode != "readonly", !agents.pricingStorageUnavailable,
              let url = try? AgentHubMemberBindingStore.canonicalHubURL(state.agentBindingHubURL),
              let binding = agents.hubBindings.first(where: {
                  $0.memberID == member.id && $0.memberName == member.name && $0.hubURL == url
              }),
              let profile = agents.profiles.first(where: { $0.id == binding.profileID }),
              profile.mode == .officialAPI, profile.providerID == member.provider,
              profile.enabledCapabilities.contains(.chat), agents.credentialAvailability[profile.id] == .available,
              let price = agents.modelPrice(for: profile) else { return nil }
        return RoomAPITarget(binding: binding, pricing: price, displayName: profile.displayName)
    }

    private var eligible: [PackRoomTeam.Member] {
        team.members.filter { $0.accessMode != "readonly" && (!$0.localAPI || target($0) != nil) }
    }

    private func label(_ member: PackRoomTeam.Member) -> String {
        guard let api = target(member) else { return member.title }
        let platform = api.pricing.providerID == "openai" ? "OpenAI" : "Gemini"
        return "\(api.displayName) · \(platform) · \(api.pricing.modelID) · \(member.name.suffix(6))"
    }

    private var selectedAPIs: [RoomAPITarget] {
        team.members.filter { names.contains($0.name) }.compactMap { target($0) }
    }

    private var names: [String] {
        (lanes.flatMap { [$0.member] + $0.backups } + [reviewer]).filter { !$0.isEmpty }
    }

    private var delegationAvailable: Bool {
        guard let first = lanes.first, let selected = eligible.first(where: { $0.name == first.member }),
              selected.kind != "external", !selected.localAPI,
              !team.members.contains(where: { $0.localAPI && first.backups.contains($0.name) }) else { return false }
        return eligible.contains { $0.name != selected.name && $0.kind != "external" && !$0.localAPI }
    }

    private var ready: Bool {
        !busy && (transfer == nil || (google.drive?.identity.subject == subject
            && (transfer?.items.last?.review != true || !reviewer.isEmpty))) && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (selectedAPIs.isEmpty || approved)
            && Set(names).isSubset(of: Set(eligible.map(\.name)))
            && Set(names).count == names.count && lanes.allSatisfy { lane in
                let validBackups = lane.backups.count <= 3 && lane.backups.indices.allSatisfy { index in
                    let name = lane.backups[index]
                    return !name.isEmpty
                        && backupChoices(for: lane, excludingBackupAt: index).contains { $0.name == name }
                }
                return !lane.member.isEmpty
                    && !lane.work.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && validBackups
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("群内分工").font(.headline)
                Button("跨 Mac 交接…") { showTransfer = true }
                    .disabled(busy || uncertain || transfer != nil || !title.isEmpty || !brief.isEmpty
                              || !names.isEmpty || lanes.contains { !$0.work.isEmpty })
                Spacer()
                Button("关闭") { dismiss() }.disabled(busy)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let transfer {
                        Text("跨 Mac 接手只转交工作进度，不转移付费许可。为避免重复计费，本批不能用官方 API 执行、接力或复核。请重新选择其他成员并核对共享资料。")
                        if google.drive?.identity.subject != subject {
                            Text("请重新登录接收任务的 Google 账号。").foregroundStyle(.orange)
                            GoogleAccountPanel()
                        }
                        DisclosureGroup("将一并发送的原群资料") {
                            Text(transfer.memory).textSelection(.enabled)
                            ForEach(transfer.items, id: \.source) { item in
                                Text("#\(item.source) · \(item.work)\n\(item.checkpoint)").textSelection(.enabled)
                            }
                        }
                    }
                    Text("群成员").font(.subheadline)
                    Text(team.members.map { label($0) }.joined(separator: "、"))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    if transfer == nil && team.members.contains(where: \.localAPI) {
                        Text("在「Agent 管理」完成绑定并配置有效密钥和计价后，可选择 OpenAI 或 Gemini 官方 API。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if eligible.isEmpty {
                        Text(transfer == nil ? "当前群需要已接入任务队列的成员才能直接派发分工。"
                            : "本群暂无可接手的成员。请在有非 API 队列成员的群里重新打开交接。")
                            .font(.caption)
                    } else {
                        editor
                        if !selectedAPIs.isEmpty { apiApproval }
                    }
                }
            }
            if !eligible.isEmpty {
                HStack {
                    Spacer()
                    Button(uncertain ? "核对并重试同一次派发" : "派发给所选 AI") { submit() }
                        .buttonStyle(.borderedProminent).disabled(!ready)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 580, minHeight: 510)
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $showTransfer) {
            GoogleRoomView(state: state, roomID: team.id) { batch, account in
                guard let id = batch.operation else { return }
                subject = account
                transfer = batch
                operation = id
                title = batch.title
                brief = batch.brief
                lanes = batch.items.filter { !$0.review }.map { PackRoomWorkItem(work: $0.work) }
                reviewer = ""
                approved = false
                delegate = false
            }
        }
        .task { if team.members.contains(where: \.localAPI) { await agents.refresh() } }
        .onChange(of: selectedAPIs) { _, _ in approved = false }
        .onChange(of: budget) { _, _ in approved = false }
    }

    private var apiApproval: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("本批 API 共享预算（美元）", selection: $budget) {
                Text("$0.50").tag(Int64(500_000))
                Text("$1").tag(Int64(1_000_000))
                Text("$2").tag(Int64(2_000_000))
                Text("$5").tag(Int64(5_000_000))
            }
            Text("执行及接力账号各最多调用一次。按配置费率预留费用，仍受每个账号的预算限制。保持 Pack 打开并连接原 Hub，授权持续 2 小时。")
            Text("所选 API 会收到任务标题、目标、本人分工、房间摘要和已保存进度。复核者还会收到本批结果摘录。回复将发回本群。")
            Toggle("授权本批所选 API 执行及按顺序接力", isOn: $approved)
        }
        .font(.callout)
        .disabled(busy || uncertain)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("任务标题", text: $title).disabled(transfer != nil)
            Text("共同目标").font(.caption)
            TextEditor(text: $brief).frame(height: 70).border(.quaternary).accessibilityLabel("共同目标").disabled(transfer != nil)
            ForEach($lanes) { $lane in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Picker("执行成员", selection: $lane.member) {
                                Text("选择 AI").tag("")
                                ForEach(eligible) { Text(label($0)).tag($0.name) }
                            }
                            if lane.backups.isEmpty && !backupChoices(for: lane).isEmpty {
                                Button("添加额度接力 AI") { lane.backups.append("") }
                            }
                            if lanes.count > 1 && transfer == nil {
                                Button("移除分工") {
                                    let id = lane.id
                                    lanes.removeAll { $0.id == id }
                                }
                            }
                        }
                        if !lane.backups.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(lane.backups.indices, id: \.self) { index in
                                    HStack {
                                        Picker(index == 0 ? "额度接力 AI" : "接力顺序 \(index + 1)",
                                               selection: $lane.backups[index]) {
                                            Text("选择 AI").tag("")
                                            ForEach(backupChoices(for: lane, excludingBackupAt: index)) {
                                                Text(label($0)).tag($0.name)
                                            }
                                        }
                                        Button("移除") { lane.backups.remove(at: index) }
                                    }
                                }
                                if lane.backups.count < 3 && !backupChoices(for: lane).isEmpty {
                                    Button("添加下一位接力 AI") { lane.backups.append("") }
                                }
                                Text(transfer == nil
                                    ? "按顺序尝试。确认发送前额度用尽或 API 明确拒绝额度请求后，下一位沿用房间摘要与已保存进度。API 接力会尝试调用，实际余量由服务商确认。"
                                    : "确认发送前额度用尽后，下一位沿用房间摘要与已保存进度。").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        TextField("这位成员的具体分工", text: $lane.work, axis: .vertical).lineLimit(2...4).disabled(transfer != nil)
                    }
                }
                .onChange(of: lane.member) { _, _ in lane.backups = [] }
            }
            Button("添加并行分工") { lanes.append(.init()) }
                    .disabled(transfer != nil || lanes.count + (reviewer.isEmpty ? 0 : 1) >= min(eligible.count, 6))
            if lanes.count < 6 && (transfer == nil || transfer?.items.last?.review == true) {
                Picker("完成后汇总复核", selection: $reviewer) {
                    Text(transfer == nil ? "不另设复核" : "请选择复核成员").tag("")
                    ForEach(eligible) { Text(label($0)).tag($0.name) }
                }
                if !reviewer.isEmpty {
                    Text("收齐本批成果后，将结果摘录交给该 AI 复核。").font(.caption)
                }
            }
            if delegationAvailable && transfer == nil {
                Toggle("允许第一位执行成员从本群名单建立一个任务子群", isOn: $delegate)
            }
        }
        .disabled(busy || uncertain)
    }

    private func backupChoices(for lane: PackRoomWorkItem,
                                excludingBackupAt index: Int? = nil) -> [PackRoomTeam.Member] {
        guard let primary = eligible.first(where: { $0.name == lane.member }),
              primary.kind != "external", let provider = primary.provider, !provider.isEmpty else { return [] }
        var reserved = Set(lanes.flatMap { item -> [String] in
            let selected = item.backups.enumerated().compactMap { offset, name in
                item.id == lane.id && offset == index ? nil : name
            }
            return [item.member] + selected
        }.filter { !$0.isEmpty })
        if !reviewer.isEmpty { reserved.insert(reviewer) }
        return eligible.filter { candidate in
            candidate.name != primary.name && candidate.kind != "external"
                && candidate.provider?.isEmpty == false && !reserved.contains(candidate.name)
        }
    }

    private func submit() {
        guard ready else { return }
        let targets = selectedAPIs
        let scope = state.collaborationScope
        busy = true
        error = ""
        Task {
            defer { busy = false }
            do {
                let review = reviewer.isEmpty ? nil : PackRoomWorkItem(member: reviewer,
                    work: transfer?.items.last?.work ?? "汇总本批已提交的结果。核对一致性、证据与缺项，给出复核结论。")
                var workers: [RoomAPIWorker] = []
                do {
                    for target in targets {
                        workers.append(try await agents.prepareRoomWorker(target))
                    }
                } catch {
                    self.error = "请核对本机 API 绑定、计价和钥匙串后再派发。"
                    return
                }
                guard state.collaborationScope == scope, selectedAPIs == targets,
                      transfer == nil || google.drive?.identity.subject == subject else {
                    error = "连接或账号已变化，请重新打开群内分工。"
                    return
                }
                _ = try await state.launchRoomTeam(roomID: team.id, title: title, brief: brief, work: lanes,
                    reviewer: review, delegate: delegate && delegationAvailable, operation: operation,
                    workers: workers, budget: budget, transfer: transfer)
                if let transfer, google.drive?.identity.subject == subject { google.received(transfer.id) }
                uncertain = false
                dismiss()
            } catch HubError.toolError(let detail) {
                if uncertain {
                    error = "上一次派发仍待核对。请返回原连接后用这个提交编号重试。"
                } else {
                    error = detail
                    if transfer == nil { operation = UUID() }
                }
            } catch {
                uncertain = true
                self.error = "派发回执暂未确认。可使用同一提交编号重试。"
            }
        }
    }
}
