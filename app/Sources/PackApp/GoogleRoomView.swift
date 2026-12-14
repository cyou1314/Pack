import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PackCore

@MainActor
final class PackGoogleAccount: ObservableObject {
    static let shared = PackGoogleAccount()
    @Published private(set) var drive: PackDrive?
    @Published private(set) var devices = [PackMac]()
    let history = HistoryCoordinator()
    @Published private(set) var histories = [PackDrive.File]()
    @Published private(set) var backups = [PackDrive.File]()
    @Published private(set) var inbox = [PackDrive.File]()
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published var name = String((Host.current().localizedName ?? "我的 Mac").prefix(40))
    private var login: GoogleBrowserLogin?
    private var expiry: Task<Void, Never>?

    func configure() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 <= 32768 else {
                throw GoogleConnectionError.configuration
            }
            let data = try Data(contentsOf: url)
            let client = try GoogleDesktopClient.read(data)
            let config = try JSONEncoder().encode(["installed": client])
            try GoogleDeviceVault.insert(config, account: "desktop-client", replace: true)
            message = "已配置桌面客户端，可以使用 Google 登录。"
        } catch { message = "无法保存配置，请核对桌面 OAuth JSON 和本机钥匙串。" }
    }

    func connect() async {
        guard !busy else { return }
        busy = true
        defer { busy = false; login = nil }
        message = ""
        do {
            let client: GoogleDesktopClient
            if let data = try GoogleDeviceVault.read("desktop-client") {
                client = try GoogleDesktopClient.read(data)
            } else if let url = Bundle.main.url(forResource: "PackGoogleDesktop", withExtension: "json") {
                client = try GoogleDesktopClient.read(Data(contentsOf: url))
            } else { throw GoogleConnectionError.configuration }
            let flow = GoogleBrowserLogin()
            login = flow
            let user = try await flow.login(client)
            guard login === flow else { return }
            let service = PackDrive(identity: user, cipher: try GoogleRoomCipher.current(subject: user.subject))
            drive = service
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0, user.expires.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                self?.disconnect()
                self?.message = "Google 会话已到期，请重新登录。"
            }
            try await reload(service)
        } catch {
            message = (error as? GoogleConnectionError)?.localizedDescription ?? "登录或设备登记未完成，请检查 Google 配置和网络。"
        }
    }

    func refresh() async {
        guard let drive, !busy else { return }
        busy = true
        defer { busy = false }
        do { try await reload(drive) }
        catch { message = "设备列表更新失败，请核对登录和 Drive 授权。" }
    }

    private func reload(_ service: PackDrive) async throws {
        let files = try await service.list()
        let me = PackMac(name: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)),
                         key: service.cipher.publicKey)
        guard drive?.identity.token == service.identity.token, !me.name.isEmpty else {
            throw GoogleConnectionError.unavailable
        }
        var seen = Set<String>()
        let all = files.compactMap(\.device).filter { seen.insert($0.id).inserted }
        if let registered = all.first(where: { $0.id == me.id }) {
            name = registered.name
        } else {
            try await service.register(name: me.name)
        }
        guard drive?.identity.token == service.identity.token else { return }
        histories = files.filter { $0.appProperties?["kind"] == "journal-v2" }
        backups = files.filter { $0.appProperties?["kind"] == "workspace-v1" }
        devices = all.filter { $0.id != me.id }
        var names = Set<String>()
        inbox = files.filter {
            $0.appProperties?["kind"] == "transfer-v1" && $0.appProperties?["receiver"] == me.id
                && names.insert($0.name).inserted
                && !PackPreferences.current.bool(forKey: "received." + me.id + "." + $0.name)
        }
        message = ""
    }

    func received(_ id: String) {
        guard let drive else { return }
        let key = PackMac(name: "", key: drive.cipher.publicKey).id
        PackPreferences.current.set(true, forKey: "received." + key + ".pack-" + id)
        inbox.removeAll { $0.name == "pack-" + id }
    }

    func disconnect() {
        login?.finish(nil)
        login = nil
        expiry?.cancel()
        expiry = nil
        history.stop()
        histories = []
        drive = nil
        devices = []
        backups = []
        inbox = []
        message = ""
    }
}

@MainActor
struct GoogleAccountPanel: View {
    @ObservedObject private var account = PackGoogleAccount.shared

    var body: some View {
        GroupBox("Pack 账号与设备") {
            VStack(alignment: .leading, spacing: 8) {
                if let drive = account.drive {
                    Text(drive.identity.email + " · " + account.name)
                    Text("其他 Mac \(account.devices.count) 台 · 待接手 \(account.inbox.count) 批")
                    HStack {
                        Button("刷新设备和任务") { Task { await account.refresh() } }
                        Button("退出 Google 登录") { account.disconnect() }
                    }.disabled(account.busy)
                } else {
                    TextField("这台 Mac 的显示名称", text: $account.name).disabled(account.busy)
                    Text("登录后在 Google Drive 应用专用空间登记设备名称和公钥。仅在你确认交接、保存备份或开启本次会话的增量备份后上传工作内容。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        if account.busy {
                            ProgressView().controlSize(.small)
                            Button("取消登录") { account.disconnect() }
                        } else {
                            Button("使用 Google 登录") { Task { await account.connect() } }
                                .disabled(account.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("配置桌面客户端…") { account.configure() }
                        }
                    }
                }
                if !account.message.isEmpty { Text(account.message).foregroundStyle(.orange).font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
    }
}

@MainActor
struct GoogleRoomView: View {
    @ObservedObject var state: AppState
    let roomID: Int
    let receive: (RoomTransfer, String) -> Void
    @ObservedObject private var account = PackGoogleAccount.shared
    @Environment(\.dismiss) private var dismiss
    @State private var taskID = 0
    @State private var recipient = ""
    @State private var preview: GoogleRoomReceipt?
    @State private var incoming: RoomTransfer?
    @State private var message = ""
    @State private var busy = false

    private var target: PackMac? { account.devices.first { $0.id == recipient } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("跨 Mac 交接").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.disabled(busy)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    GoogleAccountPanel().disabled(busy)
                    if let drive = account.drive {
                        if let incoming {
                            details(incoming)
                            Button("带入当前群，重新选择执行账号") {
                                receive(incoming, drive.identity.subject)
                                dismiss()
                            }
                            Button("返回") { self.incoming = nil }
                        } else if let preview, let target {
                            Text("接收设备 · " + target.label).font(.headline)
                            details(preview.snapshot)
                            Text(preview.moved ? "原批次已移交。可重新上传至同一设备。" :
                                "确认后将停止原批次未完成的分工，再向指定 Mac 上传加密资料。若上传中断，可选择原卡和同一设备补发。")
                            Button(preview.moved ? "重新上传" : "停止原批次并交接") {
                                perform {
                                    let sealed = try drive.cipher.seal(preview.snapshot, to: target)
                                    let receipt = try await state.moveTeam(room: roomID, task: taskID,
                                        recipient: target.id, confirm: preview.digest)
                                    guard receipt.moved, receipt.digest == preview.digest else { throw GoogleConnectionError.invalid }
                                    self.preview = receipt
                                    try await drive.send(receipt.snapshot, to: target, sealed: sealed)
                                    self.preview = nil
                                    message = "已上传。请在接收 Mac 刷新待接手任务。"
                                    await state.refresh()
                                }
                            }.buttonStyle(.borderedProminent)
                            Button("返回") { self.preview = nil }
                        } else {
                            Text("待接手").font(.headline)
                            if account.inbox.isEmpty { Text("暂无发给这台 Mac 的任务。").foregroundStyle(.secondary) }
                            ForEach(account.inbox) { file in
                                Button("预览交接 · " + (file.createdTime ?? file.name)) {
                                    perform { incoming = try await drive.receive(file) }
                                }
                            }
                            Divider()
                            Text("交给另一台 Mac").font(.headline)
                            if account.devices.isEmpty {
                                Text("先在另一台 Mac 登录同一 Google 账号，再刷新设备列表。")
                            } else {
                                Picker("接收设备", selection: $recipient) {
                                    Text("选择 Mac").tag("")
                                    ForEach(account.devices) { Text($0.label).tag($0.id) }
                                }
                                Picker("原群任务", selection: $taskID) {
                                    Text("选择本批任意任务卡").tag(0)
                                    ForEach(state.tasks.filter { !$0.isCollaborationTask }) { task in
                                        Text("#\(task.id) · \(task.title)").tag(task.id)
                                    }
                                }
                                Button("预览整批交接") {
                                    perform {
                                        preview = try await state.moveTeam(room: roomID, task: taskID, recipient: recipient)
                                    }
                                }.disabled(target == nil || taskID <= 0)
                            }
                        }
                    }
                }.disabled(busy)
            }
            if busy { ProgressView().controlSize(.small) }
            if !message.isEmpty { Text(message).textSelection(.enabled) }
        }
        .frame(width: 540, height: 480).padding(20)
        .interactiveDismissDisabled(busy)
        .onChange(of: account.drive?.identity.subject) { _, _ in
            preview = nil
            incoming = nil
            recipient = ""
            message = ""
        }
    }

    private func details(_ batch: RoomTransfer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(batch.title).font(.headline)
            Text(batch.brief)
            Text(batch.memory).font(.callout).foregroundStyle(.secondary)
            ForEach(batch.items, id: \.source) { item in
                Text("#\(item.source) · \(item.work)").bold()
                if !item.checkpoint.isEmpty { Text(item.checkpoint) }
            }
        }.textSelection(.enabled)
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        message = ""
        let token = account.drive?.identity.token
        Task {
            defer {
                busy = false
                if token != account.drive?.identity.token { incoming = nil; preview = nil }
            }
            do { try await action() }
            catch HubError.toolError(let detail) { message = detail }
            catch {
                message = (error as? GoogleConnectionError)?.localizedDescription
                    ?? "操作回执未确认。请用同一设备和原任务卡重新检查。"
            }
        }
    }
}
