import AppKit
import SwiftUI
import PackCore

/// An ephemeral, explicitly selected editing lane in the normal room composer.
/// Never use the room's draft storage, attachment handling, or sending methods.
struct AgentExtensionChatComposer: Equatable {
    let id = UUID()
    let room: String
    let session: PackTrialLaunch.Session
    var text = ""
    var note = ""
}

struct AgentExtensionChatPreview: Identifiable {
    let id = UUID()
    let composerID: UUID
    let text: String
    let draft: AgentExtensionDraft
    let template: AgentWorkflowTemplate
    let rehearsal: AgentExtensionRehearsal
    let planDemo: AgentExtensionDemoPlan?
}

enum AgentExtensionChatIntent {
    /// Render only the bundled blueprint, never the original brief, editor
    /// contents, synthetic/source values, release data or run settings.
    static func clipboardDescription(for brief: String) -> String? {
        guard let draft = draft(for: brief), draft.skillNames.isEmpty, draft.preparationSteps.isEmpty,
              draft.githubReview == nil, draft.inputFields.allSatisfy({ $0.defaultValue.isEmpty }),
              let instruction = draft.instructions["answer"] else { return nil }
        let fields = draft.inputFields.map { field in
            let kind: String
            switch field.kind {
            case .shortText: kind = "短文本"
            case .paragraph: kind = "段落"
            case .choice: kind = "选项"
            }
            return "- \(field.label)（\(kind)、\(field.required ? "必填" : "选填")）"
        }.joined(separator: "\n")
        let sections = draft.outputSections.map { "- \($0.title)" }.joined(separator: "\n")
        return """
            Pack 扩展模板说明（仅供手动留存，不可直接导入）
            功能：\(draft.name)

            表单字段：
            \(fields)

            交付栏目：
            \(sections)

            角色说明：
            \(instruction)
            """
    }

    static func draft(for text: String) -> AgentExtensionDraft? {
        guard text.utf8.count <= 160, !text.contains(where: \.isNewline),
              !text.contains("@"), !text.contains("＠") else { return nil }
        let original = text.trimmingCharacters(in: .whitespaces).lowercased()
        let sentence = original.last == "。" || original.last == "." ? String(original.dropLast()) : original
        switch sentence {
        case "客户进度日报", "帮我起草客户进度日报扩展", "给pack加一个客户进度日报扩展",
             "帮我增加一个客户管理功能":
            return AgentExtensionAuthoring.localDraft(brief: "客户进度日报")
        case "短剧资产核对", "帮我起草短剧资产核对扩展", "给pack加一个短剧资产核对扩展",
             "帮我增加一个短剧资产核对功能":
            return AgentExtensionAuthoring.localDraft(brief: "短剧资产核对")
        default:
            return nil
        }
    }
}

struct AgentExtensionClipboardCheck {
    fileprivate let previewID: UUID
    fileprivate let target: AgentRoomReplyTarget
    fileprivate let scope: AgentExtensionSubmissionScope

    var room: String { target.room }
    var ownerID: Int { scope.ownerID }
}

enum AgentExtensionClipboardError: Error { case stale, unavailable }

extension AppState {
    typealias ExtensionClipboardScopeRead = @MainActor (AgentRoomReplyTarget) async throws -> AgentExtensionSubmissionScope

    private func extensionClipboardTarget(_ preview: AgentExtensionChatPreview) -> AgentRoomReplyTarget? {
        guard isCurrentExtensionChatPreview(preview), let target = agentReplyTarget(),
              target.hubURL == PackTrialLaunch.hubURL, target.room == extensionChatComposer?.room else { return nil }
        return target
    }

    private func extensionClipboardScope(_ target: AgentRoomReplyTarget,
                                         read: ExtensionClipboardScopeRead?) async throws -> AgentExtensionSubmissionScope {
        if let read { return try await read(target) }
        let client = try collaborationClient(for: target)
        let (_, scope) = try await client.scopedRoomExtensions(roomID: target.roomID, requireReleaseChecks: true)
        return scope
    }

    func prepareExtensionClipboard(_ preview: AgentExtensionChatPreview,
                                   read: ExtensionClipboardScopeRead? = nil) async throws -> AgentExtensionClipboardCheck {
        guard let target = extensionClipboardTarget(preview) else { throw AgentExtensionClipboardError.stale }
        let scope = try await extensionClipboardScope(target, read: read)
        guard !Task.isCancelled, extensionClipboardTarget(preview) == target,
              scope.isValid, scope.roomID == target.roomID else { throw AgentExtensionClipboardError.stale }
        return .init(previewID: preview.id, target: target, scope: scope)
    }

    func copyExtensionClipboard(_ preview: AgentExtensionChatPreview, checked: AgentExtensionClipboardCheck,
                                read: ExtensionClipboardScopeRead? = nil, write: (String) -> Bool) async throws {
        guard checked.previewID == preview.id, extensionClipboardTarget(preview) == checked.target else {
            throw AgentExtensionClipboardError.stale
        }
        let observed = try await extensionClipboardScope(checked.target, read: read)
        guard !Task.isCancelled, extensionClipboardTarget(preview) == checked.target, observed == checked.scope,
              let text = AgentExtensionChatIntent.clipboardDescription(for: preview.text) else {
            throw AgentExtensionClipboardError.stale
        }
        guard write(text) else { throw AgentExtensionClipboardError.unavailable }
    }

    var showsLocalExtensionEntry: Bool {
        mediaTrialSession != nil && selection == "room" && !composerArchiveFenced
    }

    private var extensionChatHasConflict: Bool {
        let ordinary = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasMediaIntent: Bool
        do { hasMediaIntent = try MediaPlan.parse(ordinary, references: 0) != nil }
        catch { hasMediaIntent = true }  // Keep even incomplete media requests in their original lane.
        return !attachments.isEmpty || replyByRoom[currentRoom] != nil || ordinary.contains("@")
            || ordinary.contains("＠") || showInlineTask || characterModeActive || CharacterChat.claims(ordinary)
            || hasMediaIntent
            || attachmentPostReview != nil || sendingMessage != nil
    }

    func startLocalExtensionComposer() {
        guard showsLocalExtensionEntry, let session = mediaTrialSession, extensionChatComposer == nil else { return }
        showAddMenu = false
        guard !extensionChatHasConflict else {
            attachmentNoticeByRoom[currentRoom] = "请先处理普通草稿上的附件、回复、@、角色、媒体或派活，再打开本机扩展草稿。"
            return
        }
        extensionChatComposer = AgentExtensionChatComposer(room: currentRoom, session: session)
    }

    func stopLocalExtensionComposer() {
        extensionChatPreview = nil
        extensionChatComposer = nil
    }

    private func validExtensionComposer(_ slot: AgentExtensionChatComposer) -> Bool {
        showsLocalExtensionEntry && slot.session == mediaTrialSession && slot.room == currentRoom
    }

    func editLocalExtensionText(_ value: String, composerID: UUID) {
        guard var slot = extensionChatComposer, slot.id == composerID,
              validExtensionComposer(slot), extensionChatPreview == nil else { return }
        guard value.utf8.count <= 512 else {
            slot.note = "请只说要起草的模板名。较长内容未加入本机草稿。"
            extensionChatComposer = slot
            return
        }
        slot.text = value
        slot.note = ""
        extensionChatComposer = slot
    }

    func submitLocalExtensionDraft(composerID: UUID) {
        guard var slot = extensionChatComposer, slot.id == composerID,
              validExtensionComposer(slot), extensionChatPreview == nil else { return }
        guard !extensionChatHasConflict else {
            slot.note = "普通聊天已有附件、回复、角色、媒体或派活。未接手、未发送；请先退出并处理原草稿。"
            extensionChatComposer = slot
            return
        }
        guard let draft = AgentExtensionChatIntent.draft(for: slot.text),
              let template = try? draft.definition(),
              let rehearsal = try? AgentExtensionRehearsal(template: template) else {
            slot.note = "未发送。请明确说「帮我起草客户进度日报扩展」或「帮我起草短剧资产核对扩展」。"
            extensionChatComposer = slot
            return
        }
        slot.note = ""
        extensionChatComposer = slot
        extensionChatPreview = AgentExtensionChatPreview(composerID: slot.id, text: slot.text,
            draft: draft, template: template, rehearsal: rehearsal, planDemo: try? .init(template: template))
    }

    func isCurrentExtensionChatPreview(_ preview: AgentExtensionChatPreview) -> Bool {
        guard let slot = extensionChatComposer, validExtensionComposer(slot), !extensionChatHasConflict else { return false }
        return extensionChatPreview?.id == preview.id && slot.id == preview.composerID && slot.text == preview.text
    }

    func closeLocalExtensionPreview(_ preview: AgentExtensionChatPreview, clearText: Bool) {
        guard extensionChatPreview?.id == preview.id else { return }
        if clearText, var slot = extensionChatComposer, validExtensionComposer(slot),
           slot.id == preview.composerID, slot.text == preview.text {
            slot.text = ""
            extensionChatComposer = slot
        }
        extensionChatPreview = nil
    }
}

@MainActor
struct AgentExtensionChatInputView: View {
    @ObservedObject var state: AppState
    let slot: AgentExtensionChatComposer
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("本机扩展草稿 · 试用", systemImage: "puzzlepiece.extension")
                Spacer()
                Button("退出并保留原群聊草稿") { state.stopLocalExtensionComposer() }
            }
            TextField("例如：帮我起草客户进度日报扩展", text: Binding(
                get: { state.extensionChatComposer?.id == slot.id ? state.extensionChatComposer?.text ?? "" : "" },
                set: { state.editLocalExtensionText($0, composerID: slot.id) }))
                .focused($focused)
                .onSubmit { state.submitLocalExtensionDraft(composerID: slot.id) }
                .onAppear { focused = true }
            Text(slot.note.isEmpty ? "回车预览。此输入不进群、不进同步草稿、不接收附件，也不连接外部服务。" : slot.note)
                .font(.caption).foregroundStyle(.secondary)
        }.padding(DesignTokens.composerPadding)
            .background(DesignTokens.shellSurface, in: RoundedRectangle(cornerRadius: DesignTokens.composerRadius))
            .frame(maxWidth: DesignTokens.composerWidth).frame(maxWidth: .infinity)
            .padding(.horizontal, DesignTokens.chatInset).padding(.top, DesignTokens.composerSpacing)
    }
}

@MainActor
struct AgentExtensionChatReviewView: View {
    @ObservedObject var state: AppState
    let preview: AgentExtensionChatPreview
    @State private var editing = false
    @State private var copyBusy = false
    @State private var confirmCopy = false
    @State private var clipboardCheck: AgentExtensionClipboardCheck?
    @State private var copyNote = ""

    var body: some View {
        if !state.isCurrentExtensionChatPreview(preview) {
            VStack {
                Text("房间或草稿状态已变化。未发送、未保存。")
                Button("关闭") { state.closeLocalExtensionPreview(preview, clearText: false) }
            }.padding(18)
        } else if editing {
            AgentExtensionEditorView(state: state, knownSkills: [], draft: preview.draft,
                                     expectedRepositoryID: nil) { _ in
                state.closeLocalExtensionPreview(preview, clearText: true)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: preview.template.name).font(.headline)
                Text("仅在本机起草。未发群、未保存、未启用。这里只能手填资料，不接入 Notion 或 Drive、不定时群发。")
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        AgentExtensionRehearsalView(template: preview.template, rehearsal: preview.rehearsal)
                        if let plan = preview.planDemo {
                            Divider()
                            AgentExtensionDemoPlanView(plan: plan)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("复制模板说明…") { Task { await reviewCopy() } }
                        .disabled(copyBusy || state.agentReplyTarget() == nil)
                    Text(copyNote.isEmpty
                         ? (state.agentReplyTarget() == nil
                            ? "连接当前试用房间并确认房主后可复制。"
                            : "只复制模板结构，不含资料或授权；不会保存扩展。")
                         : copyNote)
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("关闭，保留描述") { state.closeLocalExtensionPreview(preview, clearText: false) }
                        .keyboardShortcut(.cancelAction)
                    Button("关闭并清除描述") { state.closeLocalExtensionPreview(preview, clearText: true) }
                    Spacer()
                    Button("在编辑器继续…") { editing = true }.buttonStyle(.borderedProminent).disabled(copyBusy)
                }
            }.padding(18).frame(width: 570, height: preview.planDemo == nil ? 388 : 558)
                .confirmationDialog("复制模板说明？", isPresented: $confirmCopy, titleVisibility: .visible,
                                    presenting: clipboardCheck) { check in
                    Button("复制到系统剪贴板") { Task { await copy(check) } }
                    Button("取消", role: .cancel) { clipboardCheck = nil }
                } message: { check in
                    Text("房间「\(check.room)」，房主 #\(check.ownerID)。仅复制模板说明；不包含资料、账号、令牌、连接或批准。")
                }
        }
    }

    private func reviewCopy() async {
        guard !copyBusy else { return }
        copyBusy = true
        defer { copyBusy = false }
        do {
            clipboardCheck = try await state.prepareExtensionClipboard(preview)
            confirmCopy = true
        } catch {
            copyNote = "未复制。请确认已连接当前试用房间并以房主重新打开预览。"
        }
    }

    private func copy(_ check: AgentExtensionClipboardCheck) async {
        guard !copyBusy else { return }
        copyBusy = true
        defer { copyBusy = false; clipboardCheck = nil }
        do {
            try await state.copyExtensionClipboard(preview, checked: check) { text in
                let clipboard = NSPasteboard.general
                clipboard.clearContents()
                return clipboard.setString(text, forType: .string)
            }
            copyNote = "模板说明已复制，尚未保存或启用。"
        } catch {
            copyNote = "复制未完成。请重新核对房间和预览后再试。"
        }
    }
}
