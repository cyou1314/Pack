import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

final class AgentExtensionChatComposerTests: XCTestCase {
    private let brief = "帮我起草客户进度日报扩展"
    private let assets = "帮我起草短剧资产核对扩展"

    @MainActor
    private func trial() throws -> (AppState, PackPreferences, URL) {
        let id = "pack-extension-chat-" + UUID().uuidString
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        addTeardownBlock {
            UserDefaults(suiteName: id)?.removePersistentDomain(forName: id)
            try FileManager.default.removeItem(at: path)
        }
        let preferences = PackPreferences(launch: .trial(.init(workspace: path, id: id)), store: defaults)
        let state = AppState()
        state.loadWorkspaceDrafts(from: preferences)
        return (state, preferences, path)
    }

    func testOnlyExplicitSingleNamedIntentCanDraft() {
        XCTAssertEqual(AgentExtensionChatIntent.draft(for: brief + "。")?.name, "客户进度日报")
        XCTAssertEqual(AgentExtensionChatIntent.draft(for: assets)?.name, "短剧资产核对")
        for ordinary in ["讨论客户进度日报", "客户日报和短剧资产核对", "要不要做短剧资产核对？",
                         "不要帮我起草客户进度日报扩展", "我说过「\(brief)」", "\(brief) @Agent", "＠Agent \(brief)",
                         "\(brief)\n客户名称：私有", "\(brief)，连 Notion 每天群发", "用这张图生成视频", "你好"] {
            XCTAssertNil(AgentExtensionChatIntent.draft(for: ordinary), ordinary)
        }
    }

    @MainActor
    func testDefaultOffAndRegularAppCannotSelectThePrivateLane() throws {
        let regular = AppState()
        XCTAssertFalse(regular.showsLocalExtensionEntry)
        regular.startLocalExtensionComposer()
        XCTAssertNil(regular.extensionChatComposer)
        let (state, _, _) = try trial()
        XCTAssertTrue(state.showsLocalExtensionEntry)
        state.draftMessage = brief
        state.submitComposer()
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertNil(state.extensionChatPreview)
        XCTAssertEqual(state.draftMessage, brief)
    }

    @MainActor
    func testPreviewCancelKeepAndClearNeverChangeTheOrdinaryDraft() throws {
        let (state, preferences, _) = try trial()
        let ordinary = "等会儿继续发这个普通草稿"
        state.draftMessage = ordinary
        state.startLocalExtensionComposer()
        let slot = try XCTUnwrap(state.extensionChatComposer)
        let privateText = "私有描述 \(UUID())"
        state.editLocalExtensionText(privateText, composerID: slot.id)
        state.submitLocalExtensionDraft(composerID: slot.id)
        XCTAssertNil(state.extensionChatPreview)
        XCTAssertEqual(state.extensionChatComposer?.text, privateText)
        XCTAssertTrue(state.extensionChatComposer?.note.contains("未发送") == true)
        XCTAssertEqual(state.workspaceHeader("extension-chat").drafts, [state.currentRoom: ordinary])
        XCTAssertEqual(preferences.dictionary(forKey: "pack.roomDrafts") as? [String: String], [state.currentRoom: ordinary])
        state.submitComposer()
        state.sendDraft()
        state.draftMessage = privateText // Simulate a callback from the old normal input.
        XCTAssertNil(state.sendingMessage)
        XCTAssertNil(state.attachmentPostReview)
        XCTAssertEqual(state.draftMessage, ordinary)

        state.editLocalExtensionText(brief, composerID: slot.id)
        state.submitLocalExtensionDraft(composerID: slot.id)
        let first = try XCTUnwrap(state.extensionChatPreview)
        XCTAssertTrue(state.isCurrentExtensionChatPreview(first))
        XCTAssertTrue(first.rehearsal.delivery.contains("群提醒草稿"))
        let plan = try XCTUnwrap(first.planDemo)
        XCTAssertEqual(plan.sources.map(\.connector), ["Notion", "Google Drive"])
        XCTAssertTrue(plan.deliverySample.contains("未发送到任何群聊"))
        XCTAssertTrue(first.template.extensionConfig?.skillNames.isEmpty == true)
        XCTAssertNil(first.template.extensionConfig?.preparationSteps)
        state.editLocalExtensionText("晚到的输入不应替换预览", composerID: slot.id)
        XCTAssertTrue(state.isCurrentExtensionChatPreview(first))
        state.closeLocalExtensionPreview(first, clearText: false)
        XCTAssertEqual(state.extensionChatComposer?.text, brief)
        state.submitLocalExtensionDraft(composerID: slot.id)
        let second = try XCTUnwrap(state.extensionChatPreview)
        XCTAssertNotEqual(first.id, second.id)
        state.closeLocalExtensionPreview(first, clearText: true)
        XCTAssertTrue(state.isCurrentExtensionChatPreview(second))
        state.closeLocalExtensionPreview(second, clearText: true)
        XCTAssertEqual(state.extensionChatComposer?.text, "")
        state.stopLocalExtensionComposer()
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertEqual(state.draftMessage, ordinary)
    }

    @MainActor
    func testAttachmentsRepliesMentionsRoleMediaAndDispatchKeepPrecedence() throws {
        let (state, _, dir) = try trial()
        let item = PendingAttachment(id: UUID(), url: dir.appendingPathComponent("must-not-open.jpg"))
        state.attachmentsByRoom[state.currentRoom] = [item]
        state.startLocalExtensionComposer()
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertEqual(state.attachments.map(\.id), [item.id])
        state.attachmentsByRoom[state.currentRoom] = []
        state.replyByRoom[state.currentRoom] = ReplySnapshot(author: "Agent", text: "保留原回复")
        state.startLocalExtensionComposer()
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertEqual(state.replyByRoom[state.currentRoom]?.text, "保留原回复")
        state.replyByRoom.removeAll()
        for ordinary in ["@某助手 \(brief)", "＠某助手 \(brief)", "生成一张横版图片，蓝色圆形", "把这张图做成视频"] {
            state.draftMessage = ordinary
            state.startLocalExtensionComposer()
            XCTAssertNil(state.extensionChatComposer, ordinary)
            XCTAssertEqual(state.draftMessage, ordinary)
        }
        state.draftMessage = ""
        state.showInlineTask = true
        state.startLocalExtensionComposer()
        XCTAssertNil(state.extensionChatComposer)
        state.showInlineTask = false
        state.protectCharacterDraft()
        state.draftMessage = "保留角色草稿"
        state.startLocalExtensionComposer()
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertEqual(state.draftMessage, "保留角色草稿")
        state.leaveCharacterMode()

        state.startLocalExtensionComposer()
        let slot = try XCTUnwrap(state.extensionChatComposer)
        state.editLocalExtensionText(assets, composerID: slot.id)
        state.addAttachments([item.url])
        XCTAssertTrue(state.attachments.isEmpty)
        state.attachmentsByRoom[state.currentRoom] = [item]  // late ordinary composer update
        state.submitLocalExtensionDraft(composerID: slot.id)
        XCTAssertNil(state.extensionChatPreview)
        XCTAssertEqual(state.extensionChatComposer?.text, assets)
        XCTAssertEqual(state.attachments.map(\.id), [item.id])
        state.attachmentsByRoom[state.currentRoom] = []
        state.submitLocalExtensionDraft(composerID: slot.id)
        let assetPreview = try XCTUnwrap(state.extensionChatPreview)
        XCTAssertNil(assetPreview.planDemo)
    }

    @MainActor
    func testRoomSwitchSidebarAndRelaunchDiscardEphemeralState() throws {
        let (state, prefs, _) = try trial()
        let room = state.currentRoom
        state.draftMessage = "原房间普通草稿"
        state.startLocalExtensionComposer()
        let original = try XCTUnwrap(state.extensionChatComposer)
        state.editLocalExtensionText(brief, composerID: original.id)
        state.submitLocalExtensionDraft(composerID: original.id)
        let preview = try XCTUnwrap(state.extensionChatPreview)
        state.selectRoom("local-other")
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertNil(state.extensionChatPreview)
        XCTAssertFalse(state.isCurrentExtensionChatPreview(preview))
        state.startLocalExtensionComposer()
        let next = try XCTUnwrap(state.extensionChatComposer)
        XCTAssertNotEqual(next.id, original.id)
        state.editLocalExtensionText(brief, composerID: original.id)
        state.submitLocalExtensionDraft(composerID: original.id)
        XCTAssertEqual(state.extensionChatComposer?.text, "")
        XCTAssertNil(state.extensionChatPreview)
        state.selection = "tasks"
        XCTAssertNil(state.extensionChatComposer)
        state.selectRoom(room)
        XCTAssertEqual(state.draftMessage, "原房间普通草稿")
        state.startLocalExtensionComposer()
        let third = try XCTUnwrap(state.extensionChatComposer)
        state.editLocalExtensionText(brief, composerID: third.id)
        state.loadWorkspaceDrafts(from: prefs)
        XCTAssertNil(state.extensionChatComposer)
        XCTAssertNil(state.extensionChatPreview)
        XCTAssertEqual(state.draftMessage, "原房间普通草稿")
    }
}
