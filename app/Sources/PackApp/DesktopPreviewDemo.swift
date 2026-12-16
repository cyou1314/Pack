import SwiftUI

/// Local instruction routing only. No screen, model service or OS input.
enum DesktopPreviewDemo {
    enum Target: Equatable {
        case attachment, generate, export

        var label: String {
            switch self {
            case .attachment: return "参考图"
            case .generate: return "生成"
            case .export: return "导出"
            }
        }
    }

    enum Result: Equatable {
        case simulated(Target, String)
        case unsupported

        var reply: String {
            switch self {
            case .simulated(_, let text): return text
            case .unsupported: return "只支持这个模拟窗口里的参考图、生成和导出示例。没有操作任何应用。"
            }
        }

        var highlighted: Target? {
            if case .simulated(let target, _) = self { return target }
            return nil
        }
    }

    static let examples = [
        "看看参考图有没有上传成功",
        "告诉我接下来会点哪里生成",
        "告诉我导出按钮在哪"
    ]

    static func preview(_ instruction: String) -> Result {
        guard instruction.utf8.count <= 192 else { return .unsupported }
        let phrase = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        switch phrase {
        case examples[0], "检查参考图":
            return .simulated(.attachment, "模拟窗口显示：参考图已就绪。这个状态来自内置样例，不是你电脑上的上传结果。")
        case examples[1], "预览生成":
            return .simulated(.generate, "如果正式执行，下一步会点高亮的「生成」。本次没有点击或提交。")
        case examples[2], "预览导出":
            return .simulated(.export, "高亮处是模拟的「导出」位置。本次没有写文件。")
        default:
            return .unsupported
        }
    }
}

extension FreefallFixtureBridge.Sample {
    var title: String { self == .compose ? "定妆生成器" : "成片交付" }
    var target: DesktopPreviewDemo.Target { self == .compose ? .generate : .export }
    var question: String {
        self == .compose ? DesktopPreviewDemo.examples[1] : DesktopPreviewDemo.examples[2]
    }
    var summary: String {
        self == .compose ? "已选 1 张样例底稿 · 未提交" : "已有 1 份样例成片 · 未导出"
    }
    var advice: String {
        self == .compose
            ? "看中间的「生成」区域。正式生成前先核对参考图、画幅和费用。本次没有提交。"
            : "看右下角的「导出」区域。交付前先核对时长、声音和版本。本次没有写文件。"
    }
}

/// The same state machine drives the SwiftUI window and the round-trip tests.
/// A request is created only for the current explicit selection. No prior
/// receipt is kept when the user edits, changes windows, clears, or closes.
struct FreefallAdviceSession {
    typealias Sample = FreefallFixtureBridge.Sample
    typealias Request = FreefallFixtureBridge.Request
    typealias Point = FreefallFixtureBridge.Point
    typealias Scope = SampleWindowVision.Scope

    enum Source: Hashable { case freefall, vision }

    private var readScope = Scope()
    private(set) var visionTicket: Scope.Ticket?
    private(set) var source: Source = .freefall
    private(set) var frame: SampleWindowVision.Frame?
    private(set) var highlight: CGRect?
    private(set) var selection: Sample?
    private(set) var text = ""
    private(set) var pending: Request?
    private(set) var point: Point?
    private(set) var note: String?
    var canSubmit: Bool {
        selection != nil && pending == nil && text.utf8.count <= 192
            && (source == .freefall || frame != nil)
            && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    mutating func select(_ sample: Sample?) {
        edit("")
        selection = sample
        setVisionFrame(source == .vision ? sample.flatMap {
            SampleWindowVision.Frame(sample: $0, layout: $0 == .compose ? .left : .right)
        } : nil)
    }

    mutating func choose(_ next: Source) {
        guard source != next else { return }
        source = next
        select(selection)
    }

    mutating func flipLayout() {
        guard source == .vision, let current = frame else { return }
        edit(text)
        setVisionFrame(SampleWindowVision.Frame(sample: current.sample, layout: current.layout.flipped))
    }

    private mutating func setVisionFrame(_ next: SampleWindowVision.Frame?) {
        frame = next
        if let next { readScope.choose(next.sample, sourceID: next.id) } else { readScope.clear() }
    }

    mutating func edit(_ next: String) {
        readScope.cancelRequest()
        visionTicket = nil
        text = next
        pending = nil
        point = nil
        highlight = nil
        note = next.utf8.count > 192 ? "问题太长，请用一句简短的话，例如「下一步看哪里？」。" : nil
    }

    mutating func begin(now: ContinuousClock.Instant = ContinuousClock().now) {
        guard canSubmit, let sample = selection else { return }
        note = nil
        point = nil
        highlight = nil
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let planned = DesktopPreviewDemo.preview(phrase)
        if phrase == "下一步" || phrase == "下一步看哪里" || phrase == "下一步看哪里？"
            || planned.highlighted == sample.target {
            let request = Request(sample: sample)
            if source == .vision {
                guard let ticket = readScope.start(requestID: request.id, now: now) else {
                    clearVisionChoice("没有可读的样例。请选择窗口后重试。")
                    return
                }
                visionTicket = ticket
            }
            pending = request
        } else if sample == .compose && planned.highlighted == .attachment {
            note = "本机样例：参考图已就绪。没有检查电脑中的真实文件。"
        } else if planned.highlighted != nil {
            note = "这一步不属于当前样例。请先手动切换窗口，我不会替你切换。"
        } else {
            note = "这里只能查看样例，不会执行操作。可以问「下一步看哪里？」"
        }
    }

    mutating func complete(_ request: Request, point received: Point?) {
        guard source == .freefall, request == pending, request.sample == selection else { return }
        pending = nil
        guard let received, received == request.sample.expected else {
            note = "没有拿到当前窗口的有效建议。请从试用启动器打开 Pack，再重试。没有执行任何操作。"
            return
        }
        point = received
        note = request.sample.advice
    }

    /// Called with the actual immutable frame used by the view, not a
    /// source identity supplied from the request or from provider content.
    mutating func acceptVision(_ image: SampleWindowVision.Frame, for request: Request,
                               now: ContinuousClock.Instant = ContinuousClock().now) -> Scope.FramePass? {
        guard source == .vision, request == pending, let ticket = visionTicket else { return nil }
        let pass = readScope.accept(ticket, actualWindow: image.sample, sourceID: image.id,
                                    frameID: image.id, now: now)
        if pass == nil && readScope.selected == nil {
            clearVisionChoice("只读选择已失效。请选择窗口后重试。")
        }
        return pass
    }

    mutating func expireVision(_ ticket: Scope.Ticket, now: ContinuousClock.Instant = ContinuousClock().now) {
        guard readScope.expire(ticket, now: now) else { return }
        clearVisionChoice("本次本机识字超时，已取消样例选择。请重新选择。")
    }

    private mutating func clearVisionChoice(_ message: String) {
        select(nil)
        note = message
    }

    mutating func completeVision(_ request: Request, permission: Scope.FramePass,
                                 reading: SampleWindowVision.Reading?,
                                 now: ContinuousClock.Instant = ContinuousClock().now) {
        guard source == .vision, request == pending, request.sample == selection else { return }
        switch readScope.finish(permission, now: now) {
        case .ignored: return
        case .expired:
            clearVisionChoice("本次本机识字超时，已取消样例选择。请重新选择。")
            return
        case .publish: break
        }
        pending = nil
        visionTicket = nil
        guard let reading, reading.permission == permission else {
            note = "没能可靠地识别出唯一标签。请交换布局或重试，不会改用预设位置。"
            return
        }
        highlight = reading.highlight
        let side = reading.highlight.midX < 0.5 ? "左下" : "右下"
        let label = SampleWindowVision.label(request.sample)
        note = "本机识字：在\(side)方找到 \(label)（\(request.sample.target.label)）。只标出文字，没有执行操作。"
    }
}

struct DesktopPreviewDemoView: View {
    typealias Sample = FreefallFixtureBridge.Sample
    @State private var session = FreefallAdviceSession()
    @State private var entry: Entry = .samples
    private enum Entry: Hashable { case samples, localFile }

    var body: some View {
        if PackTrialLaunch.current.session == nil {
            Text("离线演练仅在试用包提供。请从试用启动器打开 Pack，普通版本未启用此功能。")
                .padding(24)
        } else {
            VStack(spacing: 0) {
                Picker("画面来源", selection: $entry) {
                    Text("离线样例").tag(Entry.samples)
                    Text("本机截图文件").tag(Entry.localFile)
                }
                .pickerStyle(.segmented)
                .padding([.horizontal, .top], 22)
                if entry == .samples {
                    rehearsal
                } else {
                    ScreenshotAdviceView()
                }
            }
        }
    }

    @ViewBuilder
    private var rehearsal: some View {
        let request = session.pending
        let visionTicket = session.visionTicket
        let source = session.source
        let frame = session.frame
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("桌面操作预览").font(.title2.bold())
                Text("只读演练 · 仅两个内置样例，不读取屏幕、不操作应用")
                    .foregroundStyle(.secondary)
                Picker("选择一个样例窗口", selection: Binding<Sample?>(
                    get: { session.selection }, set: { session.select($0) }
                )) {
                    Text("未选择").tag(nil as Sample?)
                    ForEach(Sample.allCases) { sample in
                        Text(sample.title).tag(Optional(sample))
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("freefallWindowChoice")

                if let sample = session.selection {
                    HStack {
                        Text(sample.title).font(.headline)
                        Spacer()
                        Text(sample.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("建议来源", selection: Binding(
                        get: { session.source }, set: { session.choose($0) }
                    )) {
                        Text("Freefall · 预设位置").tag(FreefallAdviceSession.Source.freefall)
                        Text("Pack · 本机识字").tag(FreefallAdviceSession.Source.vision)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sampleAdviceSource")
                    if source == .freefall {
                        diagram(sample)
                    } else if let frame {
                        visionPanel(frame)
                    } else {
                        Text("无法绘制样例。请重新选择窗口，没有读取任何屏幕。")
                    }
                    TextField("问：下一步看哪里？", text: Binding(
                        get: { session.text }, set: { session.edit($0) }
                    ))
                    .accessibilityIdentifier("freefallQuestion")
                    .onSubmit { session.begin() }
                    HStack {
                        Button("查看建议") { session.begin() }
                            .disabled(!session.canSubmit)
                        Button("试试「\(sample.question)」") {
                            session.edit(sample.question)
                            session.begin()
                        }.disabled(request != nil)
                        Spacer()
                        Button("取消选择") { session.select(nil) }
                    }
                    if request != nil {
                        ProgressView("核对所选样例…").controlSize(.small)
                    }
                    if let point = session.point {
                        Text("Freefall · \(sample.title) · 样例坐标 (\(point.x), \(point.y))")
                            .font(.caption).foregroundStyle(.secondary)
                            .accessibilityIdentifier("freefallFixtureReceipt")
                    }
                    Text(source == .freefall
                        ? "Freefall 的演示脚本按画幅返回位置，Pack 给出预设建议。这不是模型识屏。"
                        : "Pack 每次只确认所选样例的一帧。Apple Vision 在本机读取英文标签，不上传、不读屏。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("先选定妆生成器或成片交付，再问「下一步看哪里？」。换窗口会清除上一条建议。")
                        .fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(.secondary)
                }
                if let note = session.note {
                    Text(note).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("desktopPreviewReceipt")
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 520, minHeight: 560)
        .task(id: request?.id) {
            guard let request, session.pending == request, !Task.isCancelled else { return }
            switch source {
            case .freefall:
                let point = await FreefallSampleWorker.shared.advise(request)
                guard !Task.isCancelled else { return }
                session.complete(request, point: point)
            case .vision:
                guard let frame, let permission = session.acceptVision(frame, for: request) else { return }
                let reading = await SampleWindowVisionWorker.shared.inspect(frame, for: request, permission: permission)
                guard !Task.isCancelled else { return }
                session.completeVision(request, permission: permission, reading: reading)
            }
        }
        .task(id: visionTicket?.requestID) {
            guard let visionTicket else { return }
            do {
                try await ContinuousClock().sleep(until: visionTicket.deadline, tolerance: .zero)
            } catch { return }
            guard !Task.isCancelled else { return }
            session.expireVision(visionTicket)
        }
        .onDisappear { session.select(nil) }
    }

    private func visionPanel(_ frame: SampleWindowVision.Frame) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(frame.image, scale: 1, orientation: .up, label: Text("合成预览图，仅用于本机文字识别"))
                .resizable()
                .aspectRatio(3, contentMode: .fit)
                .overlay {
                    if let box = session.highlight {
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(Color.blue, lineWidth: 2.5)
                                .frame(width: proxy.size.width * box.width + 14,
                                       height: proxy.size.height * box.height + 10)
                                .position(x: proxy.size.width * box.midX, y: proxy.size.height * box.midY)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .allowsHitTesting(false)
            HStack {
                Text("交换后再问，看看标记能否跟着文字移动。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("交换左右布局") { session.flipLayout() }
                    .accessibilityIdentifier("sampleSwapLayout")
            }
        }
    }

    /// Schematic, not an OS screenshot. The badge uses fixture-space fractions;
    /// its position is never transformed into display or input coordinates.
    private func diagram(_ sample: Sample) -> some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let height = proxy.size.height
            let position = session.point ?? sample.expected
            let x = width * CGFloat(position.x) / CGFloat(sample.frame.width)
            let y = height * CGFloat(position.y) / CGFloat(sample.frame.height)
            let confirmed = session.point != nil
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.055))
                Text(sample == .compose ? "参考图" : "成片预览")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(width: width * (sample == .compose ? 0.24 : 0.64), height: height * 0.65)
                    .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                    .position(x: width * (sample == .compose ? 0.18 : 0.37), y: height * 0.50)
                HStack(spacing: 3) {
                    if confirmed { Image(systemName: "scope") }
                    Text(sample.target.label)
                }
                .font(.caption.bold())
                .frame(width: 68, height: 26)
                .foregroundStyle(confirmed ? Color.accentColor : Color.secondary)
                .background(confirmed ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.09),
                            in: Capsule())
                .position(x: x, y: y)
            }
        }
        .frame(height: 128)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}
