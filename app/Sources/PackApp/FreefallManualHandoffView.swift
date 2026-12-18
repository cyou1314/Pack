import AppKit
import SwiftUI

struct FreefallManualHandoffView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = FreefallManualHandoff()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("手动交接给 Freefall").font(.title2.weight(.semibold))
            Text("在此输入或按 ⌘V 粘贴一条短指令。点击下方按钮会把本栏整段文字原样写入这台 Mac 的系统剪贴板，不运行、不发送。")
            Text("请勿在这里放账号凭据、项目路径或私密资料。其他本机应用和剪贴板工具仍可能读取你复制的内容。")
                .foregroundStyle(.secondary)
            FreefallManualTextEditor(
                text: draft.text,
                changed: { draft.acceptEditorText($0) },
                oversized: { draft.rejectOversizedEdit() }
            )
            .frame(minHeight: 94)
            Text("\(draft.text.utf8.count) / \(FreefallManualHandoff.maximumBytes) 字节")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            feedback
            Text("如要继续，请自行打开官方 Freefall，先确认它的权限、共享范围与所选模型，再亲自粘贴。只想听建议时，在 Freefall 中选 Guide。")
                .foregroundStyle(.secondary)
            HStack {
                Button("关闭") {
                    draft.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Spacer()
                Button("清空本栏") { draft.cancel() }
                    .disabled(draft.text.isEmpty && draft.feedback == .none)
                Button("复制整段到剪贴板") {
                    draft.copyAll { text in
                        let pasteboard = NSPasteboard.general
                        _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
                        return pasteboard.setString(text, forType: .string)
                    }
                }
                .disabled(!draft.canCopy)
            }
        }
        .padding(22)
        .frame(width: 535)
        .onDisappear { draft.cancel() }
    }

    @ViewBuilder
    private var feedback: some View {
        switch draft.feedback {
        case .none:
            EmptyView()
        case .inputTooLong:
            Text("这次输入太长，未替换本栏，也没有复制新内容。之前复制的内容可能仍在剪贴板。请先不要粘贴到 Freefall，缩短指令并重新复制。")
                .foregroundStyle(.red)
        case .copied:
            Text("整段已复制，尚未运行或发送。关闭只清空本栏，不会擦除系统剪贴板。")
                .foregroundStyle(.secondary)
        case .clipboardWriteFailed:
            Text("没能确认复制成功，也无法确认剪贴板里是什么。请先不要粘贴到 Freefall，重新点一次复制。")
                .foregroundStyle(.red)
        }
    }
}

/// The OS supplies text only on the user's normal Paste action. No application
/// read of the pasteboard, and no default Copy/Cut/drag or Services write from
/// this field. The named SwiftUI copy button is the one output path.
private struct FreefallManualTextEditor: NSViewRepresentable {
    let text: String
    let changed: (String) -> Void
    let oversized: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let field = Editor()
        field.isRichText = false
        field.importsGraphics = false
        field.allowsUndo = false
        field.usesFindPanel = false
        field.isContinuousSpellCheckingEnabled = false
        field.isGrammarCheckingEnabled = false
        field.isAutomaticSpellingCorrectionEnabled = false
        field.isAutomaticTextReplacementEnabled = false
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.isAutomaticLinkDetectionEnabled = false
        field.isVerticallyResizable = true
        field.isHorizontallyResizable = false
        field.autoresizingMask = [.width]
        field.textContainer?.widthTracksTextView = true
        field.textContainerInset = NSSize(width: 5, height: 6)
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.delegate = context.coordinator
        field.setAccessibilityLabel("手动交接指令")
        field.unregisterDraggedTypes()
        let container = NSScrollView()
        container.borderType = .bezelBorder
        container.hasVerticalScroller = true
        field.frame = container.contentView.bounds
        container.documentView = field
        return container
    }

    func updateNSView(_ container: NSScrollView, context: Context) {
        context.coordinator.changed = changed
        context.coordinator.oversized = oversized
        if let field = container.documentView as? Editor, !field.string.utf8.elementsEqual(text.utf8) {
            field.string = text
        }
    }

    static func dismantleNSView(_ container: NSScrollView, coordinator: Coordinator) {
        coordinator.changed = nil
        coordinator.oversized = nil
        if let field = container.documentView as? Editor {
            field.delegate = nil
            field.inputContext?.discardMarkedText()
            field.string = ""
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var changed: ((String) -> Void)?
        var oversized: (() -> Void)?

        func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange,
                      replacementString: String?) -> Bool {
            let prior = textView.string as NSString
            guard affectedCharRange.location >= 0, affectedCharRange.location <= prior.length,
                  affectedCharRange.length >= 0, affectedCharRange.length <= prior.length - affectedCharRange.location else { return false }
            let replacement = replacementString ?? ""
            guard FreefallManualHandoff.fits(replacement),
                  FreefallManualHandoff.fits(prior.replacingCharacters(in: affectedCharRange, with: replacement)) else {
                oversized?()
                return false
            }
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let field = notification.object as? Editor else { return }
            changed?(field.string)
        }
    }

    final class Editor: NSTextView {
        override func copy(_ sender: Any?) {}
        override func cut(_ sender: Any?) {}
        override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool { false }
        override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool { false }
        override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }
        override func menu(for event: NSEvent) -> NSMenu? { nil }
        override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                     returnType: NSPasteboard.PasteboardType?) -> Any? { nil }
    }
}
