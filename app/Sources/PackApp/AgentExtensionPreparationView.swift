import SwiftUI
import PackCore

@MainActor
struct AgentExtensionPreparationEditor: View {
    @Binding var steps: [AgentExtensionPreparationStep]
    let githubEnabled: Bool
    @State private var orderMessage = ""

    var body: some View {
        Section("资料与确认步骤") {
            ForEach($steps) { $step in
                let id = step.id
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("步骤名称", text: $step.label)
                        Button("上移") { moveUp(id) }.disabled(steps.first?.id == id)
                        Button("删除", role: .destructive) {
                            steps.removeAll { $0.id == id }
                            steps.removeUnavailableUpstreamReferences()
                            orderMessage = ""
                        }.disabled(step.kind == .github && steps.count > 1)
                    }
                    switch step.kind {
                    case .github:
                        Text("从上方配置的仓库读取 PR").font(.caption)
                    case .assemble:
                        let prior = steps.prefix { $0.id != id }.filter { $0.kind != .confirm }
                        ForEach(prior) { input in
                            Toggle("使用「\(input.label)」的输出", isOn: Binding(
                                get: { step.upstreamIDs?.contains(input.id) == true },
                                set: { selected in
                                    var saved = Set(step.upstreamIDs ?? [])
                                    if selected { saved.insert(input.id) } else { saved.remove(input.id) }
                                    step.upstreamIDs = prior.map(\.id).filter { saved.contains($0) }
                                }))
                        }
                        if prior.isEmpty {
                            Text("请先添加一个读取资料的步骤。").font(.caption)
                        } else if step.upstreamIDs?.isEmpty != false {
                            Text("请选择至少一个上游输出。").font(.caption)
                        }
                    case .confirm:
                        Text("审阅前面已收集的资料，再继续运行。").font(.caption)
                    case .mcp:
                        TextField("MCP 公网 HTTPS 地址", text: Binding(
                            get: { step.resource?.endpoint ?? "" }, set: { step.resource?.endpoint = $0 }))
                        TextField("允许读取的资源 URI", text: Binding(
                            get: { step.resource?.resourceURI ?? "" }, set: { step.resource?.resourceURI = $0 }))
                        Text("地址和资源标识会随定义提交到 GitHub。读取凭证在运行时单独填写。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.buttonStyle(.borderless)
            }
            Menu("添加步骤") {
                Button("读取 MCP 文本资源") { append(.mcp, label: "MCP 资料") }
                Button("汇总上游资料") { append(.assemble, label: "汇总资料") }
                Button("人工确认") { append(.confirm, label: "核对资料") }
            }.disabled(steps.count >= 5)
            if !orderMessage.isEmpty { Text(orderMessage).font(.caption).foregroundStyle(.secondary) }
            Text("完成这些步骤后，资料会进入现有 Agent 审批。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func moveUp(_ id: UUID) {
        orderMessage = steps.movePreparationUp(id) ? "" : "顺序变动会打断上游引用。请先调整汇总步骤使用的输出。"
    }

    private func append(_ kind: AgentExtensionPreparationStep.Kind, label: String) {
        if steps.isEmpty, githubEnabled {
            steps.append(.init(kind: .github, label: "GitHub PR 资料"))
        }
        guard steps.count < 5 else { return }
        steps.append(.init(kind: kind, label: label))
    }
}

@MainActor
struct AgentExtensionPreparationView: View {
    let plan: AgentExtensionPreparationPlan
    @Binding var run: AgentExtensionPreparationRun?
    @State private var token = ""
    @State private var active: UUID?
    @State private var readTask: Task<Void, Never>?
    @State private var failedStep: UUID?
    @State private var message = ""

    var body: some View {
        GroupBox("运行步骤") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                    if let run, run.plan == plan, index < run.outputs.count {
                        DisclosureGroup(step.label) {
                            Text(verbatim: run.outputs[index]).textSelection(.enabled)
                                .font(.caption)
                            Button("从这一步重来") { restart(step.id) }.disabled(active != nil)
                        }
                    } else if run?.nextStep?.id == step.id {
                        nextStep(step)
                    } else {
                        Text(step.label).foregroundStyle(.secondary)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { updatePlan() }
        .onChange(of: plan) { _, _ in updatePlan() }
        .onChange(of: run?.plan) { _, current in if current == nil { updatePlan() } }
        .onDisappear { cancelRead() }
    }

    private func nextStep(_ step: AgentExtensionPreparationPlan.Step) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(step.label).bold()
            switch step.action {
            case .mcp(let scope):
                Text(verbatim: scope.endpoint).textSelection(.enabled).font(.caption)
                Text(verbatim: scope.resourceURI).textSelection(.enabled).font(.caption)
                SecureField("MCP Bearer 凭证（需要时填写）", text: $token)
                    .disabled(active != nil)
            case .github(let request):
                Text(verbatim: request.pullRequestURL).font(.caption).textSelection(.enabled)
            case .assemble(let ids):
                Text("汇总 \(ids.count) 个已完成步骤的输出。").font(.caption)
            case .confirm:
                Text("展开已完成的步骤审阅资料。").font(.caption)
            }
            HStack {
                Button(buttonTitle(step)) { advance(step) }.disabled(active != nil)
                if active != nil { Button("停止读取") { cancelRead() } }
            }
            if failedStep == step.id, !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func buttonTitle(_ step: AgentExtensionPreparationPlan.Step) -> String {
        if active != nil { return "正在运行…" }
        if failedStep == step.id { return "重试这一步" }
        switch step.action {
        case .confirm: return "确认并继续"
        case .assemble: return "汇总并预览"
        default: return "读取并预览"
        }
    }

    private func updatePlan() {
        guard run?.plan != plan else { return }
        cancelRead()
        run = .init(plan: plan)
        failedStep = nil
        token = ""
        message = ""
    }

    private func restart(_ id: UUID) {
        guard var restarted = run, restarted.plan == plan else { return }
        cancelRead()
        restarted.restart(at: id)
        run = restarted
        token = ""
        failedStep = nil
        message = ""
    }

    private func cancelRead() {
        active = nil
        readTask?.cancel()
        readTask = nil
        token = ""
    }

    private func advance(_ step: AgentExtensionPreparationPlan.Step) {
        guard active == nil, let run, run.plan == plan, run.nextStep?.id == step.id else { return }
        let operation = UUID()
        let access = token
        token = ""
        active = operation
        failedStep = nil
        message = ""
        readTask = Task {
            await perform(step, operation: operation, token: access, upstream: run.completedEvidence)
        }
    }

    private func perform(_ step: AgentExtensionPreparationPlan.Step, operation: UUID,
                         token: String, upstream: [UUID: String]) async {
        defer {
            if active == operation {
                active = nil
                readTask = nil
            }
        }
        do {
            let text = try await AgentExtensionPreparationClient().run(step, token: token, upstream: upstream)
            guard active == operation, var current = self.run, current.plan == plan, !Task.isCancelled else { return }
            try current.finish(id: step.id, output: text)
            self.run = current
        } catch {
            guard active == operation, !Task.isCancelled else { return }
            failedStep = step.id
            if let preparationError = error as? AgentExtensionPreparationError,
               case .evidenceTooLarge(let limit) = preparationError {
                message = "此步骤输出超过 \(limit) 字节。请减少汇总来源或缩短原资料。"
                return
            }
            switch error as? AgentMCPResourceError {
            case .unauthorized: message = "服务拒绝读取。请核对凭证和资源权限。"
            case .unsupportedProtocol: message = "服务暂不支持此连接器需要的资源读取协议。"
            case .responseTooLarge: message = "资源响应超过读取上限。"
            case .timedOut: message = "MCP 读取超过 30 秒，已停止。"
            case .incompleteEvent: message = "MCP 服务在事件结束前断开。请核对服务端的 SSE 响应。"
            case .addressNotPublic: message = "此域名未解析到可用的公网地址。请核对服务地址。"
            default:
                message = (error as? AgentGitHubReviewError) == .pullRequestChanged
                    ? "PR 版本已变化，请重新读取这一步。" : "读取失败。前面完成的步骤仍可继续使用。"
            }
        }
    }
}
