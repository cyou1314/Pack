import Foundation
import Combine
import WebKit
import PackCore

@MainActor
final class AgentNativeWebController: ObservableObject {
    @Published private(set) var statusMessage = "等待服务商页面加载"
    @Published private(set) var latestReply = ""
    @Published private(set) var isSending = false
    @Published private(set) var hasPreparedDraft = false
    @Published private(set) var isClearingDraft = false
    @Published private(set) var dispatchOutcomeUncertain = false
    @Published private(set) var dispatchConfirmed = false
    @Published private(set) var isBindingConversation = false
    @Published private(set) var isExecutionJournalReady = false
    @Published private(set) var hasUncertainExecution = false

    var isBlockedByUncertainOutcome: Bool {
        hasUncertainExecution && !acknowledgedUncertainExecution
    }

    private var executionJournal: AgentExecutionJournal?
    private var executionProfileID: UUID?
    private var executionModelID = "native-account"
    private var acknowledgedUncertainExecution = false

    private struct PreparedDraft {
        let prompt: String
        let providerID: String
        let conversationKey: String
        let beforeUserCount: Int
        let dispatchMayHaveOccurred: Bool
    }

    private var preparedDraft: PreparedDraft?
    private weak var webView: WKWebView?
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    private var currentProviderID = ""

    func configure(profileID: UUID, modelID: String, journal: AgentExecutionJournal?) {
        executionProfileID = profileID
        executionModelID = modelID
        executionJournal = journal
        isExecutionJournalReady = false
        hasUncertainExecution = false
        latestReply = ""
        acknowledgedUncertainExecution = false
        guard let journal else {
            statusMessage = "本机执行账本不可用，已禁用网页自动发送"
            return
        }
        statusMessage = "正在读取本机执行账本…"
        Task { [weak self] in
            guard let self else { return }
            do {
                let records = try await journal.list(profileID: profileID, limit: 200)
                if let saved = records.first(where: {
                    $0.status == .succeeded && $0.response != nil
                }), let response = saved.response {
                    self.latestReply = response.text
                }
                self.hasUncertainExecution = try await journal.hasUncertainExecution(
                    profileID: profileID)
                self.isExecutionJournalReady = true
                if let webView = self.webView {
                    self.updateReadiness(for: webView)
                }
            } catch {
                self.isExecutionJournalReady = false
                self.statusMessage = "读取本机执行账本失败，已禁用网页自动发送：\(Self.describe(error))"
            }
        }
    }

    func acknowledgeUncertainExecutionAfterManualCheck() {
        guard hasUncertainExecution, isExecutionJournalReady else { return }
        acknowledgedUncertainExecution = true
        statusMessage = "已确认服务商侧记录；下一次发送会创建新的本机执行编号"
        if let webView { updateReadiness(for: webView) }
    }

    func attach(_ webView: WKWebView) {
        guard self.webView !== webView else { return }
        if isSending { cancel() }
        self.webView = webView
        updateReadiness(for: webView)
    }

    func setProviderID(_ providerID: String) {
        guard currentProviderID != providerID else { return }
        currentProviderID = providerID
        if isSending { cancel() }
        if let webView { updateReadiness(for: webView) }
    }

    func pageDidFinish(_ webView: WKWebView) {
        guard self.webView === webView, !isSending else { return }
        updateReadiness(for: webView)
    }

    private func updateReadiness(for webView: WKWebView) {
        guard isExecutionJournalReady else { return }
        if hasUncertainExecution && !acknowledgedUncertainExecution {
            statusMessage = "发现上次网页调用结果待核对；请检查服务商页面，不要自动重发"
            return
        }
        if webView.isLoading {
            statusMessage = "服务商页面正在加载"
        } else if NativeAgentWebActionPolicy.permitsAutomation(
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
        guard let operation else { return }
        operation.cancel()
        // Keep the operation owned until its in-flight WebKit evaluation returns.
        // This prevents a second send from racing a composer mutation whose result
        // has not yet been reconciled into preparedDraft.
        if isBindingConversation {
            statusMessage = "正在停止；新会话绑定将中止，请检查服务商页面"
        } else if dispatchConfirmed {
            statusMessage = "正在停止；消息已提交，服务商生成可能仍在继续"
        } else if preparedDraft?.dispatchMayHaveOccurred == true {
            statusMessage = "正在停止；发送动作可能已提交，请检查网页，不要重复发送"
        } else if preparedDraft != nil {
            statusMessage = "正在停止；网页输入框保留本次草稿，尚未自动发送"
        } else {
            statusMessage = "正在停止并确认网页操作是否已完成…"
        }
    }

    func send(prompt: String, providerID: String, profileID: UUID) {
        guard isExecutionJournalReady,
              let journal = executionJournal,
              executionProfileID == profileID else {
            statusMessage = "本机执行账本尚未就绪，已阻止网页发送"
            return
        }
        guard !isBlockedByUncertainOutcome else {
            statusMessage = "上次网页调用结果待核对；请先检查服务商页面并明确允许新调用"
            return
        }
        guard operation == nil, !isClearingDraft, let webView else {
            statusMessage = "网页会话尚未准备好"
            return
        }
        guard preparedDraft == nil else {
            statusMessage = "网页输入框已有未发送草稿；请清除或手动处理后再重试"
            return
        }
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
        dispatchOutcomeUncertain = false
        dispatchConfirmed = false
        isBindingConversation = false
        isSending = true
        statusMessage = "正在检查服务商页面…"
        let currentOperationID = UUID()
        operationID = currentOperationID
        let request = AgentChatRequest(
            messages: [AgentChatMessage(role: .user, text: trimmedPrompt)],
            maxOutputTokens: 1024)
        let executionModelID = self.executionModelID
        let allowUncertainRetry = self.acknowledgedUncertainExecution

        operation = Task { [weak self] in
            guard let self else { return }
            var dispatchMayHaveOccurred = false
            var dispatchWasConfirmed = false
            defer {
                if self.operationID == currentOperationID {
                    self.operation = nil
                    self.operationID = nil
                    self.isSending = false
                    self.isBindingConversation = false
                }
            }
            do {
                switch try await journal.prepare(
                    operationID: currentOperationID,
                    profileID: profileID,
                    providerID: providerID,
                    modelID: executionModelID,
                    request: request,
                    allowUncertainRetry: allowUncertainRetry) {
                case .recovered(let response):
                    self.latestReply = response.text
                    self.statusMessage = "已从本机执行记录恢复上次回复"
                    return
                case .dispatch:
                    break
                }

                let preflight = try await self.evaluate(
                    self.script(operation: "inspect", providerID: providerID),
                    in: webView)
                guard preflight["ok"] as? Bool == true else {
                    throw Self.pageError(preflight["code"] as? String)
                }

                try Task.checkCancellation()
                guard self.operationID == currentOperationID else {
                    throw CancellationError()
                }
                guard NativeAgentWebActionPolicy.permitsAutomation(
                    providerID: providerID, url: webView.url) else {
                    throw NativeAgentWebActionError.providerOriginMismatch
                }

                let expectedConversationKey = preflight["conversationKey"] as? String
                let prepared = try await self.evaluate(
                    self.script(operation: "prepare",
                                providerID: providerID,
                                prompt: trimmedPrompt,
                                expectedConversationKey: expectedConversationKey),
                    in: webView,
                    checkCancellationAfter: false)
                guard prepared["ok"] as? Bool == true else {
                    if Task.isCancelled {
                        self.statusMessage = "已停止等待；未能确认网页输入框状态，请检查服务商页面"
                        throw CancellationError()
                    }
                    throw Self.pageError(prepared["code"] as? String)
                }
                guard self.webView === webView,
                      self.currentProviderID == providerID,
                      NativeAgentWebActionPolicy.permitsAutomation(
                        providerID: providerID, url: webView.url) else {
                    throw CancellationError()
                }
                guard var conversationKey = prepared["conversationKey"] as? String else {
                    throw NSError(domain: "Pack.NativeAgentWeb", code: 4,
                                  userInfo: [NSLocalizedDescriptionKey: "无法绑定服务商会话"])
                }
                let beforeUserCount = prepared["beforeUserCount"] as? Int ?? 0
                let beforeResponseCount = prepared["beforeCount"] as? Int ?? 0
                self.preparedDraft = PreparedDraft(
                    prompt: trimmedPrompt,
                    providerID: providerID,
                    conversationKey: conversationKey,
                    beforeUserCount: beforeUserCount,
                    dispatchMayHaveOccurred: false)
                self.hasPreparedDraft = true
                self.statusMessage = "已填入网页输入框；正在等待发送按钮启用…"
                // The prepare script may have changed the page even if cancellation
                // arrived while WebKit was evaluating it. Record ownership first,
                // then honor cancellation before any readiness check or dispatch.
                if Task.isCancelled || self.operationID != currentOperationID {
                    self.statusMessage = "已停止等待；网页输入框保留本次草稿，尚未自动发送"
                    throw CancellationError()
                }

                var sendReady = false
                for _ in 0..<20 {
                    try Task.checkCancellation()
                    guard self.operationID == currentOperationID else {
                        throw CancellationError()
                    }
                    guard NativeAgentWebActionPolicy.permitsAutomation(
                        providerID: providerID, url: webView.url) else {
                        throw NativeAgentWebActionError.providerOriginMismatch
                    }
                    let readiness = try await self.evaluate(
                        self.script(operation: "ready",
                                    providerID: providerID,
                                    prompt: trimmedPrompt,
                                    beforeUserCount: beforeUserCount,
                                    expectedConversationKey: conversationKey),
                        in: webView)
                    guard readiness["ok"] as? Bool == true else {
                        throw Self.pageError(readiness["code"] as? String)
                    }
                    if readiness["ready"] as? Bool == true {
                        sendReady = true
                        break
                    }
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else {
                    throw CancellationError()
                }
                guard sendReady else {
                    try? await journal.markFailedBeforeDispatch(
                        currentOperationID, code: "native_send_not_ready")
                    self.statusMessage = "网页输入框已填入，但发送按钮未就绪；尚未发送。可手动发送，或清除网页草稿后重试"
                    return
                }

                // Re-check cancellation, operation ownership, origin, route,
                // composer contents and button readiness immediately before click.
                try Task.checkCancellation()
                guard self.operationID == currentOperationID else {
                    throw CancellationError()
                }
                guard NativeAgentWebActionPolicy.permitsAutomation(
                    providerID: providerID, url: webView.url) else {
                    throw NativeAgentWebActionError.providerOriginMismatch
                }
                try await journal.markDispatching(currentOperationID)
                try Task.checkCancellation()
                self.isBindingConversation = conversationKey.hasPrefix("new:")
                dispatchMayHaveOccurred = true
                self.dispatchOutcomeUncertain = true
                self.preparedDraft = PreparedDraft(
                    prompt: trimmedPrompt,
                    providerID: providerID,
                    conversationKey: conversationKey,
                    beforeUserCount: beforeUserCount,
                    dispatchMayHaveOccurred: true)
                let dispatched = try await self.evaluate(
                    self.script(operation: "dispatch",
                                providerID: providerID,
                                prompt: trimmedPrompt,
                                beforeUserCount: beforeUserCount,
                                expectedConversationKey: conversationKey),
                    in: webView,
                    checkCancellationAfter: false)
                guard dispatched["ok"] as? Bool == true else {
                    dispatchMayHaveOccurred = false
                    self.dispatchOutcomeUncertain = false
                    try? await journal.markFailed(
                        currentOperationID, code: "native_dispatch_rejected")
                    self.preparedDraft = PreparedDraft(
                        prompt: trimmedPrompt,
                        providerID: providerID,
                        conversationKey: conversationKey,
                        beforeUserCount: beforeUserCount,
                        dispatchMayHaveOccurred: false)
                    if Task.isCancelled { throw CancellationError() }
                    throw Self.pageError(dispatched["code"] as? String)
                }
                dispatchMayHaveOccurred = false
                dispatchWasConfirmed = true
                self.dispatchConfirmed = true
                self.dispatchOutcomeUncertain = false
                self.preparedDraft = nil
                self.hasPreparedDraft = false
                if let dispatchedKey = dispatched["conversationKey"] as? String,
                   !dispatchedKey.isEmpty, !dispatchedKey.hasPrefix("new:") {
                    conversationKey = dispatchedKey
                    self.isBindingConversation = false
                }
                try Task.checkCancellation()
                var boundConversationKey = conversationKey
                var allowNewConversation = conversationKey.hasPrefix("new:")
                var responseIdentity: String?
                self.statusMessage = "已发送；正在等待当前会话的新回复…"

                var previous = ""
                var stableCount = 0
                for _ in 0..<90 {
                    try Task.checkCancellation()
                    guard self.operationID == currentOperationID else {
                        throw CancellationError()
                    }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    try Task.checkCancellation()
                    guard NativeAgentWebActionPolicy.permitsAutomation(
                        providerID: providerID, url: webView.url) else {
                        throw NativeAgentWebActionError.providerOriginMismatch
                    }

                    if allowNewConversation {
                        let binding = try await self.evaluate(
                            self.script(operation: "bindConversation",
                                        providerID: providerID,
                                        beforeUserCount: beforeUserCount,
                                        expectedConversationKey: boundConversationKey,
                                        allowNewConversation: true),
                            in: webView)
                        guard binding["ok"] as? Bool == true else {
                            throw Self.pageError(binding["code"] as? String)
                        }
                        if binding["bound"] as? Bool == true,
                           let stableKey = binding["conversationKey"] as? String,
                           !stableKey.isEmpty, !stableKey.hasPrefix("new:") {
                            boundConversationKey = stableKey
                            allowNewConversation = false
                            self.isBindingConversation = false
                        } else {
                            continue
                        }
                    }

                    let snapshot = try await self.evaluate(
                        self.script(operation: "snapshot",
                                    providerID: providerID,
                                    prompt: trimmedPrompt,
                                    beforeUserCount: beforeUserCount,
                                    beforeCount: beforeResponseCount,
                                    expectedConversationKey: boundConversationKey,
                                    allowNewConversation: allowNewConversation,
                                    expectedResponseIdentity: responseIdentity),
                        in: webView)
                    guard snapshot["ok"] as? Bool == true else {
                        throw Self.pageError(snapshot["code"] as? String)
                    }

                    if let boundKey = snapshot["conversationKey"] as? String,
                       !boundKey.isEmpty {
                        boundConversationKey = boundKey
                    }
                    if snapshot["conversationBound"] as? Bool == true {
                        allowNewConversation = false
                    }
                    if let identity = snapshot["responseIdentity"] as? String,
                       !identity.isEmpty {
                        if let responseIdentity, responseIdentity != identity {
                            throw Self.pageError("response_changed")
                        }
                        responseIdentity = identity
                    }

                    guard snapshot["ready"] as? Bool == true else {
                        previous = ""
                        stableCount = 0
                        continue
                    }

                    let reply = (snapshot["latestText"] as? String ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let generating = snapshot["isGenerating"] as? Bool ?? true
                    if !reply.isEmpty && !generating && reply == previous {
                        stableCount += 1
                    } else {
                        stableCount = 0
                    }
                    previous = reply

                    if stableCount >= 2 {
                        let boundedReply = try NativeAgentWebActionPolicy.boundedReply(reply)
                        let savedResponse = AgentChatResponse(
                            providerID: providerID,
                            modelID: executionModelID,
                            text: boundedReply,
                            usage: AgentTokenUsage(inputTokens: nil, outputTokens: nil),
                            requestID: nil)
                        try await journal.markSucceeded(
                            currentOperationID, response: savedResponse)
                        self.latestReply = boundedReply
                        self.hasUncertainExecution = try await journal.hasUncertainExecution(
                            profileID: profileID)
                        if !self.hasUncertainExecution {
                            self.acknowledgedUncertainExecution = false
                        }
                        self.statusMessage = "已收到当前会话的新回复；内容已保存到本机执行账本"
                        return
                    }
                }
                throw NSError(domain: "Pack.NativeAgentWeb", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "等待当前会话回复超时；请检查服务商页面"])
            } catch is CancellationError {
                if dispatchMayHaveOccurred || dispatchWasConfirmed {
                    try? await journal.markOutcomeUnknown(
                        currentOperationID, code: "native_dispatch_cancelled_or_interrupted")
                    self.hasUncertainExecution = true
                    self.acknowledgedUncertainExecution = false
                } else if let record = try? await journal.record(currentOperationID) {
                    if record.status == .dispatching {
                        try? await journal.markCancelledBeforeTransport(currentOperationID)
                    } else if record.status == .prepared {
                        try? await journal.markCancelledBeforeDispatch(currentOperationID)
                    }
                }
                if self.operationID == currentOperationID {
                    if dispatchWasConfirmed {
                        self.statusMessage = "消息已发送；已停止 Pack 本机等待，服务商生成可能仍在继续"
                    } else if dispatchMayHaveOccurred {
                        self.statusMessage = "发送动作结果暂不可确认；请检查服务商页面，不要重复发送"
                    } else if self.preparedDraft != nil {
                        self.statusMessage = "已停止等待；网页输入框保留本次草稿，尚未自动发送"
                    } else {
                        self.statusMessage = "已停止等待；请检查服务商页面是否完成了输入操作"
                    }
                }
            } catch {
                if dispatchMayHaveOccurred || dispatchWasConfirmed {
                    try? await journal.markOutcomeUnknown(
                        currentOperationID, code: "native_dispatch_outcome_unknown")
                    self.hasUncertainExecution = true
                    self.acknowledgedUncertainExecution = false
                } else if let record = try? await journal.record(currentOperationID) {
                    if record.status == .dispatching {
                        try? await journal.markFailed(
                            currentOperationID, code: "native_pre_dispatch_error")
                    } else if record.status == .prepared {
                        try? await journal.markFailedBeforeDispatch(
                            currentOperationID, code: "native_preflight_failed")
                    }
                }
                if self.operationID == currentOperationID {
                    if dispatchMayHaveOccurred {
                        self.statusMessage = "发送动作结果暂不可确认；请检查服务商页面，不要重复发送"
                    } else if dispatchWasConfirmed {
                        self.statusMessage = "消息已发送，但等待回复失败：\(Self.describe(error))"
                    } else if Task.isCancelled {
                        self.statusMessage = self.preparedDraft != nil
                            ? "已停止等待；网页输入框保留本次草稿，尚未自动发送"
                            : "已停止等待；请检查服务商页面是否完成了输入操作"
                    } else {
                        self.statusMessage = Self.describe(error)
                    }
                }
            }
        }
    }

    func clearPreparedDraft() {
        guard operation == nil, !isClearingDraft,
              let draft = preparedDraft, let webView else { return }
        isClearingDraft = true
        Task { [weak self] in
            guard let self else { return }
            defer { self.isClearingDraft = false }
            do {
                let result = try await self.evaluate(
                    self.script(operation: "clearPrepared",
                                providerID: draft.providerID,
                                prompt: draft.prompt,
                                beforeUserCount: draft.beforeUserCount,
                                expectedConversationKey: draft.conversationKey,
                                dispatchMayHaveOccurred: draft.dispatchMayHaveOccurred),
                    in: webView)
                guard result["ok"] as? Bool == true else {
                    throw Self.pageError(result["code"] as? String)
                }
                self.preparedDraft = nil
                self.hasPreparedDraft = false
                self.dispatchOutcomeUncertain = false
                if result["alreadySent"] as? Bool == true {
                    self.statusMessage = "检测到本次消息已在服务商页面提交；未清除页面内容"
                } else if result["alreadyCleared"] as? Bool == true {
                    self.statusMessage = "检测到网页草稿已被清空；已解除重试锁"
                } else {
                    self.statusMessage = "已清除未发送的网页草稿"
                }
            } catch {
                self.statusMessage = Self.describe(error)
            }
        }
    }

    func confirmPreparedDraftHandledAfterManualCheck() {
        guard operation == nil, !isClearingDraft, preparedDraft != nil else { return }
        preparedDraft = nil
        hasPreparedDraft = false
        dispatchOutcomeUncertain = false
        statusMessage = "已按你的确认解除本机草稿锁；请确认网页输入框已清空后再重试"
    }

    private func evaluate(_ script: String,
                          in webView: WKWebView,
                          checkCancellationAfter: Bool = true) async throws -> [String: Any] {
        try Task.checkCancellation()
        let value = try await webView.evaluateJavaScript(script)
        if checkCancellationAfter {
            try Task.checkCancellation()
        }
        guard let result = value as? [String: Any] else {
            throw NSError(domain: "Pack.NativeAgentWeb", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "服务商页面返回了无法识别的结果"])
        }
        return result
    }

    private func script(operation: String,
                        providerID: String,
                        prompt: String? = nil,
                        beforeUserCount: Int? = nil,
                        beforeCount: Int? = nil,
                        expectedConversationKey: String? = nil,
                        allowNewConversation: Bool = false,
                        expectedResponseIdentity: String? = nil,
                        dispatchMayHaveOccurred: Bool = false) throws -> String {
        let config: [String: Any]
        switch providerID {
        case "chatgpt":
            config = [
                "providerID": providerID,
                "origin": "https://chatgpt.com",
                "editorSelectors": ["#prompt-textarea", "[data-testid='prompt-textarea']"],
                "sendSelectors": ["button[data-testid='send-button']"],
                "userSelectors": ["[data-message-author-role='user']"],
                "responseSelectors": ["[data-message-author-role='assistant']"],
                "stopSelectors": ["button[data-testid='stop-button']"]
            ]
        case "gemini":
            config = [
                "providerID": providerID,
                "origin": "https://gemini.google.com",
                "editorSelectors": ["rich-textarea [contenteditable='true']",
                                    "div[contenteditable='true'][role='textbox']",
                                    "textarea[aria-label*='prompt']"],
                "sendSelectors": ["button[aria-label*='Send message']",
                                  "button[aria-label*='发送']",
                                  "button[data-test-id='send-button']"],
                "userSelectors": ["user-query", ".user-query",
                                  "[data-test-id='user-query']"],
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
        var expected: [String: Any] = [
            "allowNewConversation": allowNewConversation,
            "dispatchMayHaveOccurred": dispatchMayHaveOccurred
        ]
        if let beforeUserCount { expected["beforeUserCount"] = beforeUserCount }
        if let beforeCount { expected["beforeCount"] = beforeCount }
        if let expectedConversationKey { expected["conversationKey"] = expectedConversationKey }
        if let expectedResponseIdentity { expected["responseIdentity"] = expectedResponseIdentity }
        let expectedData = try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys])
        let expectedLiteral = String(decoding: expectedData, as: UTF8.self)

        return """
        (() => {
          const cfg = \(configLiteral);
          const operation = "\(operation)";
          const suppliedPrompt = \(promptLiteral);
          const expected = \(expectedLiteral);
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
          const normalizeText = value => String(value || "")
            .replace(/\\u00a0/g, " ").replace(/\\r\\n?/g, "\\n").trim();
          const textOf = node => normalizeText(rawTextOf(node));
          const isDisabled = node => node?.disabled === true ||
            node?.getAttribute("aria-disabled") === "true";
          const outermostVisibleNodes = selectors => {
            const candidates = Array.from(new Set(
              selectors.flatMap(s => deepQuery(s)).filter(visible)
            ));
            return candidates.filter(node =>
              !candidates.some(other => other !== node && other.contains(node))
            );
          };
          const userNodes = () => outermostVisibleNodes(cfg.userSelectors);
          const responseNodes = () => outermostVisibleNodes(cfg.responseSelectors);
          const isGenerating = () => cfg.stopSelectors.some(selector =>
            deepQuery(selector).some(visible));
          const getConversationKey = () => {
            const route = location.pathname.replace(/\\/+$/, "") || "/";
            if (cfg.providerID === "chatgpt") {
              const match = route.match(/(?:^|\\/)c\\/([^/]+)/);
              return match ? "chatgpt:c:" + match[1] : "new:chatgpt:" + route;
            }
            if (cfg.providerID === "gemini") {
              const match = route.match(/(?:^|\\/)app\\/([^/]+)/);
              return match ? "gemini:app:" + match[1] : "new:gemini:" + route;
            }
            return "unknown:" + route;
          };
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
            return {ok:true, conversationKey:getConversationKey()};
          }

          if (operation === "prepare") {
            if (isGenerating()) return {ok:false, code:"provider_busy"};
            const editor = editorResult.node;
            if (!editor) return {ok:false, code:"composer_not_found"};
            if (!sendResult.node) return {ok:false, code:"send_control_not_found"};
            if (normalizeText(rawTextOf(editor))) return {ok:false, code:"composer_not_empty"};
            if (typeof suppliedPrompt !== "string" || !suppliedPrompt.trim()) {
              return {ok:false, code:"empty_prompt"};
            }
            const currentKey = getConversationKey();
            if (expected.conversationKey && currentKey !== expected.conversationKey) {
              return {ok:false, code:"conversation_changed"};
            }

            // Baselines are counts only; no previous message text is read.
            const beforeUserCount = userNodes().length;
            const beforeCount = responseNodes().length;
            editor.focus();
            if (editor.isContentEditable || editor.getAttribute("contenteditable") === "true") {
              const range = document.createRange();
              range.selectNodeContents(editor);
              const selection = window.getSelection();
              selection.removeAllRanges();
              selection.addRange(range);
              document.execCommand("insertText", false, suppliedPrompt);
              if (normalizeText(rawTextOf(editor)) !== normalizeText(suppliedPrompt)) {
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

            if (normalizeText(rawTextOf(editor)) !== normalizeText(suppliedPrompt)) {
              return {ok:false, code:"composer_fill_failed"};
            }
            return {ok:true, beforeUserCount, beforeCount, conversationKey:currentKey};
          }

          if (operation === "ready") {
            if (isGenerating()) return {ok:false, code:"provider_busy"};
            if (getConversationKey() !== expected.conversationKey) {
              return {ok:false, code:"conversation_changed"};
            }
            const editor = editorResult.node;
            if (!editor) return {ok:false, code:"composer_not_found"};
            if (normalizeText(rawTextOf(editor)) !== normalizeText(suppliedPrompt)) {
              return {ok:false, code:"composer_changed"};
            }
            const readySend = uniqueVisible(cfg.sendSelectors);
            if (readySend.ambiguous) return {ok:false, code:"ambiguous_controls"};
            if (!readySend.node) return {ok:false, code:"send_control_not_found"};
            return {ok:true, ready:!isDisabled(readySend.node)};
          }

          if (operation === "dispatch") {
            if (isGenerating()) return {ok:false, code:"provider_busy"};
            if (getConversationKey() !== expected.conversationKey) {
              return {ok:false, code:"conversation_changed"};
            }
            if (userNodes().length !== (expected.beforeUserCount || 0)) {
              return {ok:false, code:"conversation_changed"};
            }
            const editor = editorResult.node;
            if (!editor) return {ok:false, code:"composer_not_found"};
            if (normalizeText(rawTextOf(editor)) !== normalizeText(suppliedPrompt)) {
              return {ok:false, code:"composer_changed"};
            }
            const readySend = uniqueVisible(cfg.sendSelectors);
            if (readySend.ambiguous) return {ok:false, code:"ambiguous_controls"};
            if (!readySend.node) return {ok:false, code:"send_control_not_found"};
            if (isDisabled(readySend.node)) return {ok:false, code:"send_control_disabled"};
            readySend.node.click();
            return {ok:true, conversationKey:getConversationKey()};
          }

          if (operation === "clearPrepared") {
            const beforeUserCount = expected.beforeUserCount || 0;
            const expectedKey = String(expected.conversationKey || "");
            // Validate the route before enumerating or reading any message text.
            // A newly assigned route is not assumed to belong to this operation:
            // the user may have navigated elsewhere while the draft was pending.
            if (getConversationKey() !== expectedKey) {
              return {ok:false, code:"conversation_changed"};
            }
            const users = userNodes();
            const submittedPromptExists = users.slice(beforeUserCount).some(node =>
              normalizeText(textOf(node)) === normalizeText(suppliedPrompt));
            // A matching user message is proof that the prepared prompt was sent.
            if (submittedPromptExists) return {ok:true, alreadySent:true};
            // If the click evaluation was interrupted, never unlock a retry until
            // the exact submitted message appears or the user can verify the page.
            if (expected.dispatchMayHaveOccurred) {
              return {ok:false, code:"dispatch_uncertain"};
            }
            if (users.length !== beforeUserCount) {
              return {ok:false, code:"conversation_changed"};
            }

            const editor = editorResult.node;
            if (!editor) return {ok:false, code:"composer_not_found"};
            const currentComposer = normalizeText(rawTextOf(editor));
            if (!currentComposer) return {ok:true, alreadyCleared:true};
            if (currentComposer !== normalizeText(suppliedPrompt)) {
              return {ok:false, code:"composer_changed"};
            }
            if (editor.isContentEditable || editor.getAttribute("contenteditable") === "true") {
              editor.textContent = "";
              editor.dispatchEvent(new InputEvent("input", {
                bubbles:true, inputType:"deleteContentBackward", data:null
              }));
            } else {
              const prototype = editor instanceof HTMLTextAreaElement
                ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
              const setter = Object.getOwnPropertyDescriptor(prototype, "value")?.set;
              if (!setter) return {ok:false, code:"composer_clear_failed"};
              setter.call(editor, "");
              editor.dispatchEvent(new InputEvent("input", {
                bubbles:true, inputType:"deleteContentBackward", data:null
              }));
            }
            return {ok:true, cleared:true};
          }

          if (operation === "bindConversation") {
            const currentKey = getConversationKey();
            const expectedKey = String(expected.conversationKey || "");
            if (!expected.allowNewConversation || !expectedKey.startsWith("new:")) {
              return {ok:false, code:"conversation_changed"};
            }
            if (currentKey.startsWith("new:")) {
              return {ok:true, bound:false, conversationKey:expectedKey};
            }
            // Bind only from structural evidence. Do not read message text until
            // the stable route has been bound to this operation.
            const users = userNodes();
            const beforeUserCount = expected.beforeUserCount || 0;
            if (users.length <= beforeUserCount) {
              return {ok:true, bound:false, conversationKey:expectedKey};
            }
            if (users.length !== beforeUserCount + 1) {
              return {ok:false, code:"conversation_changed"};
            }
            return {ok:true, bound:true, conversationKey:currentKey};
          }

          if (operation === "snapshot") {
            const currentKey = getConversationKey();
            const boundConversationKey = String(expected.conversationKey || "");
            const beforeUserCount = expected.beforeUserCount || 0;
            const beforeCount = expected.beforeCount || 0;
            // Never enumerate or read user message text until the exact route
            // has been bound to this send operation.
            if (expected.allowNewConversation || currentKey !== boundConversationKey ||
                boundConversationKey.startsWith("new:")) {
              return {ok:false, code:"conversation_changed"};
            }
            const users = userNodes();
            const conversationBound = true;
            if (users.length <= beforeUserCount) {
              return {
                ok:true, ready:false,
                conversationKey:boundConversationKey,
                conversationBound
              };
            }
            if (users.length !== beforeUserCount + 1 ||
                normalizeText(textOf(users.at(-1))) !== normalizeText(suppliedPrompt)) {
              return {ok:false, code:"conversation_changed"};
            }

            const items = responseNodes();
            if (items.length <= beforeCount) {
              return {ok:true, ready:false, conversationKey:boundConversationKey, conversationBound};
            }
            const latestNode = items.at(-1);
            const responseIdentity = latestNode.getAttribute("data-message-id") ||
              latestNode.getAttribute("data-id") || latestNode.id || "index:" + (items.length - 1);
            if (expected.responseIdentity && responseIdentity !== expected.responseIdentity) {
              return {ok:false, code:"response_changed"};
            }
            const latestText = textOf(latestNode);
            if (!latestText) {
              return {ok:true, ready:false, conversationKey:boundConversationKey, conversationBound:true};
            }
            return {
              ok:true,
              ready:true,
              conversationKey:boundConversationKey,
              conversationBound:true,
              responseIdentity,
              responseCount:items.length,
              latestText,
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
        case "conversation_changed": message = "当前会话已切换或新增了其他消息；为避免串读，已停止"
        case "conversation_id_unavailable": message = "服务商没有提供可验证的新会话标识；已停止读取"
        case "response_changed": message = "当前助手回复标识发生变化；为避免读取错误内容，已停止"
        case "composer_not_found": message = "没有找到可见的消息输入框"
        case "send_control_not_found": message = "没有找到发送按钮"
        case "send_control_disabled": message = "填写内容后发送按钮仍不可用；未点击发送"
        case "composer_not_empty": message = "服务商输入框已有草稿；为避免覆盖，请先手动清空"
        case "composer_changed": message = "服务商输入框内容已变化；为避免误发送，已停止"
        case "composer_clear_failed": message = "无法可靠地清除网页草稿，请在服务商页面手动清除"
        case "dispatch_uncertain": message = "发送动作结果暂不可确认；请检查服务商页面，稍后重试检查，不要重复发送"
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
