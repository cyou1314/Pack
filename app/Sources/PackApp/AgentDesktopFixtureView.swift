#if DEBUG
import SwiftUI
import PackCore

struct AgentDesktopFixtureView: View {
    @StateObject private var model = AgentDesktopFixtureModel.shared
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Computer Use · 仅模拟测试").font(.headline)
            Text("Agent：synthetic-agent（测试身份）")
            Text("任务：#19（合成任务，不连接真实 Hub）")
            Text("目标：com.example.PackFixture / pack-fixture-window")
            Text("范围：仅 readAX；30 秒，最多 4 次操作。")
            Text("状态：\(model.phase)\(model.inFlight ? " · 执行中" : "")")
                .font(.system(.body, design: .monospaced))
            if model.observed { Text("模拟 AX 操作已收到回执（内容未外发）。") }
            if !model.message.isEmpty { Text(model.message).foregroundStyle(.secondary) }
            HStack {
                Button("审阅并授权") { confirm = true }.disabled(!model.canStart)
                Button("模拟读取") { model.observe() }.disabled(!model.canObserve)
                Button("停止") { model.stop() }.disabled(!model.canStop)
                Button("重新检查退出") { model.recover() }.disabled(!model.canRecover)
            }
            Text("不读取真实窗口、不使用真实账号或凭证、不申请系统权限。生产后端保持关闭。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 540)
        .confirmationDialog("仅授权上述合成窗口的只读模拟操作？",
                            isPresented: $confirm, titleVisibility: .visible) {
            Button("明确授权并启动") { model.startConfirmed() }
            Button("拒绝", role: .cancel) {}
        }
        .onDisappear { model.stop() }
    }
}
#endif
