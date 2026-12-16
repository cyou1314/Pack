import SwiftUI

struct OfficialFreefallView: View {
    @State private var status: OfficialFreefallInstallation.Status?
    @State private var checkNumber = 0
    @State private var showsManualHandoff = false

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
        .task(id: checkNumber) {
            status = nil
            let found = await Task.detached(priority: .utility) { OfficialFreefallInstallation.detect() }.value
            guard !Task.isCancelled else { return }
            status = found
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
