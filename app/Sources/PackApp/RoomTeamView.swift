import SwiftUI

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
    @State private var title = ""
    @State private var brief = ""
    @State private var lanes = [PackRoomWorkItem()]
    @State private var delegate = false
    @State private var reviewer = ""
    @State private var busy = false
    @State private var uncertain = false
    @State private var operation = UUID()
    @State private var error = ""

    private var eligible: [PackRoomTeam.Member] {
        team.members.filter { !$0.localAPI && $0.accessMode != "readonly" }
    }

    private var names: [String] {
        (lanes.flatMap { [$0.member] + $0.backups } + [reviewer]).filter { !$0.isEmpty }
    }

    private var delegationAvailable: Bool {
        guard let first = lanes.first, let selected = eligible.first(where: { $0.name == first.member }),
              selected.kind != "external" else { return false }
        return eligible.contains { $0.name != selected.name && $0.kind != "external" }
    }

    private var ready: Bool {
        !busy && !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
                Spacer()
                Button("关闭") { dismiss() }.disabled(busy)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("群成员").font(.subheadline)
                    Text(team.members.map(\.title).joined(separator: "、"))
                        .foregroundStyle(.secondary).textSelection(.enabled)
                    if team.members.contains(where: \.localAPI) {
                        Text("通过本机 API 接入的成员可在本群的「本机协作」里审阅和执行。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if eligible.isEmpty {
                        Text("当前群需要已接入任务队列的成员才能直接派发分工。")
                            .font(.caption)
                    } else {
                        editor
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
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("任务标题", text: $title)
            Text("共同目标").font(.caption)
            TextEditor(text: $brief).frame(height: 70).border(.quaternary).accessibilityLabel("共同目标")
            ForEach($lanes) { $lane in
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Picker("执行成员", selection: $lane.member) {
                                Text("选择 AI").tag("")
                                ForEach(eligible) { Text($0.title).tag($0.name) }
                            }
                            if lane.backups.isEmpty && !backupChoices(for: lane).isEmpty {
                                Button("添加额度接力 AI") { lane.backups.append("") }
                            }
                            if lanes.count > 1 {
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
                                                Text($0.title).tag($0.name)
                                            }
                                        }
                                        Button("移除") { lane.backups.remove(at: index) }
                                    }
                                }
                                if lane.backups.count < 3 && !backupChoices(for: lane).isEmpty {
                                    Button("添加下一位接力 AI") { lane.backups.append("") }
                                }
                                Text("按顺序尝试。仅在发送前确认额度耗尽且接收 AI 在线、额度有余量时接力，并继续同一任务的房间摘要与已保存进度。").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        TextField("这位成员的具体分工", text: $lane.work, axis: .vertical).lineLimit(2...4)
                    }
                }
                .onChange(of: lane.member) { _, _ in lane.backups = [] }
            }
            Button("添加并行分工") { lanes.append(.init()) }
                    .disabled(lanes.count + (reviewer.isEmpty ? 0 : 1) >= min(eligible.count, 6))
            if lanes.count < 6 {
                Picker("完成后汇总复核", selection: $reviewer) {
                    Text("不另设复核").tag("")
                    ForEach(eligible) { Text($0.title).tag($0.name) }
                }
                if !reviewer.isEmpty {
                    Text("收齐本批成果后，将结果摘录交给该 AI 复核。").font(.caption)
                }
            }
            if delegationAvailable {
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
        busy = true
        error = ""
        Task {
            defer { busy = false }
            do {
                let review = reviewer.isEmpty ? nil : PackRoomWorkItem(member: reviewer,
                    work: "汇总本批已提交的结果。核对一致性、证据与缺项，给出复核结论。")
                _ = try await state.launchRoomTeam(roomID: team.id, title: title, brief: brief, work: lanes,
                    reviewer: review, delegate: delegate && delegationAvailable, operation: operation)
                uncertain = false
                dismiss()
            } catch HubError.toolError(let detail) {
                if uncertain {
                    error = "上一次派发仍待核对。请返回原连接后用这个提交编号重试。"
                } else {
                    error = detail
                    operation = UUID()
                }
            } catch {
                uncertain = true
                self.error = "派发回执暂未确认。可使用同一提交编号重试。"
            }
        }
    }
}
