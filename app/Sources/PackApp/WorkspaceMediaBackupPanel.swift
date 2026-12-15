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
    @State private var pending: [UUID] = []
    @State private var backups: [WorkspaceMediaBackupController.Item] = []
    @State private var restore: WorkspaceMediaBackupController.Item?
    @State private var approve = false
    @State private var task: Task<Void, Never>?
    @State private var status = ""
    @State private var staged: URL?

    private var controller: WorkspaceMediaBackupController? {
        guard session == PackTrialLaunch.current.session,
              let origin = WorkspaceMediaBackupController.trialID(session.id) else { return nil }
        return WorkspaceMediaBackupController(files: WorkspaceMediaDriveFiles(drive: drive), origin: origin,
            root: session.workspace.appendingPathComponent("Agents/LargeMediaBackup", isDirectory: true),
            trial: session.workspace)
    }

    var body: some View {
        DisclosureGroup("单独备份已选图片和视频（试用）") {
            if let controller {
                Text("仅手动选择。支持 JPEG、PNG、MP4，单个文件至多 256 MiB、单次至多 512 MiB。不会读取群聊、角色参考或媒体生成草稿。原文件不变，续传在此 Mac 保留一份本机副本。")
                Text("加密备份与其密钥分开存放在 \(drive.identity.email) 的 Google Drive 应用数据。恢复只核验并另存到本机暂存目录，不覆盖工作区。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("选择本机图片或视频…") { choose(controller) }
                    Button("查看备份与待续传…") { run(controller) { try await reload($0) } }
                    if task != nil { Button("停止") { task?.cancel() } }
                }
                if !choices.isEmpty {
                    ForEach(choices) { item in
                        Text(verbatim: item.url.lastPathComponent + " · " +
                             ByteCountFormatter.string(fromByteCount: Int64(item.length), countStyle: .file))
                    }
                    Button("核对后备份到此账号…") { approve = true }.disabled(task != nil)
                    Button("清除所选") { choices = [] }.disabled(task != nil)
                }
                ForEach(pending, id: \.self) { id in
                    Button("续传已批准备份 " + String(id.uuidString.prefix(8))) {
                        run(controller) {
                            _ = try await $0.resume(id)
                            try await reload($0)
                            status = "备份已核对并保存。"
                        }
                    }.disabled(task != nil)
                }
                ForEach(backups) { item in
                    Button("核对后恢复 " + String(item.archive.uuidString.prefix(8)) + "…") { restore = item }
                        .disabled(task != nil)
                }
                if let staged {
                    Button("在 Finder 查看已核验文件") { NSWorkspace.shared.activateFileViewerSelecting([staged]) }
                }
                if !status.isEmpty { Text(status).font(.caption).textSelection(.enabled) }
            } else {
                Text("此试用工作区无法核对，未启动大文件备份。")
            }
        }
        .confirmationDialog("确认将所选文件备份到 \(drive.identity.email)？", isPresented: $approve) {
            Button("确认备份") {
                guard let controller, !choices.isEmpty, task == nil else { return }
                let approved = choices
                choices = []
                run(controller) {
                    let id = try await $0.prepare(approved)
                    _ = try await $0.resume(id)
                    try await reload($0)
                    status = "备份已核对并保存。"
                }
            }
        } message: {
            Text("只上传上方列出的文件。中断后可从同一个备份继续。不会发送到群聊或模型服务。")
        }
        .confirmationDialog("恢复到独立本机暂存目录？", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }
        ), presenting: restore) { item in
            Button("确认下载并校验") {
                guard let controller else { return }
                run(controller) {
                    staged = try await $0.recover(item).directory
                    status = "文件已验证并另存，未覆盖工作区。"
                }
            }
        } message: { _ in
            Text("仅下载此备份。不会覆盖现有文件、恢复旧任务或打开旧账号。")
        }
        .onChange(of: drive.identity.epoch) { _, _ in clear() }
        .onDisappear { clear() }
    }

    private func clear() {
        task?.cancel()
        approve = false; restore = nil; choices = []; pending = []; backups = []; staged = nil; status = ""
    }

    private func choose(_ controller: WorkspaceMediaBackupController) {
        guard task == nil else { return }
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

    private func reload(_ controller: WorkspaceMediaBackupController) async throws {
        pending = try controller.pendingPlans()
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
                pending = (try? controller.pendingPlans()) ?? []
                status = "操作未确认。可以核对同一账号并续传，现有文件未被覆盖。"
            }
        }
    }
}
