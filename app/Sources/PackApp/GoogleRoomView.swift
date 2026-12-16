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
    @Published var name = "Pack Mac " + String(UUID().uuidString.prefix(6))
    @Published private(set) var registration: GoogleHandoffDirectory.State = .unknown
    @Published private(set) var directoryStatus = GoogleHandoffCatalogStatus()
    private let handoff = GoogleHandoffDirectory()
    @Published var rememberLogin = false
    let loginPersistence = GoogleLoginPersistencePreflight.current
    private var login: GoogleBrowserLogin?
    private var expiry: Task<Void, Never>?
    private var renewal: GoogleLoginRenewal?
    private var operation = UUID()
    private var attemptedRestore = false

    var isRemembered: Bool { GoogleLoginVault.current.enabled }
    var cleanupPending: Bool { GoogleLoginVault.current.cleanupPending }

    private func desktopClient() throws -> GoogleDesktopClient {
        if let data = try GoogleDeviceVault.read("desktop-client") {
            return try GoogleDesktopClient.read(data)
        }
        guard let url = Bundle.main.url(forResource: "PackGoogleDesktop", withExtension: "json")
        else { throw GoogleConnectionError.configuration }
        return try GoogleDesktopClient.read(Data(contentsOf: url))
    }

    func configure() {
        guard drive == nil, !busy else { return }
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
            try GoogleLoginVault.current.forget()
            rememberLogin = false
            try GoogleDeviceVault.insert(config, account: "desktop-client", replace: true)
            message = "已配置桌面客户端，可以使用 Google 登录。"
        } catch { message = "无法保存配置，请核对桌面 OAuth JSON 和本机钥匙串。" }
    }

    func connect() async {
        guard !busy, drive == nil else { return }
        let selected = loginPersistence.requestOfflineConsent(userOptedIn: rememberLogin)
        if !selected { rememberLogin = false }
        let id = UUID()
        operation = id
        attemptedRestore = true
        busy = true
        defer { if operation == id { busy = false; login = nil } }
        message = ""
        do {
            // An explicit new login invalidates the previous local grant;
            // the renewal will only adopt the chosen, verified subject.
            try GoogleLoginVault.current.forget()
            let client = try desktopClient()
            let flow = GoogleBrowserLogin()
            login = flow
            let grant = try await flow.login(client, remember: selected)
            guard operation == id, login === flow else { return }
            let cipher = try GoogleRoomCipher.current(subject: grant.identity.subject)
            var remembered: GoogleRememberedGrant? = nil
            var persistenceWarning = ""
            if selected, let token = grant.refreshToken {
                let record = GoogleRememberedGrant(clientID: client.client_id,
                                                    subject: grant.identity.subject, token: token)
                do {
                    try GoogleLoginVault.current.remember(record)
                    remembered = record
                } catch {
                    persistenceWarning = "本机钥匙串未能保存续签授权；只在本次会话登录。"
                }
            } else if selected {
                persistenceWarning = "本次未获可续签授权；只在本次会话登录。"
            }
            let broker = broker(client: client, subject: grant.identity.subject, id: id,
                                identity: grant.identity, remembered: remembered)
            renewal = broker
            let identity = grant.identity.withEpoch(id)
            let service = PackDrive(identity: identity, cipher: cipher, renewal: broker)
            drive = service
            if remembered == nil {
                expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(max(0, identity.expires.timeIntervalSinceNow))) }
                    catch { return }
                    self?.endRenewal(id, reason: .expired)
                }
            }
            try await reload(service)
            if !persistenceWarning.isEmpty { message = persistenceWarning }
        } catch {
            guard operation == id else { return }
            message = (error as? GoogleConnectionError)?.localizedDescription
                ?? "登录或设备列表读取未完成，请检查 Google 配置和网络。"
        }
    }

    func restoreRemembered(retry: Bool = false) async {
        guard loginPersistence.allowsSelection, (retry || !attemptedRestore),
              !busy, drive == nil, GoogleLoginVault.current.enabled else { return }
        attemptedRestore = true
        busy = true
        let id = UUID()
        operation = id
        defer { if operation == id { busy = false } }
        do {
            let client = try desktopClient()
            guard let remembered = try GoogleLoginVault.current.restore(clientID: client.client_id) else { return }
            let cipher = try GoogleRoomCipher.current(subject: remembered.subject)
            let broker = broker(client: client, subject: remembered.subject, id: id,
                                identity: nil, remembered: remembered)
            renewal = broker
            let identity = try await broker.access()
            guard operation == id else { return }
            let service = PackDrive(identity: identity, cipher: cipher, renewal: broker)
            drive = service
            // No device registration or automatic backup on restoring login.
            try await reload(service)
        } catch {
            guard operation == id else { return }
            if drive == nil { renewal?.stop(); renewal = nil }
            message = (error as? GoogleConnectionError)?.localizedDescription
                ?? "未能恢复本机登录。可检查网络并重试，不会自动重新授权或开启备份。"
        }
    }

    private func broker(client: GoogleDesktopClient, subject: String, id: UUID,
                        identity: GoogleIdentity?, remembered: GoogleRememberedGrant?) -> GoogleLoginRenewal {
        GoogleLoginRenewal(clientID: client.client_id, subject: subject, epoch: id,
                           identity: identity, remembered: remembered,
                           exchange: { token in try await GoogleOAuth.refresh(client: client, token: token) },
                           save: { try GoogleLoginVault.current.remember($0) },
                           invalidated: { [weak self] id, reason in self?.endRenewal(id, reason: reason) })
    }

    private func endRenewal(_ epoch: UUID, reason: GoogleConnectionError) {
        guard operation == epoch else { return }
        disconnect()
        let cleanup = message
        message = reason.localizedDescription
        if !cleanup.isEmpty { message += " " + cleanup }
    }

    func refresh() async {
        guard let drive, !busy else { return }
        let id = operation
        busy = true
        defer { if operation == id { busy = false } }
        do { try await reload(drive) }
        catch { if operation == id { message = "设备列表更新失败，请核对登录和 Drive 授权。" } }
    }

    func handoffDirectoryReview() -> GoogleHandoffCatalogStatus.Review {
        directoryStatus.review(epoch: drive?.identity.epoch, now: ContinuousClock().now)
    }

    func readyRecipient(_ id: String, in identity: GoogleIdentity) -> PackMac? {
        guard !busy, identity.matchesSession(drive?.identity) else { return nil }
        return handoffDirectoryReview().recipient(id: id, in: devices)
    }

    func prepareHandoff() -> GoogleHandoffDirectory.Offer? {
        guard !busy, let drive, handoffDirectoryReview().canSelectListedDevice else { return nil }
        return handoff.prepare(drive, alias: name)
    }

    func registerHandoff(_ offer: GoogleHandoffDirectory.Offer) async {
        guard !busy, let service = drive, offer.account.matchesSession(service.identity),
              name == offer.alias, handoffDirectoryReview().canSelectListedDevice else { return }
        let id = operation
        let check = directoryStatus.begin(epoch: service.identity.epoch)
        busy = true
        defer { if operation == id { busy = false } }
        do {
            let files = try await handoff.register(offer, service: service) {
                self.operation == id && self.name == offer.alias && service.identity.matchesSession(self.drive?.identity)
            }
            guard operation == id else { return }
            try accept(files, service: service, check: check)
        } catch {
            directoryStatus.reject(check)
            guard operation == id else { return }
            registration = .unknown
            message = "本次登记结果未确认。请先刷新设备列表，不会自动重发。"
        }
    }

    private func reload(_ service: PackDrive) async throws {
        let check = directoryStatus.begin(epoch: service.identity.epoch)
        registration = .unknown
        do {
            let files = try await handoff.list(service) { service.identity.matchesSession(self.drive?.identity) }
            try accept(files, service: service, check: check)
        } catch {
            directoryStatus.reject(check)
            throw error
        }
    }

    private func accept(_ files: [PackDrive.File], service: PackDrive,
                        check: GoogleHandoffCatalogStatus.Request) throws {
        guard service.identity.matchesSession(drive?.identity) else { throw GoogleConnectionError.unavailable }
        let me = PackMac(name: "", key: service.cipher.publicKey)
        var seen = Set<String>()
        let all = files.compactMap(\.device).filter { seen.insert($0.id).inserted }
        let peers = all.filter { $0.id != me.id }
        guard directoryStatus.accepted(check, count: peers.count, at: Date(),
                                       tick: ContinuousClock().now)
        else { throw GoogleConnectionError.unavailable }
        registration = handoff.state
        histories = files.filter { $0.appProperties?["kind"] == "journal-v2" }
        backups = files.filter { $0.appProperties?["kind"] == "workspace-v1" }
        devices = peers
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
        operation = UUID()
        attemptedRestore = true
        login?.finish(nil)
        login = nil
        renewal?.stop()
        renewal = nil
        busy = false
        rememberLogin = false
        expiry?.cancel()
        expiry = nil
        history.stop()
        handoff.clear()
        directoryStatus.clear()
        registration = .unknown
        name = "Pack Mac " + String(UUID().uuidString.prefix(6))
        histories = []
        drive = nil
        devices = []
        backups = []
        inbox = []
        do { try GoogleLoginVault.current.forget(); message = "" }
        catch { message = "已停止使用本机登录，但钥匙串未能清理。解锁后请重试清除；未向 Google 撤权。" }
    }
}

@MainActor
struct GoogleAccountPanel: View {
    @ObservedObject private var account = PackGoogleAccount.shared
    @State private var offer: GoogleHandoffDirectory.Offer?

    var body: some View {
        GroupBox("Pack 账号与设备") {
            VStack(alignment: .leading, spacing: 8) {
                if let drive = account.drive {
                    Text(verbatim: drive.identity.email)
                    TimelineView(.periodic(from: .now, by: 10)) { _ in
                        let directory = account.handoffDirectoryReview()
                        Text(verbatim: directory.title)
                        if let evidence = directory.evidence {
                            Text(verbatim: evidence).font(.caption).foregroundStyle(.secondary)
                        }
                        if directory.canSelectListedDevice {
                            switch account.registration {
                            case .listed(let alias):
                                Text(verbatim: "本机在名录中 · " + alias)
                            case .absent:
                                HStack {
                                    TextField("交接别名", text: $account.name)
                                    Button("登记这台 Mac…") { offer = account.prepareHandoff() }
                                        .disabled(!GoogleHandoffDirectory.validAlias(account.name))
                                }.disabled(account.busy)
                                Text("本次未列出本机，不等于已撤销。别名用 1–32 个字母、汉字、数字、空格、短横或下划线。勿填隐私信息。")
                                    .font(.caption)
                            case .unknown:
                                Text("本机登记待核对。").font(.caption)
                            }
                            Text("待接手 \(account.inbox.count) 批")
                        } else {
                            Text("本机登记及其他 Mac 未重新核对。刷新前不提供接收方选择。").font(.caption)
                        }
                    }
                    Text(verbatim: GoogleHandoffCatalogStatus.Review.limits)
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("刷新设备和任务") { Task { await account.refresh() } }
                            .disabled(account.busy)
                        Button("退出本机登录") { account.disconnect() }
                    }
                    Text("本机退出会停止备份并清除本机登录，不撤销 Google 授权或删除云端数据。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("登录和刷新只读取交接名录，不自动登记。仅在你确认交接、保存备份或开启本次会话的增量备份后上传工作内容。")
                        .font(.caption).foregroundStyle(.secondary)
                    if account.loginPersistence.allowsSelection {
                        Toggle("在这台 Mac 保持 Google 登录", isOn: $account.rememberLogin).disabled(account.busy)
                    }
                    Text(verbatim: account.loginPersistence.detail)
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        if account.busy {
                            ProgressView().controlSize(.small)
                            Button("取消登录") { account.disconnect() }
                        } else {
                            Button(account.loginPersistence.allowsSelection ? "使用 Google 登录" : "仅本次会话登录") {
                                Task { await account.connect() }
                            }
                            if account.loginPersistence.allowsSelection, account.isRemembered {
                                Button("重试本机登录") { Task { await account.restoreRemembered(retry: true) } }
                            }
                            if account.isRemembered || account.cleanupPending {
                                Button("清除本机登录") { account.disconnect() }
                            }
                            Button("配置桌面客户端…") { account.configure() }
                        }
                    }
                }
                if !account.message.isEmpty { Text(account.message).foregroundStyle(.orange).font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
        .confirmationDialog("登记这台 Mac 以接收交接？", isPresented: Binding(
            get: { offer != nil }, set: { if !$0 { offer = nil } }
        ), presenting: offer) { selected in
            Button("确认登记") { Task { await account.registerHandoff(selected) } }
        } message: { selected in
            Text(verbatim: "向 \(selected.account.email) 的 Drive 应用空间发布别名「\(selected.alias)」及交接公钥。同一账号的设备可看到此登记。不会开启自动备份。")
        }
        .onChange(of: account.drive?.identity.epoch) { _, _ in offer = nil }
        .task { await account.restoreRemembered() }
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
    @State private var preview: GoogleRoomHandoffWitness?
    @State private var incoming: RoomTransfer?
    @State private var message = ""
    @State private var busy = false

    private var target: PackMac? { account.devices.first { $0.id == recipient } }

    private func requireCurrentRecipient(_ id: String, drive: PackDrive) throws -> PackMac {
        guard let current = account.readyRecipient(id, in: drive.identity) else {
            if let preview, preview.phase != .reviewed {
                message = preview.status
            } else {
                message = "接收方登记未重新核对。请刷新交接名录并重新选择；本次未启动上传。"
            }
            throw GoogleConnectionError.unavailable
        }
        return current
    }

    private func scope(drive: PackDrive, task: Int, recipient: String) throws -> GoogleRoomHandoffWitness.Binding {
        guard state.connected, drive.identity.matchesSession(account.drive?.identity),
              let active = account.drive, active.renewal === drive.renewal
        else { throw GoogleConnectionError.unavailable }
        return .init(loginEpoch: drive.identity.epoch, senderPublicKey: drive.cipher.publicKey,
                     endpoint: state.agentBindingHubURL, scope: state.collaborationScope,
                     room: roomID, task: task, recipient: recipient)
    }

    private func confirmHandoff(_ reviewed: GoogleRoomHandoffWitness, peer: PackMac, drive: PackDrive) async throws {
        var witness = reviewed
        let chosen = try requireCurrentRecipient(peer.id, drive: drive)
        guard chosen == peer else { throw GoogleConnectionError.unavailable }
        let current = try scope(drive: drive, task: witness.binding.task, recipient: peer.id)
        let sealed = try drive.cipher.seal(witness.receipt.snapshot, to: peer)
        let authority = try witness.beginStop(current: current)
        self.preview = witness

        let stopped = try await state.moveTeam(room: roomID, task: current.task, recipient: peer.id,
                                               confirm: witness.receipt.digest, source: authority)
        let observed = try scope(drive: drive, task: current.task, recipient: peer.id)
        try witness.confirmStop(stopped, current: observed)
        self.preview = witness
        guard witness.phase == .stoppedHere else { return }
        guard try requireCurrentRecipient(peer.id, drive: drive) == peer else { throw GoogleConnectionError.unavailable }
        try Task.checkCancellation()
        let payload = try witness.beginUpload(current: try scope(drive: drive, task: current.task, recipient: peer.id))
        self.preview = witness // mark unknown before making the one POST
        try await drive.send(payload, to: peer, sealed: sealed)
        try witness.acknowledgeUpload(current: try scope(drive: drive, task: current.task, recipient: peer.id))
        self.preview = witness
        message = witness.status
        await state.refresh()
    }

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
                    TimelineView(.periodic(from: .now, by: 10)) { _ in
                        let checked = account.handoffDirectoryReview()
                        if let drive = account.drive {
                            if let incoming {
                                details(incoming)
                                Button("带入当前群，重新选择执行账号") {
                                    guard drive.identity.matchesSession(account.drive?.identity) else { return }
                                    receive(incoming, drive.identity.subject)
                                    dismiss()
                                }
                                Button("返回") { self.incoming = nil }
                            } else if let preview {
                                if let target, target.id == preview.binding.recipient, checked.canSelectListedDevice {
                                    Text("名录中的接收设备 · " + target.label).font(.headline)
                                    Text("只核对登记，不代表接收 Mac 在线。").font(.caption).foregroundStyle(.secondary)
                                    details(preview.receipt.snapshot)
                                    Text(verbatim: preview.status)
                                    if preview.phase == .reviewed {
                                        Button("停止原批次并交接") {
                                            perform { try await confirmHandoff(preview, peer: target, drive: drive) }
                                        }.buttonStyle(.borderedProminent)
                                    }
                                } else {
                                    Text("原接收方目前未核对。名单缺失不等于确认撤销。无法发送本批。")
                                        .foregroundStyle(.orange)
                                    Text(verbatim: preview.status)
                                }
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
                                if !checked.canSelectListedDevice {
                                    Text("请先刷新交接名录。未核对的旧登记不能选择为接收方。")
                                } else if account.devices.isEmpty {
                                    Text("本次名录未列出其他 Mac，不能判断离线或撤销。可让对方核对登记，然后刷新。")
                                } else {
                                    Picker("从交接名录选择 Mac", selection: $recipient) {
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
                                            let selected = try requireCurrentRecipient(recipient, drive: drive)
                                            let current = try scope(drive: drive, task: taskID, recipient: selected.id)
                                            let receipt = try await state.moveTeam(room: roomID, task: current.task, recipient: selected.id)
                                            let after = try scope(drive: drive, task: taskID, recipient: recipient)
                                            guard current == after else { throw GoogleConnectionError.unavailable }
                                            preview = .init(binding: current, receipt: receipt)
                                        }
                                    }.disabled(target == nil || taskID <= 0)
                                }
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
        .onChange(of: account.drive?.identity.epoch) { _, _ in clearContext() }
        .onChange(of: state.collaborationScope) { _, _ in clearContext() }
        .onChange(of: state.agentBindingHubURL) { _, _ in clearContext() }
    }

    private func clearContext() {
        preview = nil
        incoming = nil
        recipient = ""
        message = ""
    }

    private func details(_ batch: RoomTransfer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("交接后不能用官方 API 继续这批分工。请先确认接收群有合适的非 API 队列成员。")
                .foregroundStyle(.orange)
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
        guard !busy else { return }
        busy = true
        message = ""
        let token = account.drive?.identity.epoch
        Task {
            defer {
                busy = false
                if token != account.drive?.identity.epoch { incoming = nil; preview = nil }
            }
            do { try await action() }
            catch HubError.toolError(let detail) {
                if let preview, preview.phase != .reviewed { message = preview.status }
                else { message = detail }
            } catch {
                if message.isEmpty, let preview, preview.phase != .reviewed { message = preview.status }
                if message.isEmpty {
                    message = (error as? GoogleConnectionError)?.localizedDescription
                        ?? "操作回执未确认。请用同一设备和原任务卡重新检查。"
                }
            }
        }
    }
}
