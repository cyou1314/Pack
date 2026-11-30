import Foundation
import Combine
import WebKit
import PackCore

@MainActor
final class AgentNativeWebController: ObservableObject {
    @Published private(set) var statusMessage = "等待服务商页面加载"
    @Published private(set) var latestReply = ""
    @Published private(set) var isSending = false

    private weak var webView: WKWebView?
    private var operation: Task<Void, Never>?
    private var operationID: UUID?

    func attach(_ webView: WKWebView) {
        self.webView = webView
        if webView.isLoading {
            statusMessage = "服务商页面正在加载"
        } else if NativeAgentWebActionPolicy.permitsAutomation(
            providerID: currentProviderID, url: webView.url) {
            statusMessage = "页面已就绪；发送操作仍需本人确认"
        }
    }

    // The provider identity is supplied at action time; this fallback is only
    // used for neutral attach status and never grants an action.
    private var currentProviderID = ""

    func setProviderID(_ providerID: String) {
        currentProviderID = providerID
        if let webView,
           NativeAgentWebActionPolicy.permitsAutomation(providerID: providerID, url: webView.url) {
            statusMessage = "页面已就绪；发送操作仍需本人确认"
        }
    }

    func pageDidFinish(_ webView: WKWebView) {
        guard self.webView === webView else { return }
        if NativeAgentWebActionPolicy.permitsAutomation(
            providerID: currentProviderID, url: webView.url) {
            statusMessage = "页面已就绪；发送操作仍需本人确认"
        } else {
            statusMessage = "请在服务商账号页面完成登录"
        }
    }

    func detach(_ view: WKWebView) {
        guard webView === view else { return }
        cancel()
        webView = nil
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        operationID = nil
        isSending = false
        statusMessage = "已停止等待；服务商页面中的生成可能仍在继续"
    }

    func send(prompt: String, providerID: String) {
        guard operation == nil, let webView else { return }
        do {
            try NativeAgentWebActionPolicy.validate(prompt: prompt)
        } catch {
            statusMessage = Self.describe(error)
            return
        }
        guard NativeAgentWebActionPolicy.permitsAutomation(
            providerID: providerID, url: webView.url) else {
            statusMessage = "当前页面不在该服务商的自动操作允许域名内；请返回账号主聊天页面"
            return
        }

        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        latestReply = ""
        isSending = true
        statusMessage = "正在检查服务商页面…"
        let currentOperationID = UUID()
        operationID = currentOperationID

        operation = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.operationID == currentOperationID {
                    self.operation = nil
                    self.operationID = nil
                    self.isSending = false
                }
            }
            do {
                let preflight = try await self.evaluate(
                    self.script(operation: "inspect", providerID: providerID),
                    in: webView)
                guard preflight["ok"] as? Bool == true else {
                    throw Self.pageError(preflight["code"] as? String)
                }

                let sent = try await self.evaluate(
                    self.script(operation: "send", providerID: providerID, prompt: trimmedPrompt),
                    in: webView)
                guard sent["ok"] as? Bool == true else {
                    throw Self.pageError(sent["code"] as? String)
                }
                let beforeCount = sent["beforeCount"] as? Int ?? 0
                self.statusMessage = "已发送；正在等待服务商生成回复…"

                var previous = ""
                var stableCount = 0
                for _ in 0..<90 {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    guard NativeAgentWebActionPolicy.permitsAutomation(
                        providerID: providerID, url: webView.url) else {
                        throw NativeAgentWebActionError.providerOriginMismatch
                    }
                    let snapshot = try await self.evaluate(
                        self.script(operation: "snapshot", providerID: providerID),
                        in: webView)
                    guard snapshot["ok"] as? Bool == true else {
                        throw Self.pageError(snapshot["code"] as? String)
                    }
                    let count = snapshot["responseCount"] as? Int ?? 0
                    let reply = (snapshot["latestText"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let generating = snapshot["isGenerating"] as? Bool ?? true
                    let isNew = !reply.isEmpty && count > beforeCount

                    if isNew && !generating && reply == previous {
                        stableCount += 1
                    } else {
                        stableCount = 0
                    }
                    previous = reply

                    if stableCount >= 2 {
                        self.latestReply = try NativeAgentWebActionPolicy.boundedReply(reply)
                        self.statusMessage = "已收到回复；内容仅保留在本机 Pack 窗口"
                        return
                    }
                }
                throw NSError(domain: "Pack.NativeAgentWeb", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "等待回复超时；请检查服务商页面"])
            } catch is CancellationError {
                // cancel() already published the correct local-wait status.
            } catch {
                if !Task.isCancelled {
                    self.statusMessage = Self.describe(error)
                }
            }
        }
    }

    private func evaluate(_ script: String, in webView: WKWebView) async throws -> [String: Any] {
        let value = try await webView.evaluateJavaScript(script)
        guard let result = value as? [String: Any] else {
            throw NSError(domain: "Pack.NativeAgentWeb", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "服务商页面返回了无法识别的结果"])
        }
        return result
    }

    private func script(operation: String, providerID: String, prompt: String? = nil) throws -> String {
        let config: [String: Any]
        switch providerID {
        case "chatgpt":
            config = [
                "origin": "https://chatgpt.com",
                "editorSelectors": ["#prompt-textarea", "[data-testid='prompt-textarea']"],
                "sendSelectors": ["button[data-testid='send-button']"],
                "responseSelectors": ["[data-message-author-role='assistant']"],
                "stopSelectors": ["button[data-testid='stop-button']"]
            ]
        case "gemini":
            config = [
                "origin": "https://gemini.google.com",
                "editorSelectors": ["rich-textarea [contenteditable='true']",
                                    "div[contenteditable='true'][role='textbox']",
                                    "textarea[aria-label*='prompt']"],
                "sendSelectors": ["button[aria-label*='Send message']",
                                  "button[aria-label*='发送']",
                                  "button[data-test-id='send-button']"],
                "responseSelectors": ["model-response", ".model-response-text",
                                      "[data-test-id='model-response']"],
                "stopSelectors": ["button[aria-label*='Stop']",
                                  "button[aria-label*='停止']"]
            ]
        default:
            throw NativeAgentWebActionError.unsupportedProvider
        }

        let configData = try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys])
        let configLiteral = String(decoding: configData, as: UTF8.self)
        let promptLiteral: String
        if let prompt {
            let data = try JSONSerialization.data(withJSONObject: prompt, options: [.fragmentsAllowed])
            promptLiteral = String(decoding: data, as: UTF8.self)
        } else {
            promptLiteral = "null"
        }

        return """
        (() => {
          const cfg = \(configLiteral);
          const operation = "\(operation)";
          const suppliedPrompt = \(promptLiteral);
          if (location.origin !== cfg.origin) {
            return {ok:false, code:"wrong_origin", origin:location.origin};
          }
          const deepQuery = (selector, root=document) => {
            const found = Array.from(root.querySelectorAll(selector));
            for (const node of root.querySelectorAll("*")) {
              if (node.shadowRoot) found.push(...deepQuery(selector, node.shadowRoot));
            }
            return Array.from(new Set(found));
          };
          const visible = node => {
            if (!node || !node.getClientRects().length) return false;
            const style = getComputedStyle(node);
            return style.display !== "none" && style.visibility !== "hidden";
          };
          const uniqueVisible = selectors => {
            for (const selector of selectors) {
              const found = deepQuery(selector).filter(visible);
              if (found.length > 1) return {ambiguous:true, node:null};
              if (found.length === 1) return {ambiguous:false, node:found[0]};
            }
            return {ambiguous:false, node:null};
          };
          const rawTextOf = node => typeof node?.value === "string"
            ? node.value : (node?.innerText || node?.textContent || "");
          const textOf = node => rawTextOf(node).replace(/\\u00a0/g, " ").trim();
          const responseNodes = () => {
            const candidates = Array.from(new Set(
              cfg.responseSelectors.flatMap(s => deepQuery(s)).filter(visible)
            ));
            return candidates.filter(node =>
              !candidates.some(other => other !== node && other.contains(node))
            );
          };
          const isGenerating = () => cfg.stopSelectors.some(selector =>
            deepQuery(selector).some(visible));
          const editorResult = uniqueVisible(cfg.editorSelectors);
          const sendResult = uniqueVisible(cfg.sendSelectors);
          if (editorResult.ambiguous || sendResult.ambiguous) {
            return {ok:false, code:"ambiguous_controls"};
          }

          if (operation === "inspect") {
            if (isGenerating()) return {ok:false, code:"provider_busy"};
            if (!editorResult.node) return {ok:false, code:"composer_not_found"};
            if (!sendResult.node) {
              return {ok:false, code:"send_control_not_found"};
            }
            return {ok:true, composerEmpty:!textOf(editorResult.node)};
          }

          if (operation === "send") {
            if (isGenerating()) return {ok:false, code:"provider_busy"};
            const editor = editorResult.node;
            const button = sendResult.node;
            if (!editor) return {ok:false, code:"composer_not_found"};
            if (!button) return {ok:false, code:"send_control_not_found"};
            if (rawTextOf(editor).length > 0) return {ok:false, code:"composer_not_empty"};
            if (typeof suppliedPrompt !== "string" || !suppliedPrompt.trim()) {
              return {ok:false, code:"empty_prompt"};
            }

            // Count response containers only. Never inspect prior conversation text.
            const beforeCount = responseNodes().length;
            editor.focus();
            if (editor.isContentEditable || editor.getAttribute("contenteditable") === "true") {
              const range = document.createRange();
              range.selectNodeContents(editor);
              const selection = window.getSelection();
              selection.removeAllRanges();
              selection.addRange(range);
              document.execCommand("insertText", false, suppliedPrompt);
              if (textOf(editor) !== suppliedPrompt.trim()) {
                editor.textContent = suppliedPrompt;
                editor.dispatchEvent(new InputEvent("input", {
                  bubbles:true, inputType:"insertText", data:suppliedPrompt
                }));
              }
            } else {
              const prototype = editor instanceof HTMLTextAreaElement
                ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
              const setter = Object.getOwnPropertyDescriptor(prototype, "value")?.set;
              if (!setter) return {ok:false, code:"composer_fill_failed"};
              setter.call(editor, suppliedPrompt);
              editor.dispatchEvent(new InputEvent("input", {
                bubbles:true, inputType:"insertText", data:suppliedPrompt
              }));
            }

            if (textOf(editor) !== suppliedPrompt.trim()) {
              return {ok:false, code:"composer_fill_failed"};
            }
            const readySend = uniqueVisible(cfg.sendSelectors);
            if (readySend.ambiguous) return {ok:false, code:"ambiguous_controls"};
            if (!readySend.node || readySend.node.disabled) {
              return {ok:false, code:"send_control_disabled"};
            }
            readySend.node.click();
            return {
              ok:true,
              beforeCount
            };
          }

          if (operation === "snapshot") {
            const items = responseNodes();
            return {
              ok:true,
              responseCount:items.length,
              latestText:textOf(items.at(-1)),
              isGenerating:isGenerating()
            };
          }
          return {ok:false, code:"unknown_operation"};
        })()
        """
    }

    private static func pageError(_ code: String?) -> Error {
        let message: String
        switch code {
        case "wrong_origin": message = "当前网页不是对应服务商的主聊天页面"
        case "ambiguous_controls": message = "页面中存在多个候选输入或发送控件，已停止以避免误操作"
        case "provider_busy": message = "服务商仍在生成上一条回复；请等待完成后再发送"
        case "composer_not_found": message = "没有找到可见的消息输入框"
        case "send_control_not_found": message = "没有找到发送按钮"
        case "send_control_disabled": message = "填写内容后发送按钮仍不可用；未点击发送"
        case "composer_not_empty": message = "服务商输入框已有草稿；为避免覆盖，请先手动清空"
        case "composer_fill_failed": message = "无法可靠地填写输入框，未发送消息"
        case "empty_prompt": message = "发送内容为空"
        default: message = "服务商页面结构不符合当前适配器要求，未继续操作"
        }
        return NSError(domain: "Pack.NativeAgentWeb", code: 3,
                       userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func describe(_ error: Error) -> String {
        guard let actionError = error as? NativeAgentWebActionError else {
            return error.localizedDescription
        }
        switch actionError {
        case .emptyPrompt:
            return "请输入要发送的内容"
        case .promptTooLarge:
            return "发送内容超过 16 KB 限制"
        case .replyTooLarge:
            return "服务商回复超过 64 KB 限制；未在 Pack 中保存"
        case .promptContainsControlCharacters:
            return "发送内容包含不支持的控制字符"
        case .unsupportedProvider:
            return "该服务商尚无自动对话适配器"
        case .providerOriginMismatch:
            return "页面已离开服务商主聊天域名；为安全起见已停止读取"
        case .invalidURL:
            return "服务商页面地址无效"
        }
    }
}
