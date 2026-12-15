import SwiftUI

/// Synthetic desktop rehearsal. It does not read the screen, launch an
/// adapter, call a model or produce input. Targets are view IDs, not OS coordinates.
enum DesktopPreviewDemo {
    enum Target: Equatable {
        case attachment, generate, export

        var label: String {
            switch self {
            case .attachment: return "参考图"
            case .generate: return "生成"
            case .export: return "导出"
            }
        }
    }

    enum Result: Equatable {
        case simulated(Target, String)
        case unsupported

        var reply: String {
            switch self {
            case .simulated(_, let text): return text
            case .unsupported: return "只支持这个模拟窗口里的参考图、生成和导出示例。没有操作任何应用。"
            }
        }

        var highlighted: Target? {
            if case .simulated(let target, _) = self { return target }
            return nil
        }
    }

    static let examples = [
        "看看参考图有没有上传成功",
        "告诉我接下来会点哪里生成",
        "告诉我导出按钮在哪"
    ]

    static func preview(_ instruction: String) -> Result {
        guard instruction.utf8.count <= 192 else { return .unsupported }
        let phrase = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        switch phrase {
        case examples[0], "检查参考图":
            return .simulated(.attachment, "模拟窗口显示：参考图已就绪。这个状态来自内置样例，不是你电脑上的上传结果。")
        case examples[1], "预览生成":
            return .simulated(.generate, "如果正式执行，下一步会点高亮的「生成」。本次没有点击或提交。")
        case examples[2], "预览导出":
            return .simulated(.export, "高亮处是模拟的「导出」位置。本次没有写文件。")
        default:
            return .unsupported
        }
    }
}

struct DesktopPreviewDemoView: View {
    @State private var instruction = ""
    @State private var result: DesktopPreviewDemo.Result?
    private let targets: [DesktopPreviewDemo.Target] = [.attachment, .generate, .export]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("桌面操作预览").font(.title2.bold())
            Text("离线演练 · 内置模拟窗口 · 不读取屏幕、不下达操作")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text("素材生成器（模拟）").font(.headline)
                ForEach(targets, id: \.label) { target in
                    let focused = result?.highlighted == target
                    HStack {
                        Text(target.label)
                        Spacer()
                        if target == .attachment {
                            Text("样例：已就绪").foregroundStyle(.secondary)
                        }
                        if focused {
                            Label("预览位置", systemImage: "scope")
                                .font(.caption).foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(9)
                    .background(focused ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityAddTraits(focused ? .isSelected : [])
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))

            TextField("例如：看看参考图有没有上传成功", text: $instruction)
                .onChange(of: instruction) { _, _ in result = nil }
                .onSubmit { showPreview() }
            HStack {
                Button("预览") { showPreview() }
                    .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("清除") { instruction = ""; result = nil }
            }
            if let result {
                Text(result.reply).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("desktopPreviewReceipt")
            }
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 335)
        .onDisappear { instruction = ""; result = nil }
    }

    private func showPreview() {
        result = DesktopPreviewDemo.preview(instruction)
    }
}
