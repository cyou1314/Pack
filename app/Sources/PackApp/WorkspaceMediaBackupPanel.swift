import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PackCore

/// Mounted from workspace settings by the integration candidate. Never runs
/// from room polling, chat composition, automatic backup or account login.
@MainActor
struct WorkspaceMediaBackupPanel: View {
    let session: PackTrialLaunch.Session
    let drive: PackDrive

    @State private var choices: [WorkspaceMediaBackupController.Choice] = []
    @State private var pending = WorkspaceMediaBackupController.PendingWork(actions: [])
    @State private var pendingSample: WorkspaceStagingReview.PendingSample?
    @State private var backups: [WorkspaceMediaBackupController.Item] = []
    @State private var preview: WorkspaceMediaRecoveryPreview?
    @State private var restore: WorkspaceMediaRecoveryPreview?
    @State private var approve = false
    @State private var task: Task<Void, Never>?
    @State private var status = ""
    @State private var recovered: WorkspaceMediaRecoveredCatalog?

    private var controller: WorkspaceMediaBackupController? {
        guard session == PackTrialLaunch.current.session,
              let origin = WorkspaceMediaBackupController.trialID(session.id) else { return nil }
        let files = WorkspaceMediaDriveFiles(drive: drive, currentTrial: { [session] in
            session == PackTrialLaunch.current.session
        })
        return WorkspaceMediaBackupController(files: files, origin: origin,
            root: session.workspace.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true),
            trial: session.workspace, epoch: drive.identity.epoch)
    }

    var body: some View {
        DisclosureGroup("单独备份已选图片和视频（试用）") {
            if let controller {
                Text("仅手动选择。支持 JPEG、PNG、MP4，单个文件至多 256 MiB、单次至多 512 MiB。不会读取群聊、角色参考或媒体生成草稿。原文件不变，续传在此 Mac 保留一份本机副本。")
                Text("加密备份与其密钥分开存放在 \(drive.identity.email) 的 Google Drive 应用数据。恢复只核验并另存到本机暂存目录，不覆盖工作区。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("选择本机图片或视频…") { choose(controller) }
                        .disabled(task != nil || !pending.allowsNewPlan)
                    Button("查看备份与待续传…") { run(controller) { try await reload($0) } }
                    if task != nil { Button("停止") { task?.cancel() } }
                }
                WorkspaceStagingStatus(review: WorkspaceStagingReview(
                    epoch: drive.identity.epoch, destination: WorkspaceMediaBackupController.trialID(session.id),
                    busy: task != nil, pending: pendingSample, selected: preview,
                    restored: recovered?.preview, stagedPlan: recovered?.stage.plan
                ))
                if !choices.isEmpty {
                    ForEach(choices) { item in
                        Text(verbatim: item.url.lastPathComponent + " · " +
                             ByteCountFormatter.string(fromByteCount: Int64(item.length), countStyle: .file))
                    }
                    Button("核对后备份到此账号…") { approve = true }
                        .disabled(task != nil || !pending.allowsNewPlan)
                    Button("清除所选") { choices = [] }.disabled(task != nil)
                }
                if let warning = pending.warning {
                    Text(verbatim: warning)
                        .font(.caption).foregroundStyle(.secondary)
                } else if pending.verificationCount > 0 {
                    Text("有 \(pending.verificationCount) 项备份的提交结果未确认。不要重新选择上传。核对时只读取云端目录和分块，可能下载整份备份。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(pending.actions) { action in
                    Button(action.title) {
                        run(controller) { try await finish($0, id: action.id, verifyOnly: action.verifyOnly) }
                    }.disabled(task != nil || (!action.verifyOnly && !pending.allowsNewPlan))
                }
                ForEach(backups) { item in
                    Button("核对已备份文件 " + String(item.archive.uuidString.prefix(8)) + "…") {
                        run(controller) {
                            preview = nil; recovered = nil
                            preview = try await $0.inspect(item)
                        }
                    }.disabled(task != nil)
                }
                if let preview {
                    Text("已核对的备份清单").font(.headline)
                    Text("仅你明确选择备份的文件。不是群聊公开分享，也不包含私有草稿或参考图。")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(preview.assets, id: \.id) { asset in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: WorkspaceMediaRecoveryPreview.copiedName(asset))
                                Text(verbatim: WorkspaceMediaRecoveryPreview.description(asset)).font(.caption)
                            }
                            Spacer()
                            if let recovered, recovered.preview == preview {
                                Button("保存恢复副本…") {
                                    save(asset, recovered: recovered, with: controller)
                                }.disabled(task != nil)
                            }
                        }
                    }
                    if recovered?.preview != preview {
                        Button("确认恢复此备份…") { restore = preview }.disabled(task != nil)
                    }
                }
                if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            } else {
                Text("此试用工作区无法核对，未启动大文件备份。")
            }
        }
        .confirmationDialog("确认将所选文件备份到 \(drive.identity.email)？", isPresented: $approve) {
            Button("确认备份") {
                guard let controller, !choices.isEmpty, task == nil, pending.allowsNewPlan else { return }
                let approved = choices
                choices = []
                run(controller) {
                    let id = try await $0.prepare(approved)
                    try await finish($0, id: id, verifyOnly: false)
                }
            }
        } message: {
            Text("只上传上方列出的文件。中断后可从同一个备份继续。不会发送到群聊或模型服务。")
        }
        .confirmationDialog("恢复到独立本机暂存目录？", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }
        ), presenting: restore) { selection in
            Button("下载或断点续传并校验") { download(selection, resumable: true) }
            Button("从头下载，不新建续传缓存") { download(selection, resumable: false) }
        } message: { selection in
            Text("仅暂存清单中的 \(selection.assets.count) 个文件，不覆盖工作区。断点续传会额外保留一份加密分块，成功后清理。中断后请用同一账号重新核对该版本，联网校验后继续。从头下载不清除旧缓存。")
        }
        .onChange(of: drive.identity.epoch) { _, _ in clear() }
        .onDisappear { clear() }
    }

    private func download(_ selection: WorkspaceMediaRecoveryPreview, resumable: Bool) {
        guard let controller, preview == selection else { return }
        run(controller) { client in
            do {
                let result = try await client.recover(selection, resumable: resumable) { update in
                    guard !Task.isCancelled, preview == selection, session == PackTrialLaunch.current.session,
                          drive.identity.matchesSession(PackGoogleAccount.shared.drive?.identity) else { return }
                    let checked = ByteCountFormatter.string(fromByteCount: Int64(update.checkedBytes), countStyle: .file)
                    let total = ByteCountFormatter.string(fromByteCount: Int64(update.totalBytes), countStyle: .file)
                    let phase = update.checkedBytes == update.totalBytes ? "正在核对完整文件和账号" : "正在恢复"
                    status = "\(phase) · 已校验分块 \(checked) / \(total) · 复用 \(update.reused) 块，新下载 \(update.downloaded) 块"
                }
                guard !Task.isCancelled, session == PackTrialLaunch.current.session, preview == selection,
                      let active = PackGoogleAccount.shared.drive, drive.identity.matchesSession(active.identity),
                      drive.renewal === active.renewal else { return }
                recovered = result
                status = "文件已验证并暂存。可单独保存每个副本，工作区未被覆盖。"
            } catch WorkspaceIssue.unavailable {
                guard preview == selection else { return }
                status = "恢复已暂停。请核对当前账号、工作区和下载权限，未交付新副本。"
            } catch {
                guard preview == selection else { return }
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    status = resumable
                        ? "恢复已停止，未交付新副本。再次核对该版本后，可尝试复用已校验分块。"
                        : "恢复已停止，未交付新副本。"
                } else {
                    status = "恢复未完成，未覆盖工作区。请检查账号、网络和磁盘空间，重新核对此版本后继续。"
                }
            }
        }
    }

    private func clear() {
        task?.cancel()
        approve = false; restore = nil; choices = []; pending = .init(actions: []); backups = []
        pendingSample = nil
        preview = nil; recovered = nil; status = ""
    }

    private func choose(_ controller: WorkspaceMediaBackupController) {
        guard task == nil else { return }
        refreshPending(controller)
        guard pending.allowsNewPlan else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.jpeg, .png, .mpeg4Movie]
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        guard panel.runModal() == .OK else { return }
        do { choices = try controller.review(panel.urls); status = "" }
        catch { choices = []; status = "所选文件不可用、过大、重复或位于 Pack 工作区。没有上传。" }
    }

    private func save(_ asset: WorkspaceLargeMediaArchive.Asset, recovered: WorkspaceMediaRecoveredCatalog,
                      with controller: WorkspaceMediaBackupController) {
        guard task == nil, preview == recovered.preview else { return }
        let panel = NSOpenPanel()
        panel.message = "选择恢复副本的存放目录。不会覆盖同名文件。"
        panel.prompt = "保存副本"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let directory = panel.url else { return }
        run(controller) {
            do {
                let file = try await $0.saveCopy(asset, from: recovered, in: directory)
                status = "副本已保存：" + file.lastPathComponent
            } catch WorkspaceIssue.occupied {
                status = "该目录已有同名副本，未覆盖。请另选目录。"
            }
        }
    }

    private func finish(_ controller: WorkspaceMediaBackupController, id: UUID, verifyOnly: Bool) async throws {
        let receipt = try await controller.resumeAndList(id, verifyOnly: verifyOnly)
        // Use the listing that actually confirmed this receipt, not a new
        // request whose loss could turn a confirmed attempt into a retry.
        try Task.checkCancellation()
        guard session == PackTrialLaunch.current.session,
              let active = PackGoogleAccount.shared.drive, drive.identity.matchesSession(active.identity),
              drive.renewal === active.renewal else { return }
        backups = receipt.visible
        refreshPending(controller)
        status = "已核对备份内容，当前账号的云端目录可见。"
    }

    private func refreshPending(_ controller: WorkspaceMediaBackupController) {
        pending = controller.pendingWork()
        pendingSample = nil
        if pending.allowsNewPlan, let destination = WorkspaceMediaBackupController.trialID(session.id) {
            pendingSample = .init(epoch: drive.identity.epoch, destination: destination, count: pending.resumableCount)
        }
    }

    private func reload(_ controller: WorkspaceMediaBackupController) async throws {
        refreshPending(controller)
        backups = try await controller.list()
    }

    private func run(_ controller: WorkspaceMediaBackupController,
                     _ action: @escaping @MainActor (WorkspaceMediaBackupController) async throws -> Void) {
        guard task == nil else { return }
        status = "正在核对…"
        task = Task {
            defer { task = nil }
            do { try await action(controller); if status == "正在核对…" { status = "" } }
            catch {
                guard session == PackTrialLaunch.current.session,
                      let active = PackGoogleAccount.shared.drive, drive.identity.matchesSession(active.identity),
                      drive.renewal === active.renewal else { return }
                refreshPending(controller)
                guard pending.warning == nil else { status = ""; return }
                status = pending.verificationCount == 0
                    ? "操作未确认。请核对同一账号和待续传列表，现有文件未被覆盖。"
                    : "操作未确认。待核对的备份请按原编号核对，不要重新上传。"
            }
        }
    }
}
