import AppKit
import SwiftUI
import PackCore

/// Both full-restore entry points stage the same local handoff. The launcher
/// still checks the actual database and files, sanitizes imported work and
/// keeps the original directory on an atomic switch; the App only knows about
/// live or unsent work that would be lost by quitting.
@MainActor
enum WorkspaceRecovery {
    static func requireIdentity(_ expected: GoogleIdentity, current: GoogleIdentity?,
                                session: PackTrialLaunch.Session, active: PackTrialLaunch.Session?) throws {
        guard active == session, expected.matchesSession(current) else { throw WorkspaceIssue.unavailable }
    }

    static func hasPendingWork(_ state: AppState) -> Bool {
        state.hasCharacterDrafts || state.characterModeActive ||
            state.sendingMessage != nil || state.sendingRoom != nil || state.inlineTaskSending ||
            state.attachmentPostReview != nil || !state.replyByRoom.isEmpty ||
            state.attachmentsByRoom.values.contains { !$0.isEmpty } ||
            state.failedMessagesByRoom.values.contains { !$0.isEmpty } ||
            state.roomSaving || state.editingMessageId != nil ||
            !state.questionSending.isEmpty || state.questionInputs.values.contains { !$0.isEmpty } ||
            (state.showCreateTask && (!state.newTitle.isEmpty || !state.newBody.isEmpty))
    }

    static func isOccupied(_ state: AppState, session: PackTrialLaunch.Session) -> Bool {
        hasPendingWork(state) || !state.draftMessage.isEmpty ||
            state.roomDrafts.values.contains { !$0.isEmpty } ||
            state.currentRoom != "pack-main" || state.rooms.contains { $0.name != "pack-main" } ||
            ["Agents/LargeMediaBackup", ".pack-restore-request", ".pack-restore-receipt"].contains { name in
                FileManager.default.fileExists(atPath: session.workspace.appendingPathComponent(name).path)
            }
    }

    static func stageManual(_ data: Data, state: AppState, session: PackTrialLaunch.Session,
                            expected: GoogleIdentity, current: GoogleIdentity?,
                            active: PackTrialLaunch.Session?) throws {
        try requireIdentity(expected, current: current, session: session, active: active)
        try stage(data, state: state, session: session)
    }

    struct Authorization {
        fileprivate let identity: GoogleIdentity
        fileprivate let validUntil: Date
        fileprivate let workspace: PackTrialLaunch.Session
    }

    static func authorize(_ expected: GoogleIdentity, current: @MainActor () -> GoogleIdentity?,
                          session: PackTrialLaunch.Session, active: @MainActor () -> PackTrialLaunch.Session?,
                          access: @MainActor () async throws -> GoogleIdentity) async throws -> Authorization {
        try requireIdentity(expected, current: current(), session: session, active: active())
        let credential = try await access()
        guard GoogleOAuth.validToken(credential.token) else { throw WorkspaceIssue.unavailable }
        let authorization = Authorization(identity: credential.accountLabel, validUntil: credential.expires,
                                          workspace: session)
        try validate(authorization, expected: expected, current: current(), session: session, active: active())
        return authorization
    }

    static func validate(_ authorization: Authorization, expected: GoogleIdentity, current: GoogleIdentity?,
                         session: PackTrialLaunch.Session, active: PackTrialLaunch.Session?,
                         now: Date = Date()) throws {
        try Task.checkCancellation()
        try requireIdentity(expected, current: current, session: session, active: active)
        guard authorization.workspace == session,
              expected.matchesSession(authorization.identity),
              authorization.validUntil > now else { throw WorkspaceIssue.unavailable }
    }

    static func confirmManual(_ data: Data, state: AppState, session: PackTrialLaunch.Session,
                               expected: GoogleIdentity,
                               current: @MainActor () -> GoogleIdentity?,
                               active: @MainActor () -> PackTrialLaunch.Session?,
                               stillReady: @MainActor () -> Bool,
                               authorize: @MainActor () async throws -> GoogleIdentity) async throws {
        try requireIdentity(expected, current: current(), session: session, active: active())
        guard stillReady(), !isOccupied(state, session: session) else { throw WorkspaceIssue.occupied }
        let receipt = try await self.authorize(expected, current: current, session: session, active: active, access: authorize)
        // Nothing may suspend between this recheck and writing the staged request.
        guard stillReady() else { throw WorkspaceIssue.unavailable }
        try validate(receipt, expected: expected, current: current(), session: session, active: active())
        try stage(data, state: state, session: session)
    }

    static func stage(_ data: Data, state: AppState, session: PackTrialLaunch.Session) throws {
        guard state.mediaTrialSession == session else { throw WorkspaceIssue.unavailable }
        guard !isOccupied(state, session: session) else { throw WorkspaceIssue.occupied }
        try WorkspaceArchive.stage(data, in: session.workspace)
    }
}

@MainActor
struct WorkspacePanel: View {
    @ObservedObject var state: AppState
    let session: PackTrialLaunch.Session
    @ObservedObject private var account = PackGoogleAccount.shared
    @State private var choice = ""
    @State private var operation: Task<Void, Never>?
    @State private var notice = ""
    @State private var preview: Preview?
    @State private var confirmSave = false
    @State private var confirmRestore = false
    @State private var stagedMediaReview: WorkspaceMediaStageReview.Report?

    private struct Preview {
        let identity: GoogleIdentity
        let file: String
        let contents: Data
        let summary: String
    }

    private func checkInterruptedMedia() {
        guard session == PackTrialLaunch.current.session,
              let workspace = WorkspaceMediaBackupController.trialID(session.id) else {
            stagedMediaReview = nil
            return
        }
        let scratch = session.workspace.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true)
        stagedMediaReview = WorkspaceMediaStageReview(workspace: workspace, trial: session.workspace,
                                                       scratch: scratch).scan()
    }

    private var backups: [PackDrive.File] { account.backups }
    private var selected: PackDrive.File? { backups.first { $0.id == choice } ?? backups.first }
    private var occupied: Bool {
        WorkspaceRecovery.isOccupied(state, session: session)
    }

    private func label(_ file: PackDrive.File) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let value = file.createdTime ?? ""
        let date = formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
        let timestamp = date?.formatted(date: .abbreviated, time: .standard) ?? value
        return timestamp + " · " + String(file.name.suffix(6))
    }

    var body: some View {
        GroupBox("工作空间备份与恢复") {
            VStack(alignment: .leading, spacing: 8) {
                Text("保留群聊与附件、项目任务和结果、技能、插件版本引用及 Pack 记忆。手动备份按次保存，自动增量备份需单独开启。")
                Text("备份和解密密钥分开保存在同一 Google 账号的 Drive 应用空间。可访问该空间的人能读取内容。请勿在消息、草稿或附件里放密钥。")
                    .font(.caption).foregroundStyle(.secondary)
                HubPresencePanel(state: state, session: session)
                Divider()
                DisclosureGroup("中断的本机素材恢复（只读）") {
                    if let review = stagedMediaReview {
                        if review.waiting > 0 {
                            Text("本机有 \(review.waiting) 次素材暂存待核对。未当作恢复成功，不会自动导出、续传或清理。")
                        } else if !review.uncertain {
                            Text("未发现可归属的中断暂存。无本机票据的旧暂存不在检查范围。")
                        }
                        if review.uncertain {
                            Text("有记录无法核对。未读取素材内容，也没有据此确认恢复。")
                        }
                    }
                    Button("重新核对本机暂存") { checkInterruptedMedia() }
                }.font(.caption)
                Divider()
                if let drive = account.drive {
                    WorkspaceHistoryPanel(state: state, session: session, coordinator: account.history,
                                          drive: drive, spaces: account.histories, occupied: occupied)
                        .disabled(account.busy || operation != nil)
                    Divider()
                    WorkspaceMediaBackupPanel(session: session, drive: drive)
                        .id(drive.identity.epoch)
                        .disabled(account.busy || operation != nil || account.history.busy)
                    Divider()
                    HStack {
                        Button("保存工作空间到 Google…") { confirmSave = true }
                        Text("可用备份 \(backups.count) 份").foregroundStyle(.secondary)
                    }.disabled(operation != nil || account.busy)
                    if let file = selected {
                        Picker("备份时间", selection: Binding(get: { selected?.id ?? "" }, set: {
                            choice = $0
                            preview = nil
                            notice = ""
                        })) {
                            ForEach(backups) { item in Text(label(item)).tag(item.id) }
                        }.disabled(operation != nil)
                        if let preview, preview.file == file.id, preview.identity.matchesSession(drive.identity) {
                            Text(preview.summary).font(.callout)
                            Button("恢复到空白工作区并重新打开 Pack…") { confirmRestore = true }
                                .disabled(occupied || operation != nil || account.busy)
                        } else {
                            Button("下载并检查备份") { download(file, drive) }
                                .disabled(operation != nil || account.busy)
                        }
                        if occupied {
                            Text("本机有工作内容或未完成操作。请先处理未发内容，或在新解压的空白试用工作区中恢复。").font(.caption)
                        }
                    }
                } else {
                    Text("用同一 Google 账号登录后会列出已保存的备份，无需旧 Mac 在线。").foregroundStyle(.secondary)
                }
                if operation != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Button("取消") { operation?.cancel() }
                    }
                }
                if !notice.isEmpty { Text(notice).font(.callout).textSelection(.enabled) }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(6)
        }
        .onAppear { showReceipt(); checkInterruptedMedia() }
        .onChange(of: account.drive?.identity.epoch) { _, _ in
            operation?.cancel()
            preview = nil
            choice = ""
            notice = ""
            confirmSave = false
            confirmRestore = false
        }
        .onDisappear { operation?.cancel(); preview = nil }
        .confirmationDialog("保存工作空间到 \(account.drive?.identity.email ?? "")？", isPresented: $confirmSave) {
            Button("确认保存") { if let drive = account.drive { save(drive) } }
        } message: {
            Text("将上传个人内容，包括历史消息、记忆和结果。请等运行中的任务结束或暂停后保存。上限 64 MiB，旧版本保留。不会读取钥匙串或登录 Cookie。")
        }
        .confirmationDialog("从 \(account.drive?.identity.email ?? "") 恢复并退出？", isPresented: $confirmRestore) {
            Button("确认恢复并重启") { restore() }
        } message: {
            Text("启动器将在 Pack 退出后检查目标是否空白，验证通过才会切换。待办任务不会自动执行。AI 账号、API Key 和私有插件仓库需要重新授权。")
        }
    }

    private func showReceipt() {
        let error = session.workspace.appendingPathComponent(".pack-restore-error")
        if let value = try? String(contentsOf: error, encoding: .utf8) {
            notice = value == "occupied" ? "恢复已取消，目标已有内容。原工作区已保留。" : "校验未通过，原工作区已保留。请尝试其他备份。"
        } else if PackPreferences.current.string(forKey: "workspace.applied") != nil {
            notice = "工作空间已恢复。请检查任务进度，重新连接 AI 账号和私有扩展仓库。"
        }
    }

    private func perform(_ drive: PackDrive, action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil, drive.identity.matchesSession(account.drive?.identity) else { return }
        preview = nil
        operation = Task {
            defer { operation = nil }
            do { try await action() }
            catch {
                guard drive.identity.matchesSession(account.drive?.identity) else { return }
                if Task.isCancelled { notice = "操作已停止，请刷新备份列表核对。" }
                else if let issue = error as? WorkspaceIssue { notice = issue.localizedDescription }
                else if let issue = error as? GoogleConnectionError { notice = issue.localizedDescription }
                else { notice = "操作未完成。请检查网络、内置 Hub、附件、可用空间及备份大小，再重试。" }
            }
        }
    }

    private func save(_ drive: PackDrive) {
        perform(drive) {
            notice = "正在检查工作区和附件…"
            let contents = try await state.exportWorkspace(session)
            guard let end = contents.firstIndex(of: 10) else { throw WorkspaceIssue.invalid }
            let header = try JSONDecoder().decode(WorkspaceHeader.self, from: contents.prefix(upTo: end))
            try Task.checkCancellation()
            notice = "正在加密并保存到 Google Drive…"
            try await drive.saveWorkspace(contents, id: header.id)
            try Task.checkCancellation()
            guard drive.identity.matchesSession(account.drive?.identity) else { return }
            await account.refresh()
            guard drive.identity.matchesSession(account.drive?.identity) else { return }
            choice = backups.first { $0.name == "workspace-" + header.id }?.id ?? ""
            notice = choice.isEmpty ? "已提交备份，请刷新列表核对。" : "工作空间已保存。请在新 Mac 登录同一账号并检查备份。"
        }
    }

    private func download(_ file: PackDrive.File, _ drive: PackDrive) {
        perform(drive) {
            notice = "正在下载和校验备份…"
            let (contents, summary) = try await drive.loadWorkspace(file)
            try Task.checkCancellation()
            try WorkspaceRecovery.requireIdentity(drive.identity, current: account.drive?.identity,
                                                  session: session, active: PackTrialLaunch.current.session)
            guard file.id == selected?.id else { return }
            preview = Preview(identity: drive.identity, file: file.id, contents: contents, summary: summary)
            notice = "已通过解密和完整性检查。恢复前还会检查数据库和文件。"
        }
    }

    private func restore() {
        guard let preview, let drive = account.drive, preview.file == selected?.id, operation == nil,
              !account.busy, !account.history.busy else { return }
        perform(drive) {
            notice = "正在核对登录和空白工作区…"
            try await WorkspaceRecovery.confirmManual(preview.contents, state: state, session: session,
                expected: preview.identity, current: { account.drive?.identity },
                active: { PackTrialLaunch.current.session },
                stillReady: { preview.file == selected?.id && !account.busy && !account.history.busy },
                authorize: { try await drive.renewal.access() })
            account.history.stop()
            notice = "已准备好恢复。请退出 Pack，让启动器重新打开工作区。"
            NSApplication.shared.terminate(nil)
        }
    }
}
