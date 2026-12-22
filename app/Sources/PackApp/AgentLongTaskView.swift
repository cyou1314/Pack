import AppKit
import Network
import PackCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AgentLongTaskAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AgentLongTaskService.shared.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@MainActor
final class AgentLongTaskService: ObservableObject {
    static let shared = AgentLongTaskService()

    @Published private(set) var queue: AgentLongTaskQueue?
    @Published private(set) var error = ""
    private let network = NWPathMonitor()
    private var connecting: Task<Void, Never>?
    private var starting = false

    func start() {
        guard AgentCollaborationViewModel.executionOptedIn, queue == nil, !starting else { return }
        starting = true
        error = ""
        Task {
            defer { starting = false }
            do {
                let queue = try AgentManagementModel.shared.longTaskServices()
                await queue.restore()
                self.queue = queue
                network.pathUpdateHandler = { [weak self] _ in
                    Task { @MainActor in self?.updateNetwork(queue) }
                }
                network.start(queue: DispatchQueue(label: "com.cyou.pack.long-task.network"))
            } catch {
                self.error = "任务队列无法打开。请核对存储权限，或退出占用同一工作区的另一份 Pack 后重试。"
            }
        }
    }

    private func updateNetwork(_ queue: AgentLongTaskQueue) {
        connecting?.cancel()
        let connected = network.currentPath.status == .satisfied
        connecting = Task {
            if connected {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
            }
            await queue.setOnline(connected)
        }
    }
}

@MainActor
struct AgentLongTaskView: View {
    @ObservedObject private var service = AgentLongTaskService.shared
    @State private var jobs: [AgentLongTaskSnapshot] = []
    @State private var selection: UUID?
    @State private var delivery: AgentLongTaskDelivery?
    // Which task the interface shows and how often the selection changed.
    // Every asynchronous operation captures this when it starts, so an
    // outcome from another task or from before a switch never lands here.
    @State private var selectionGate = AgentLongTaskSelectionGate()
    // The context of the export whose save panel is open, so its failure
    // message belongs to the task the export was started for.
    @State private var exportContext: AgentLongTaskOperationContext?
    @State private var showCreate = false
    @State private var error = ""
    @State private var newBudget = ""
    @State private var confirmation: Action?
    @State private var preview: ResultPreview?
    @State private var report: AgentLongTaskReportDocument?
    @State private var showExport = false

    private enum Action: String, Identifiable {
        case skip, finish, increase, renew
        var id: String { rawValue }
        var label: String {
            switch self {
            case .skip: return "记录缺项，跳过这一项"
            case .finish: return "结束任务，保留部分成果"
            case .increase: return "批准新预算并继续"
            case .renew: return "重新授权执行时间并继续"
            }
        }
        var detail: String {
            switch self {
            case .skip: return "跳过不会重发这一项，也不会释放已有预留。继续处理剩余资料需另行操作，可能产生费用。"
            case .finish: return "结束后不会续跑。交付单会保留已有结果、待核对记录和未发送项。"
            case .increase: return "之前的费用和未核对的预留都计入新上限。"
            case .renew: return "沿用原 Agent、费率、资料和任务编号。"
            }
        }
    }

    private struct ResultPreview: Identifiable {
        let id: UUID
        let source: String
        let text: String
    }

    private var selected: AgentLongTaskSnapshot? { jobs.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if selected != nil { Label("任务交付单", systemImage: "doc.text").font(.headline) }
                Spacer()
                Button("新建长任务…") { showCreate = true }
                    .disabled(service.queue == nil)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if !service.error.isEmpty {
                Text(service.error).foregroundStyle(.red)
                Button("重试打开") { service.start() }
            }
            if jobs.isEmpty {
                ContentUnavailableView("还没有长任务", systemImage: "list.bullet.clipboard",
                    description: Text("选择官方 API Agent，导入资料并审阅每项请求及总预算。"))
            } else {
                HSplitView {
                    List(jobs, selection: $selection) { job in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(job.title).lineLimit(1)
                            // No row reads the disk on its own: it only uses
                            // the sheet already loaded for the selected task.
                            Text(status(job, sheet: sheet(for: job)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(job.id)
                    }
                    .frame(minWidth: 175, idealWidth: 200, maxWidth: 260)
                    if let selected, let queue = service.queue {
                        detail(selected, queue: queue)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            }
        }
        .padding(16)
        .task(id: service.queue != nil) {
            service.start()
            guard let queue = service.queue else { return }
            let stream = await queue.changes()
            for await _ in stream {
                guard !Task.isCancelled else { break }
                jobs = await queue.snapshots()
                if selection == nil { selection = jobs.first?.id }
            }
        }
        .onChange(of: selection) { _, newValue in
            selectionGate.select(newValue)
            newBudget = ""
            confirmation = nil
            error = ""
        }
        .task(id: selected) {
            delivery = nil
            guard let job = selected, let queue = service.queue else { return }
            do {
                let sheet = try await queue.delivery(job.id)
                if !Task.isCancelled, sheet.snapshot == selected { delivery = sheet }
            } catch {
                if !Task.isCancelled, job == selected { self.error = Self.describe(error) }
            }
        }
        .sheet(isPresented: $showCreate) {
            if let queue = service.queue {
                AgentLongTaskCreateView(queue: queue) { selection = $0; showCreate = false }
            }
        }
        .sheet(item: $preview) { result in
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(result.source).font(.headline)
                    Spacer()
                    Button("关闭") { preview = nil }
                }
                ScrollView {
                    Text(verbatim: result.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(18)
            .frame(minWidth: 620, minHeight: 420)
        }
        .fileExporter(isPresented: $showExport, document: report,
                      contentType: AgentLongTaskReportDocument.type, defaultFilename: "Pack-任务交付单.md") { result in
            if case .failure = result, let context = exportContext, selectionGate.accepts(context) {
                error = "交付单导出失败。请检查保存位置后重试。"
            }
        }
    }

    /// The loaded sheet only counts for the exact snapshot it was read for.
    private func sheet(for job: AgentLongTaskSnapshot) -> AgentLongTaskDelivery? {
        delivery?.snapshot == job ? delivery : nil
    }

    /// Re-reads the delivery state of `jobID` after a result turned out to be
    /// missing, corrupt or unreadable. It replaces the sheet on screen only
    /// while the task and the selection generation that asked for it are
    /// still current, and it never retries the failed operation.
    @MainActor
    private func reloadDelivery(_ jobID: UUID, queue: AgentLongTaskQueue) async {
        let context = selectionGate.context(for: jobID)
        do {
            let sheet = try await queue.delivery(jobID)
            guard selectionGate.accepts(context) else { return }
            delivery = sheet
        } catch {
            guard selectionGate.accepts(context) else { return }
            delivery = nil // Nothing could be checked: show the task unchecked.
        }
    }

    private func detail(_ job: AgentLongTaskSnapshot, queue: AgentLongTaskQueue) -> some View {
        let sheet = sheet(for: job)
        return VStack(alignment: .leading, spacing: 10) {
            Text(job.title).font(.title2).lineLimit(2)
            Text(job.profileName + " · " + status(job, sheet: sheet)).foregroundStyle(.secondary)
            ProgressView(value: Double(job.completed), total: Double(job.items.count))
                .accessibilityLabel("已完成 \(job.completed) 项，共 \(job.items.count) 项")
            if let sheet {
                Text(sheet.summary).font(.headline)
                Text(sheet.next)
                Text(sheet.budget).font(.caption).foregroundStyle(.secondary)
            } else {
                Text("正在核对任务记录…").foregroundStyle(.secondary)
            }
            Text("截止 \(job.deadline.formatted(date: .abbreviated, time: .shortened)) · \(job.id.uuidString)")
                .font(.caption2).textSelection(.enabled).foregroundStyle(.secondary)
            controls(job, queue: queue)
            if let sheet {
                List(sheet.items) { item in
                    deliveryRow(item, job: job, sheet: sheet, queue: queue)
                }
            }
        }
        .padding(.leading, 12)
    }

    private func deliveryRow(_ item: AgentLongTaskDelivery.Item, job: AgentLongTaskSnapshot,
                             sheet: AgentLongTaskDelivery, queue: AgentLongTaskQueue) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(item.number). \(item.source)").lineLimit(2)
                Text((item.state == .omitted ? "已跳过 · " : "") + item.detail)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            if item.state == .completed {
                Button("查看结果") {
                    let context = selectionGate.context(for: job.id)
                    run({
                        let result = try await queue.result(jobID: job.id, stepID: item.id)
                        guard selectionGate.accepts(context) else { return }
                        preview = .init(id: item.id, source: item.source, text: result.text)
                    }, describe: { failure in
                        Self.describe(failure, item: item, sheet: sheet)
                    }, context: context, recheck: { await reloadDelivery(job.id, queue: queue) })
                }
            } else if item.evidence == .active {
                ProgressView().controlSize(.small).accessibilityLabel("处理中")
            }
        }
    }

    private func controls(_ job: AgentLongTaskSnapshot, queue: AgentLongTaskQueue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !job.restoredReadOnly {
                    switch job.phase {
                    case .queued:
                        Button(job.inFlight == nil ? "暂停" : "完成当前项后暂停") {
                            run({ try await queue.pause(job.id) }, context: selectionGate.context(for: job.id))
                        }
                    case .paused, .blocked, .expired:
                        Button(job.deadline <= Date() ? "续期…" : "继续") {
                            if job.deadline <= Date() { confirmation = .renew }
                            else {
                                run({ try await queue.resume(job.id) },
                                    context: selectionGate.context(for: job.id))
                            }
                        }
                        .disabled(job.inFlight != nil)
                    case .budget:
                        TextField("新的总预算（美元）", text: $newBudget).frame(width: 140)
                        Button("续批预算…") { confirmation = .increase }
                            .disabled(Self.parseBudget(newBudget).map { $0 <= job.budgetMicrosUSD } ?? true)
                    case .needsReview:
                        Button("处理当前项…") { confirmation = .skip }
                    case .finished:
                        EmptyView()
                    }
                }
                if job.phase != .queued && job.phase != .finished {
                    Button("结束并保留…") { confirmation = .finish }
                        .disabled(job.inFlight != nil)
                }
                Spacer()
                Button("导出交付单…") {
                    let context = selectionGate.context(for: job.id)
                    let started = sheet(for: job)
                    run({
                        let text = try await queue.report(job.id)
                        guard selectionGate.accepts(context) else { return }
                        exportContext = context
                        report = .init(text: text)
                        showExport = true
                    }, describe: { failure in
                        Self.describe(failure, item: nil, sheet: started)
                    }, context: context, recheck: { await reloadDelivery(job.id, queue: queue) })
                }
            }
            if job.restoredReadOnly && job.phase != .finished {
                Text("从备份恢复的任务仅保留记录，不能在这台 Mac 继续执行。你仍可查看、结束或导出。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if job.phase == .blocked {
                Text("请核对 Agent 仍使用原模型，凭证有效，工作区可写。恢复存储后可重开 Pack。")
                    .font(.caption)
            } else if job.phase == .paused && job.inFlight != nil {
                Text("正在保存当前项，随后保持暂停。").font(.caption)
            }
        }
        .confirmationDialog(confirmation?.label ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.label, role: action == .finish ? .destructive : nil) {
                let budget = Self.parseBudget(newBudget)
                let context = selectionGate.context(for: job.id)
                run({
                    switch action {
                    case .skip: try await queue.skipUncertain(job.id)
                    case .finish: try await queue.finishPartial(job.id)
                    case .increase:
                        guard let budget else { throw AgentLongTaskError.budgetOutsideProfile }
                        try await queue.resume(job.id, newBudget: budget, renewDeadline: job.deadline <= Date())
                        if selectionGate.accepts(context) { newBudget = "" }
                    case .renew: try await queue.resume(job.id, renewDeadline: true)
                    }
                }, context: context)
            }
            Button("返回", role: .cancel) {}
        } message: { action in
            if action == .increase, let budget = Self.parseBudget(newBudget) {
                Text(action.detail + " 新的总上限为 " + Self.dollars(budget)
                    + (job.deadline <= Date() ? "，同时重新授权执行时间。" : "。"))
            } else { Text(action.detail) }
        }
    }

    /// Runs one operation. `context` is the task and the selection generation
    /// the operation started in: an outcome from another task, or from before
    /// a selection change, never reaches the interface. `recheck` re-reads
    /// the delivery state when a stored result could not be read or verified;
    /// it never retries the operation itself.
    private func run(_ work: @escaping @MainActor () async throws -> Void,
                     describe: @escaping @MainActor (Error) -> String = { AgentLongTaskView.describe($0) },
                     context: AgentLongTaskOperationContext? = nil,
                     recheck: (@MainActor () async -> Void)? = nil) {
        Task { @MainActor in
            if context.map({ selectionGate.accepts($0) }) ?? true { error = "" }
            do { try await work() }
            catch {
                if let context, !selectionGate.accepts(context) { return }
                self.error = describe(error)
                if (error as? AgentLongTaskError)?.requiresDeliveryRecheck == true, let recheck {
                    await recheck()
                }
            }
        }
    }

    private func status(_ job: AgentLongTaskSnapshot, sheet: AgentLongTaskDelivery? = nil) -> String {
        if job.waitingForNetwork { return "等待联网" }
        if let retry = job.retryAfter { return "等待钥匙串 · \(retry.formatted(date: .omitted, time: .standard)) 重试" }
        switch job.phase {
        case .queued: return job.inFlight == nil ? "排队中" : "处理中"
        case .paused: return "已暂停"
        case .budget: return "预算待续批"
        case .needsReview: return "等待手动处理"
        case .blocked: return "等待配置或存储恢复"
        case .expired: return "等待重新授权时间"
        case .finished:
            // Completion is never claimed from the queue record alone: a
            // sheet loaded for this exact snapshot has to prove every result.
            return (job.finishedStatus(sheet: sheet) ?? .resultsNeedCheck).text
        }
    }

    fileprivate static func parseBudget(_ value: String) -> Int64? {
        let fields = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(fields.count), fields[0].utf8.count <= 9,
              fields.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let dollars = Int64(fields[0]) else { return nil }
        let fraction = fields.count == 2 ? String(fields[1]) : ""
        guard fraction.utf8.count <= 6,
              let micros = Int64(fraction + String(repeating: "0", count: 6 - fraction.utf8.count)) else { return nil }
        let result = dollars * 1_000_000 + micros
        return result > 0 ? result : nil
    }

    fileprivate static func dollars(_ micros: Int64) -> String {
        String(format: "$%.6f", Double(micros) / 1_000_000)
    }

    fileprivate static func describe(_ error: Error) -> String {
        switch error {
        case AgentLongTaskError.invalidInput: return "请检查标题、指令及资料大小。每项最多 48 KiB，全批最多 50 项、1 MiB。"
        case AgentLongTaskError.unavailablePricing: return "当前模型缺少可用费率。请在 Agent 设置中检查模型计价目录。"
        case AgentLongTaskError.unavailableProfile: return "请选择仍启用文本对话的 OpenAI 或 Gemini 官方 API Agent。"
        case AgentLongTaskError.budgetOutsideProfile: return "请确认总预算覆盖单次预留，且在 Agent 的单任务上限内。"
        case AgentLongTaskError.capacity: return "长任务记录或资料已达容量上限。"
        case AgentLongTaskError.storage, AgentLongTaskError.checkpointUnavailable:
            return "任务资料或结果暂时无法读取。请核对工作区后重新打开 Pack。"
        case AgentLongTaskError.stateChanged: return "任务状态或 Agent 配置已变化。请回到任务板核对后重试。"
        default: return AgentManagementModel.describe(error)
        }
    }

    /// Wording for a failed read or export, built only from the task context
    /// captured when the operation started, never from whatever the interface
    /// shows by the time it fails.
    fileprivate static func describe(_ error: Error, item: AgentLongTaskDelivery.Item?,
                                     sheet: AgentLongTaskDelivery?) -> String {
        if case AgentLongTaskError.checkpointUnavailable = error {
            if let item, sheet?.items.first(where: { $0.id == item.id })?.evidence == .resultUnavailable {
                return "第 \(item.number) 项成果缺失或损坏，无法读取或校验；不会重发，请人工核对。"
            }
            if sheet?.items.contains(where: { $0.evidence == .resultUnavailable }) == true {
                return "有成果缺失或损坏，不能导出完整交付单。请核对工作区后重新打开 Pack。"
            }
        }
        return describe(error)
    }
}

@MainActor
private struct AgentLongTaskCreateView: View {
    let queue: AgentLongTaskQueue
    let didStart: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var agents = AgentManagementModel.shared
    @State private var title = ""
    @State private var instruction = ""
    @State private var profileID: UUID?
    @State private var budget = "0.50"
    @State private var hours = 8
    @State private var inputs: [AgentLongTaskInput] = []
    @State private var source = ""
    @State private var text = ""
    @State private var importing = false
    @State private var review: AgentLongTaskReview?
    @State private var busy = false
    @State private var error = ""

    private var profiles: [AgentProfile] {
        agents.profiles.filter {
            $0.mode == .officialAPI && ["openai", "gemini-api"].contains($0.providerID)
                && $0.enabledCapabilities.contains(.chat) && agents.credentialAvailability[$0.id] == .available
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(review == nil ? "新建长任务" : "审阅并批准长任务").font(.headline)
                Spacer()
                Button("取消") { dismiss() }.disabled(busy)
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let review { approval(review) }
                    else { form }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(minWidth: 670, minHeight: 560)
        .interactiveDismissDisabled(busy)
        .task {
            await agents.refresh()
            if profileID == nil { profileID = profiles.first?.id }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [
            .plainText, UTType(filenameExtension: "md") ?? .plainText
        ], allowsMultipleSelection: true) { result in
            do {
                error = ""
                let urls = try result.get()
                guard urls.count + inputs.count <= AgentLongTaskInput.maximumItems else {
                    throw AgentLongTaskError.invalidInput
                }
                try add(urls.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .map(Self.readInput))
            } catch { self.error = "导入失败。请选择 UTF-8 的 TXT 或 Markdown 文件，核对单项及整批大小。" }
        }
    }

    private var form: some View {
        Group {
            TextField("任务标题", text: $title)
            Picker("执行 Agent", selection: $profileID) {
                Text("选择已配置 API Key 的 Agent").tag(UUID?.none)
                ForEach(profiles) { profile in Text(profile.displayName).tag(Optional(profile.id)) }
            }
            HStack {
                TextField("总预算（美元）", text: $budget)
                Picker("最长运行时间", selection: $hours) {
                    ForEach([2, 8, 24], id: \.self) { Text("\($0) 小时").tag($0) }
                }
            }
            Text("每项都使用的指令")
            TextEditor(text: $instruction).frame(height: 68).border(.quaternary)
                .accessibilityLabel("每项都使用的指令")
            HStack {
                Text("资料 \(inputs.count) / \(AgentLongTaskInput.maximumItems)")
                Spacer()
                Button("导入 TXT / Markdown…") { importing = true }
                    .disabled(inputs.count >= AgentLongTaskInput.maximumItems)
            }
            ForEach(inputs.indices, id: \.self) { index in
                HStack {
                    Text(inputs[index].name)
                    Spacer()
                    Button("移除") { inputs.remove(at: index) }
                }
            }
            TextField("粘贴项的来源名称", text: $source)
            TextEditor(text: $text).frame(height: 65).border(.quaternary)
                .accessibilityLabel("粘贴的资料内容")
            HStack {
                Button("添加这项资料") {
                    do { try add([.init(name: source, text: text)]); source = ""; text = ""; error = "" }
                    catch { self.error = AgentLongTaskView.describe(error) }
                }
                .disabled(source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer()
                Button("审阅请求与预算") {
                    guard let profileID, let micros = AgentLongTaskView.parseBudget(budget) else { return }
                    run { review = try await queue.review(title: title, instruction: instruction, inputs: inputs,
                        profileID: profileID, budgetMicrosUSD: micros, hours: hours) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || profileID == nil || inputs.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || AgentLongTaskView.parseBudget(budget) == nil)
            }
        }
        .disabled(busy)
    }

    private func approval(_ review: AgentLongTaskReview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(review.title + " · " + review.profileName + " · " + review.modelID).font(.headline)
            Text("总上限 \(AgentLongTaskView.dollars(review.budgetMicrosUSD)) · 全批预留估算 \(AgentLongTaskView.dollars(review.totalReservation)) · \(review.pricingVersion)")
            Text("批准后，Pack 会逐项向该模型发送下列内容。本机保留请求和结果以便恢复。估算和预留采用本次审阅费率。")
                .foregroundStyle(.secondary)
            if review.totalReservation > review.budgetMicrosUSD {
                Text("实际预留占满上限时，任务会等待续批。").foregroundStyle(.orange)
            }
            ForEach(review.requests) { item in
                DisclosureGroup(item.source) {
                    ForEach(item.request.messages.indices, id: \.self) { index in
                        let message = item.request.messages[index]
                        Text(message.role == .system ? "任务指令" : "资料")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: message.text).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            HStack {
                Button("返回修改") { self.review = nil }
                Spacer()
                Button("批准并加入后台队列") {
                    run { didStart(try await queue.approve(review)) }
                }.buttonStyle(.borderedProminent)
            }.disabled(busy)
        }
    }

    private func add(_ items: [AgentLongTaskInput]) throws {
        let all = inputs + items
        guard all.count <= AgentLongTaskInput.maximumItems,
              all.allSatisfy({ $0.text.utf8.count <= AgentLongTaskInput.maximumItemBytes }),
              all.reduce(0, { $0 + $1.text.utf8.count }) <= AgentLongTaskInput.maximumBatchBytes else {
            throw AgentLongTaskError.invalidInput
        }
        inputs = all
    }

    private static func readInput(_ url: URL) throws -> AgentLongTaskInput {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw AgentLongTaskError.invalidInput }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: AgentLongTaskInput.maximumItemBytes + 1) ?? Data()
        guard data.count <= AgentLongTaskInput.maximumItemBytes,
              let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AgentLongTaskError.invalidInput
        }
        return .init(name: url.lastPathComponent, text: text)
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = ""
        Task {
            defer { busy = false }
            do { try await work() }
            catch { self.error = AgentLongTaskView.describe(error) }
        }
    }
}

private struct AgentLongTaskReportDocument: FileDocument {
    static let type = UTType(filenameExtension: "md") ?? .plainText
    static var readableContentTypes: [UTType] { [type] }
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, let text = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.text = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
