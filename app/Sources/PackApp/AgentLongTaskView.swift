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
    @State private var costs: [AgentCostReservation] = []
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
            case .skip: return "请先核对服务商结果和账单。这个请求仍占用原预算，后续只处理剩余资料。"
            case .finish: return "已保存的成果会进入报告。其余资料会列在缺项清单里。"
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
                if let selected { Text("\(selected.completed) / \(selected.items.count) 项已完成") }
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
                            Text(status(job)).font(.caption).foregroundStyle(.secondary)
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
                if let id = selection {
                    let values = await queue.costs(jobID: id)
                    if selection == id { costs = values }
                }
            }
        }
        .onChange(of: selection) { _, id in
            newBudget = ""
            costs = []
            guard let id, let queue = service.queue else { return }
            Task {
                let values = await queue.costs(jobID: id)
                if selection == id { costs = values }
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
                      contentType: AgentLongTaskReportDocument.type, defaultFilename: "Pack-长任务报告.md") { result in
            if case .failure = result { error = "报告导出失败。请检查保存位置后重试。" }
        }
    }

    private func detail(_ job: AgentLongTaskSnapshot, queue: AgentLongTaskQueue) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(job.title).font(.title2)
            Text(job.profileName + " · " + status(job)).foregroundStyle(.secondary)
            ProgressView(value: Double(job.completed + job.omitted), total: Double(job.items.count))
                .accessibilityLabel("已处理 \(job.completed + job.omitted) 项，共 \(job.items.count) 项")
            Text("已完成 \(job.completed) / \(job.items.count) · 已跳过 \(job.omitted) · 截止 \(job.deadline.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption)
            let estimated = sum(costs.compactMap(\.actualMicrosUSD))
            let reserved = sum(costs.filter { $0.state != .settled }.map(\.reservedMicrosUSD))
            Text("本机回执估算 \(Self.dollars(estimated)) · 未结算占用 \(Self.dollars(reserved)) · 上限 \(Self.dollars(job.budgetMicrosUSD))")
                .font(.caption).foregroundStyle(.secondary)
            Text(job.id.uuidString).font(.caption2).textSelection(.enabled).foregroundStyle(.secondary)
            controls(job, queue: queue)
            List {
                ForEach(job.items) { item in
                    HStack {
                        Text(item.source).lineLimit(2)
                        Spacer()
                        if item.state == .completed {
                            Button("查看结果") {
                                run {
                                    let result = try await queue.result(jobID: job.id, stepID: item.id)
                                    preview = .init(id: item.id, source: item.source, text: result.text)
                                }
                            }
                        } else if item.state == .omitted {
                            Text("待人工核对").foregroundStyle(.secondary)
                        } else if job.inFlight == item.id {
                            ProgressView().controlSize(.small).accessibilityLabel("处理中")
                        } else {
                            Text(job.phase == .finished ? "缺项" : "待处理").foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(.leading, 12)
    }

    private func controls(_ job: AgentLongTaskSnapshot, queue: AgentLongTaskQueue) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                switch job.phase {
                case .queued:
                    Button(job.inFlight == nil ? "暂停" : "完成当前项后暂停") {
                        run { try await queue.pause(job.id) }
                    }
                case .paused, .blocked, .expired:
                    Button(job.deadline <= Date() ? "续期…" : "继续") {
                        if job.deadline <= Date() { confirmation = .renew }
                        else { run { try await queue.resume(job.id) } }
                    }
                    .disabled(job.inFlight != nil)
                case .budget:
                    TextField("新的总预算（美元）", text: $newBudget).frame(width: 140)
                    Button("续批预算…") { confirmation = .increase }
                        .disabled(Self.parseBudget(newBudget).map { $0 <= job.budgetMicrosUSD } ?? true)
                case .needsReview:
                    Button("处理待核对项…") { confirmation = .skip }
                case .finished:
                    EmptyView()
                }
                if job.phase != .queued && job.phase != .finished {
                    Button("结束并保留…") { confirmation = .finish }
                        .disabled(job.inFlight != nil)
                }
                Spacer()
                Button(job.phase == .finished ? "导出报告…" : "导出当前成果…") {
                    run {
                        report = .init(text: try await queue.report(job.id))
                        showExport = true
                    }
                }
                .disabled(job.completed == 0 && job.phase != .finished)
            }
            if job.phase == .blocked {
                Text("请核对 Agent 仍使用原模型，凭证有效，工作区可写。恢复存储后可重开 Pack。")
                    .font(.caption)
            } else if job.phase == .needsReview {
                Text("有一项的服务商结果待核对。已保存结果可以查看或导出。").font(.caption)
            } else if job.phase == .paused && job.inFlight != nil {
                Text("正在保存当前项，随后保持暂停。").font(.caption)
            }
        }
        .confirmationDialog(confirmation?.label ?? "", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.label, role: action == .finish ? .destructive : nil) {
                let budget = Self.parseBudget(newBudget)
                run {
                    switch action {
                    case .skip: try await queue.skipUncertain(job.id)
                    case .finish: try await queue.finishPartial(job.id)
                    case .increase:
                        guard let budget else { throw AgentLongTaskError.budgetOutsideProfile }
                        try await queue.resume(job.id, newBudget: budget, renewDeadline: job.deadline <= Date())
                        newBudget = ""
                    case .renew: try await queue.resume(job.id, renewDeadline: true)
                    }
                }
            }
            Button("返回", role: .cancel) {}
        } message: { action in
            if action == .increase, let budget = Self.parseBudget(newBudget) {
                Text(action.detail + " 新的总上限为 " + Self.dollars(budget)
                    + (job.deadline <= Date() ? "，同时重新授权执行时间。" : "。"))
            } else { Text(action.detail) }
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            error = ""
            do { try await work() }
            catch { self.error = Self.describe(error) }
        }
    }

    private func status(_ job: AgentLongTaskSnapshot) -> String {
        if job.waitingForNetwork { return "等待联网" }
        if let retry = job.retryAfter { return "等待钥匙串 · \(retry.formatted(date: .omitted, time: .standard)) 重试" }
        switch job.phase {
        case .queued: return job.inFlight == nil ? "排队中" : "处理中"
        case .paused: return "已暂停"
        case .budget: return "预算待续批"
        case .needsReview: return "待核对服务商结果"
        case .blocked: return "等待配置或存储恢复"
        case .expired: return "等待重新授权时间"
        case .finished: return job.completed == job.items.count ? "已完成" : "已结束 · 有缺项"
        }
    }

    private func sum(_ values: [Int64]) -> Int64 {
        values.reduce(0) { total, value in
            let next = total.addingReportingOverflow(value)
            return next.overflow ? .max : next.partialValue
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
