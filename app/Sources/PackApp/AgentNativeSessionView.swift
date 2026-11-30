import SwiftUI
import WebKit
import AppKit
import PackCore

/// Persistent, per-Agent WebKit storage. Only non-secret bookkeeping is stored
/// in UserDefaults; cookies and site data remain in WebKit's local data store.
@MainActor
enum AgentNativeSessionStore {
    private static let storesKey = "pack.agent.nativeSessionStores"
    private static let confirmationPrefix = "pack.agent.nativeSessionConfirmed."

    static func websiteDataStore(for profileID: UUID) -> WKWebsiteDataStore {
        let identifier = profileID.uuidString.lowercased()
        var known = UserDefaults.standard.stringArray(forKey: storesKey) ?? []
        if !known.contains(identifier) {
            known.append(identifier)
            UserDefaults.standard.set(known, forKey: storesKey)
        }
        return WKWebsiteDataStore(forIdentifier: profileID)
    }

    static func isConfirmed(profileID: UUID) -> Bool {
        UserDefaults.standard.bool(forKey: confirmationPrefix + profileID.uuidString.lowercased())
    }

    static func confirm(profileID: UUID) {
        UserDefaults.standard.set(true, forKey: confirmationPrefix + profileID.uuidString.lowercased())
    }

    static func resetConfirmation(profileID: UUID) {
        UserDefaults.standard.removeObject(forKey: confirmationPrefix + profileID.uuidString.lowercased())
    }

    /// Remove the local WebKit partition only after the user explicitly asks
    /// to delete the native Agent profile. Does not sign out or revoke the
    /// provider account on the provider's servers.
    static func remove(profileID: UUID) async throws -> Bool {
        let identifier = profileID.uuidString.lowercased()
        var known = UserDefaults.standard.stringArray(forKey: storesKey) ?? []
        guard known.contains(identifier) else {
            resetConfirmation(profileID: profileID)
            return false
        }
        try await WKWebsiteDataStore.remove(forIdentifier: profileID)
        known.removeAll { $0 == identifier }
        UserDefaults.standard.set(known, forKey: storesKey)
        resetConfirmation(profileID: profileID)
        return true
    }
}

struct AgentNativeSessionWebView: NSViewRepresentable {
    let profileID: UUID
    let providerID: String
    let startURL: URL
    let controller: AgentNativeWebController
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller, onError: onError)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = AgentNativeSessionStore.websiteDataStore(for: profileID)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        controller.setProviderID(providerID)
        controller.attach(view)
        view.load(URLRequest(url: startURL))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        controller.setProviderID(providerID)
        controller.attach(view)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.detach(view)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let controller: AgentNativeWebController
        private let onError: (String) -> Void

        init(controller: AgentNativeWebController, onError: @escaping (String) -> Void) {
            self.controller = controller
            self.onError = onError
        }

        func detach(_ view: WKWebView) {
            controller.detach(view)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            controller.pageDidFinish(webView)
        }

        func webView(_ webView: WKWebView,
                     decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased()
            guard scheme == "https" || url.absoluteString == "about:blank" else {
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard navigationAction.targetFrame == nil,
                  let url = navigationAction.request.url,
                  url.scheme?.lowercased() == "https" else { return nil }
            webView.load(navigationAction.request)
            return nil
        }

        func webView(_ webView: WKWebView,
                     didFailProvisionalNavigation navigation: WKNavigation!,
                     withError error: Error) {
            onError("页面加载失败：\(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView,
                     didFail navigation: WKNavigation!,
                     withError error: Error) {
            onError("页面导航失败：\(error.localizedDescription)")
        }
    }
}

struct AgentNativeSessionSheet: View {
    let profile: AgentProfile
    let isConfirmed: Bool
    let currentRoomName: String
    let onPublishReply: (AgentProfile, String, String) -> Bool
    let onConfirm: () -> Void
    let onResetConfirmation: () -> Void
    let onClose: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var webController = AgentNativeWebController()
    @State private var navigationError = ""
    @State private var promptDraft = ""
    @State private var showWebActions = false
    private enum ConfirmationAction: Equatable {
        case send
        case unlockDraft
        case publishReply
    }
    @State private var confirmationAction: ConfirmationAction?
    @State private var publishTargetRoom = ""
    @State private var publishTargetReply = ""
    @State private var lastPublishedRoom = ""
    @State private var lastPublishedReply = ""
    @State private var publishNotice = ""

    private var startURL: URL? {
        switch profile.providerID {
        case "chatgpt":
            return URL(string: "https://chatgpt.com/")
        case "gemini":
            return URL(string: "https://gemini.google.com/")
        case "doubao":
            return URL(string: "https://www.doubao.com/chat/")
        default:
            return nil
        }
    }

    private var providerName: String {
        switch profile.providerID {
        case "chatgpt": return "ChatGPT"
        case "gemini": return "Gemini"
        case "doubao": return "豆包"
        default: return profile.providerID
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.displayName)
                        .font(.system(size: 16, weight: .semibold))
                    Text("\(providerName) · 原生账号独立会话")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }
            }

            Text("此窗口使用专属于该 Agent 的持久 WebKit 数据分区。服务商账号自己的历史、记忆和工具由服务商网页管理；Pack 不读取密码、验证码、Cookie 或账号历史，也不会把它们发送到 Hub。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if let startURL {
                AgentNativeSessionWebView(
                    profileID: profile.id,
                    providerID: profile.providerID,
                    startURL: startURL,
                    controller: webController,
                    onError: { navigationError = $0 }
                )
                .allowsHitTesting(!webController.isBindingConversation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay {
                    if webController.isBindingConversation {
                        ZStack {
                            Color.black.opacity(0.12)
                            VStack(spacing: 8) {
                                ProgressView()
                                Text("正在绑定本次新会话")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("为避免读取其他会话，请暂时不要切换页面")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(16)
                            .background(.regularMaterial)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {}
                    }
                }
            } else {
                Text("该服务商暂未配置原生登录入口。")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if !navigationError.isEmpty {
                Text(navigationError)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            HStack {
                if isConfirmed {
                    Label("你已确认登录（未进行远端验证）", systemImage: "checkmark.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("重置确认") { onResetConfirmation() }
                        .font(.system(size: 11))
                } else {
                    Text("完成登录后，请由账号本人确认。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("我已登录") { onConfirm() }
                        .buttonStyle(.borderedProminent)
                }
                Spacer()
            }

            DisclosureGroup("网页对话（实验功能，发送前二次确认）", isExpanded: $showWebActions) {
                VStack(alignment: .leading, spacing: 8) {
                    if NativeAgentWebActionPolicy.supports(providerID: profile.providerID) {
                        Text("只在 ChatGPT / Gemini 主聊天域名执行固定文本操作。发送前会显示确认；仅读取本次新回复，不读取历史记录，不导出 Cookie。回复默认留在本机；可由用户二次确认发布到当前房间，并保留 Agent 来源标记；不会自动发送到 Hub 或群聊。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        TextEditor(text: $promptDraft)
                            .font(.system(size: 12))
                            .frame(minHeight: 76, maxHeight: 112)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                        HStack(spacing: 8) {
                            Text(webController.statusMessage)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer()
                            if webController.hasPreparedDraft {
                                Button(webController.isClearingDraft ? "检查中…" :
                                       (webController.dispatchOutcomeUncertain ? "检查发送状态" : "清除网页草稿")) {
                                    webController.clearPreparedDraft()
                                }
                                .buttonStyle(.bordered)
                                .disabled(webController.isSending || webController.isClearingDraft)
                            }
                            if webController.isSending {
                                Button("停止等待") { webController.cancel() }
                                    .buttonStyle(.bordered)
                            }
                            Button("发送到\(providerName)") {
                                confirmationAction = .send
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(webController.isSending || webController.isClearingDraft || webController.hasPreparedDraft ||
                                      promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        if webController.hasPreparedDraft {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(webController.dispatchOutcomeUncertain
                                     ? "发送操作结果暂不可确认。请检查服务商页面；不要重复发送。Pack 会在识别本次消息后解除重试锁，也允许你人工核验后解除。"
                                     : "本次 Prompt 已填入服务商输入框，但尚未确认发送。可在网页中手动发送，或清除草稿后重试。")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                Button("我已检查网页，解除本机草稿锁…") {
                                    confirmationAction = .unlockDraft
                                }
                                .font(.system(size: 10))
                                .disabled(webController.isSending || webController.isClearingDraft)
                            }
                        }
                        if !webController.latestReply.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text("本次回复")
                                        .font(.system(size: 11, weight: .semibold))
                                    Spacer()
                                    Button("发布到群聊") {
                                        publishTargetRoom = currentRoomName
                                        publishTargetReply = webController.latestReply
                                        publishNotice = ""
                                        confirmationAction = .publishReply
                                    }
                                    .font(.system(size: 10))
                                    .disabled(currentRoomName.isEmpty ||
                                              (lastPublishedRoom == currentRoomName &&
                                               lastPublishedReply == webController.latestReply))
                                    Button("复制回复") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(webController.latestReply, forType: .string)
                                    }
                                    .font(.system(size: 10))
                                }
                                ScrollView {
                                    Text(webController.latestReply)
                                        .font(.system(size: 11))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 130)
                                if !publishNotice.isEmpty {
                                    Text(publishNotice)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.06))
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        }
                    } else {
                        Text("该服务商目前只支持手动网页交互。自动对话适配器尚未完成，Pack 不会猜测页面控件或尝试发送。")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 8)
            }
            .confirmationDialog(
                confirmationAction == .send ? "确认发送到\(providerName)？" :
                    confirmationAction == .unlockDraft ? "确认解除本机草稿锁？" :
                    "确认发布到「\(publishTargetRoom)」？",
                isPresented: Binding(
                    get: { confirmationAction != nil },
                    set: { if !$0 { confirmationAction = nil } }),
                titleVisibility: .visible) {
                    if confirmationAction == .send {
                        Button("确认发送", role: .destructive) {
                            confirmationAction = nil
                            webController.send(prompt: promptDraft, providerID: profile.providerID)
                        }
                    } else if confirmationAction == .unlockDraft {
                        Button("确认已检查并解除草稿锁", role: .destructive) {
                            confirmationAction = nil
                            webController.confirmPreparedDraftHandledAfterManualCheck()
                        }
                    } else if confirmationAction == .publishReply {
                        Button("确认发布到群聊") {
                            let room = publishTargetRoom
                            confirmationAction = nil
                            let accepted = onPublishReply(profile, publishTargetReply, room)
                            if accepted {
                                lastPublishedRoom = room
                                lastPublishedReply = publishTargetReply
                            }
                            publishNotice = accepted
                                ? "已开始发送到「\(room)」；请以群聊中的实际消息为准"
                                : "未能启动发布，请检查 Pack 群聊发送状态"
                        }
                    }
                    Button("取消", role: .cancel) { confirmationAction = nil }
                } message: {
                    if confirmationAction == .send {
                        let preview = String(promptDraft.prefix(400))
                        Text(preview + (promptDraft.count > 400 ? "…" : ""))
                    } else if confirmationAction == .unlockDraft {
                        Text("请先检查服务商当前会话，确认本次消息已经提交，或网页输入框已经清空。此操作只解除 Pack 本机草稿锁，不会修改网页内容；如果输入框仍有内容，下一次自动发送会因输入框非空而停止。误确认可能造成重复发送。")
                    } else {
                        Text("将以当前 Pack 群主身份发布到房间「\(publishTargetRoom)」。消息正文会附加 Agent 来源标记，不会伪装成独立 Hub 成员。发布后，当前房间成员都可以看到。")
                    }
                }

            Text("若服务商限制嵌入式浏览器登录，可能需要等待后续独立浏览器接入；Pack 不会绕过服务商的登录或安全检查。当前网页对话仅支持本人确认后发送文本，不能自动调用账号工具、历史或记忆。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(minWidth: 860, minHeight: 720)
        .onAppear { webController.setProviderID(profile.providerID) }
        .onChange(of: webController.latestReply) { _, value in
            if value.isEmpty {
                lastPublishedRoom = ""
                lastPublishedReply = ""
                publishNotice = ""
            }
        }
        .onDisappear {
            webController.cancel()
            onClose()
        }
    }
}
