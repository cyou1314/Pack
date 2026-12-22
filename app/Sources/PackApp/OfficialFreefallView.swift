import SwiftUI

struct OfficialFreefallView: View {
    @State private var status: OfficialFreefallInstallation.Status?
    @State private var checkNumber = 0
    @State private var showsManualHandoff = false
    @State private var deploymentCancellation: FreefallDeploymentCancellation?
    @State private var deploymentResult: FreefallDeploymentOutcome?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("官方 Freefall").font(.title2.weight(.semibold))
                Text("Freefall 是独立应用。这里仅检查本机安装；Pack 不启动它、不连接它，也不会发送对话、项目或画面。")
                Label(statusTitle, systemImage: "info.circle").font(.headline)
                Text(statusDetail).foregroundStyle(.secondary)
                Button("重新检测") { checkNumber += 1 }
                    .disabled(status == nil)
                Divider()
                deploymentSection
                Divider()
                Button("准备手动交接…") { showsManualHandoff = true }
                Text("只复制你在交接面板亲手输入的短指令，由你在官方应用里粘贴。")
                    .foregroundStyle(.secondary)
                Divider()
                Text("安装与权限").font(.headline)
                Text("请从官方发布页自行下载，并按官方说明核对安装包。当前核对的 v0.2.0 未使用 Apple Developer ID 签名或公证；匹配版本号不能证明发布者身份。")
                Text("Freefall 独立管理屏幕录制、麦克风和辅助功能权限。先看它会向所选模型服务发送什么，再决定是否打开或授权。Pack 不会替你申请。")
                Link("查看官方发布页", destination: OfficialFreefallInstallation.releasePage)
                Link("阅读官方数据与权限说明", destination: OfficialFreefallInstallation.permissionsGuide)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .sheet(isPresented: $showsManualHandoff) {
            FreefallManualHandoffView()
        }
        .onDisappear { deploymentCancellation?.cancel() }
        .task(id: checkNumber) {
            status = nil
            let found = await Task.detached(priority: .utility) { OfficialFreefallInstallation.detect() }.value
            guard !Task.isCancelled else { return }
            if deploymentCancellation == nil {
                deploymentResult = FreefallDeploymentService.afterDetection(previous: deploymentResult)
            }
            status = found
        }
    }

    @ViewBuilder
    private var deploymentSection: some View {
        Text("安装官方版").font(.headline)
        Text("固定下载官方 Freefall 0.2.0（Apple 芯片，约 151 MB），只安装到当前用户的 ~/Applications。不会覆盖、启动或替你授予权限；首次打开仍由 macOS 检查。")
        HStack {
            Button("下载安装 Freefall 0.2.0") { startDeployment() }
                .disabled(!FreefallDeploymentPin.ReleaseGate.isEnabled || !FreefallDeploymentPin.ReleaseGate.supportsThisHost ||
                          deploymentCancellation != nil || deploymentResult?.requiresRecheckOrReview == true ||
                          status != .notFoundInStandardFolders)
            if let cancellation = deploymentCancellation {
                Button("取消") { cancellation.cancel() }
            }
        }
        if !FreefallDeploymentPin.ReleaseGate.isEnabled {
            Text(FreefallDeploymentPin.ReleaseGate.holdExplanation)
                .foregroundStyle(.secondary)
        }
        if let text = deploymentMessage {
            Text(text).foregroundStyle(.secondary)
        }
    }

    private var deploymentMessage: String? {
        if deploymentCancellation != nil { return "正在核对下载与安装状态…" }
        switch deploymentResult {
        case .none: return nil
        case .some(.waitingForNativeAcceptance): return FreefallDeploymentPin.ReleaseGate.holdExplanation
        case .some(.installed): return "已安装到当前用户的“应用程序”文件夹，未启动。"
        case .some(.installedCleanupPending): return "应用已安装且未启动，临时项目清理未确认。请勿重试。"
        case .some(.existingInstall): return "发现已有文件或应用，未覆盖。"
        case .some(.cancelled): return "已取消，未安装。"
        case .some(.notInstalled): return "未能完成核对，没有安装。"
        case .some(.anotherWindowActive):
            return "检测时另一个窗口正在处理安装。本窗口不会重复安装，请在它结束后点“重新检测”。"
        case .some(.previousStageNeedsAttention):
            return "发现仍在使用或待核对的安装暂存，未接管或删除。请勿重复安装。"
        case .some(.cleanupPending): return "已停止，临时项目清理未确认。请勿重试。"
        case .some(.unableToConfirmInstall): return "已尝试放入应用，最终状态未能核对。请在 Finder 检查，不会自动重试。"
        }
    }

    private func startDeployment() {
        guard FreefallDeploymentPin.ReleaseGate.isEnabled, FreefallDeploymentPin.ReleaseGate.supportsThisHost,
              deploymentCancellation == nil, deploymentResult?.requiresRecheckOrReview != true,
              status == .notFoundInStandardFolders else { return }
        let cancellation = FreefallDeploymentCancellation()
        deploymentCancellation = cancellation
        deploymentResult = nil
        Task { @MainActor in
            let result = await Task.detached(priority: .utility) {
                FreefallDeploymentService.afterExplicitClick(cancellation: cancellation)
            }.value
            guard deploymentCancellation === cancellation else { return }
            deploymentCancellation = nil
            deploymentResult = result
            if result != .anotherWindowActive { checkNumber += 1 }
        }
    }

    private var statusTitle: String {
        switch status {
        case .none: "正在检查本机安装…"
        case .some(.notFoundInStandardFolders): "标准位置未发现 Freefall"
        case .some(.matchesReviewedMetadata): "检测到 Freefall \(OfficialFreefallInstallation.reviewedVersion)（来源未验证）"
        case .some(.versionNotVerified): "发现 Freefall.app，但无法核对版本"
        case .some(.unableToInspect): "无法核对 Freefall.app"
        case .some(.ambiguous): "发现多份候选或位置无法确认"
        }
    }

    private var statusDetail: String {
        switch status {
        case .none, .some(.notFoundInStandardFolders):
            "只检查系统和当前用户的“应用程序”文件夹；不会搜索其他位置或终端安装。"
        case .some(.matchesReviewedMetadata):
            "应用标识和版本与已核对的发行版一致。这不是签名、权限或运行验证。"
        case .some(.versionNotVerified):
            "标识或版本与 Pack 核对过的发行版不一致。请在 Finder 和官方发布页核对。"
        case .some(.unableToInspect):
            "标准位置的文件无法安全读取。Pack 不跟随别名或软链接，也不会尝试联网下载。"
        case .some(.ambiguous):
            "请在 Finder 核对系统和当前用户的“应用程序”文件夹。Pack 不会自行选择或启动任何副本。"
        }
    }
}
