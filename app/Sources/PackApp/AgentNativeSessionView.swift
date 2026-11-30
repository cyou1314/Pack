import SwiftUI
import WebKit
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
    let startURL: URL
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onError: onError)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = AgentNativeSessionStore.websiteDataStore(for: profileID)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = true
        view.load(URLRequest(url: startURL))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        private let onError: (String) -> Void

        init(onError: @escaping (String) -> Void) {
            self.onError = onError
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
    let onConfirm: () -> Void
    let onResetConfirmation: () -> Void
    let onClose: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var navigationError = ""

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
                    startURL: startURL,
                    onError: { navigationError = $0 }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 9))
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

            Text("若服务商限制嵌入式浏览器登录，可能需要等待后续独立浏览器接入；Pack 不会绕过服务商的登录或安全检查。此阶段提供原生账号网页会话，不代表已支持 Pack 自动操作该账号。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(minWidth: 860, minHeight: 620)
        .onDisappear(perform: onClose)
    }
}
