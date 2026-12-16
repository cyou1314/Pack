import SwiftUI
import UniformTypeIdentifiers

struct ScreenshotLabel: Equatable, Sendable {
    let value: String
    let chinese: Bool

    init?(_ raw: String) {
        guard raw.utf8.count <= 48 else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var chinese = false
        var nonblank = false
        for glyph in value.unicodeScalars {
            switch glyph.value {
            case 0x4e00...0x9fff: chinese = true; nonblank = true
            case 48...57, 65...90, 97...122: nonblank = true
            case 32, 45, 95: break
            default: return nil
            }
        }
        guard nonblank else { return nil }
        self.value = value
        self.chinese = chinese
    }

    func find(_ observations: [SampleWindowVision.Observation]) -> CGRect? {
        let target = value.uppercased()
        let exact = observations.filter {
            $0.text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == target
        }
        guard exact.count == 1, let found = exact.first, (0.72...1).contains(found.confidence) else { return nil }
        let b = found.box
        guard b.origin.x.isFinite, b.origin.y.isFinite, b.size.width.isFinite, b.size.height.isFinite,
              b.size.width > 0, b.size.height > 0, b.minX >= 0, b.minY >= 0, b.maxX <= 1, b.maxY <= 1
        else { return nil }
        return CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
    }
}

struct ScreenshotAdviceSession {
    enum Source: Hashable, Sendable { case pickedFile }
    typealias Scope = SingleWindowReadScope<Source>

    struct Frame: Sendable {
        let id = UUID()
        let image: CGImage
    }
    struct Import: Equatable, Sendable {
        let id: UUID
        let file: URL
    }
    struct Reading: Sendable {
        let id: UUID
        let label: ScreenshotLabel
        let ticket: Scope.Ticket
        let permission: Scope.FramePass
    }
    struct Result: Sendable {
        let permission: Scope.FramePass
        let highlight: CGRect
    }

    private var scope = Scope()
    private(set) var choosing: UUID?
    private(set) var loading: Import?
    private(set) var frame: Frame?
    private(set) var reading: Reading?
    private(set) var target = ""
    private(set) var highlight: CGRect?
    private(set) var notice: String?

    var canAsk: Bool { frame != nil && reading == nil && ScreenshotLabel(target) != nil }

    mutating func clear() {
        scope.clear()
        choosing = nil
        loading = nil
        frame = nil
        reading = nil
        target = ""
        highlight = nil
        notice = nil
    }

    @discardableResult
    mutating func choose() -> UUID {
        clear()
        let id = UUID()
        choosing = id
        return id
    }

    mutating func picked(_ selected: [URL], choice: UUID) {
        guard choice == choosing else { return }
        choosing = nil
        guard selected.count == 1, let file = selected.first else {
            notice = selected.isEmpty ? nil : "只允许选择一个本机文件。没有读入任何图片。"
            return
        }
        loading = Import(id: choice, file: file)
    }

    mutating func loaded(_ load: Import, frame result: Frame?) {
        guard load == loading else { return }
        loading = nil
        if let result {
            frame = result
            scope.choose(.pickedFile, sourceID: result.id)
        } else {
            notice = "没有读入图片。请选择已保存到本机的单张 PNG/JPEG（不超过 8 MiB、边长 4096 像素、总计 800 万像素）。旋转标记或带动画的图片不支持。"
        }
    }

    mutating func edit(_ value: String) {
        scope.cancelRequest()
        reading = nil
        highlight = nil
        notice = value.isEmpty || ScreenshotLabel(value) != nil ? nil : "请输入要找的完整标签，只支持简短中文、英文字母、数字、空格、连字符和下划线。"
        target = value
    }

    mutating func ask(now: ContinuousClock.Instant = ContinuousClock().now) {
        guard canAsk, let frame, let label = ScreenshotLabel(target) else { return }
        let id = UUID()
        guard let ticket = scope.start(requestID: id, now: now),
              let permission = scope.accept(ticket, actualWindow: .pickedFile, sourceID: frame.id,
                                            frameID: frame.id, now: now) else { return }
        notice = nil
        highlight = nil
        reading = Reading(id: id, label: label, ticket: ticket, permission: permission)
    }

    mutating func expire(_ ticket: Scope.Ticket, now: ContinuousClock.Instant = ContinuousClock().now) {
        guard scope.expire(ticket, now: now) else { return }
        clear()
        notice = "本机识字超时，已清除截图。请重新选择文件。"
    }

    mutating func complete(_ job: Reading, result: Result?, now: ContinuousClock.Instant = ContinuousClock().now) {
        guard job.id == reading?.id else { return }
        switch scope.finish(job.permission, now: now) {
        case .expired:
            clear()
            notice = "本机识字超时，已清除截图。请重新选择文件。"
            return
        case .ignored: return
        case .publish: break
        }
        reading = nil
        guard let result, result.permission == job.permission else {
            notice = "没有识别出唯一且可信的完整标签。没有给出位置，也没有执行任何操作。"
            return
        }
        highlight = result.highlight
        notice = "已在这张本机文件中标出「\(job.label.value)」。文字识别可能出错，请自己核对。没有点击或输入。"
    }
}

actor ScreenshotAdviceWorker {
    static let shared = ScreenshotAdviceWorker()

    func load(_ job: ScreenshotAdviceSession.Import) -> ScreenshotAdviceSession.Frame? {
        guard !Task.isCancelled, let image = try? LocalScreenshot.load(job.file) else { return nil }
        return .init(image: image)
    }

    func inspect(_ frame: ScreenshotAdviceSession.Frame, job: ScreenshotAdviceSession.Reading)
    -> ScreenshotAdviceSession.Result? {
        guard !Task.isCancelled,
              job.permission.claim(window: .pickedFile, sourceID: frame.id, frameID: frame.id,
                                   requestID: job.id, now: ContinuousClock().now) else { return nil }
        return autoreleasepool {
            guard let hits = OnDeviceLabelScan.read(frame.image, chinese: job.label.chinese),
                  job.permission.canDeliver(at: ContinuousClock().now),
                  let rect = job.label.find(hits) else { return nil }
            return .init(permission: job.permission, highlight: rect)
        }
    }
}

struct ScreenshotAdviceView: View {
    @State private var session = ScreenshotAdviceSession()
    @State private var showPicker = false

    var body: some View {
        let choice = session.choosing
        let load = session.loading
        let frame = session.frame
        let job = session.reading
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("本机截图 · 只读识字").font(.headline)
                Text("这是你选择的一张本机文件，不是实时桌面，也不调用 Freefall 或外部模型。离开后清除；不上传、不保存副本。")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("选择一张 PNG/JPEG…") {
                        session.choose()
                        showPicker = true
                    }
                    .accessibilityIdentifier("chooseLocalScreenshot")
                    if session.frame != nil || load != nil || job != nil {
                        Button("清除") { session.clear() }
                    }
                }
                if let frame {
                    Image(frame.image, scale: 1, orientation: .up, label: Text("所选本机截图，不是实时屏幕"))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .overlay {
                            if let box = session.highlight {
                                GeometryReader { proxy in
                                    Rectangle().strokeBorder(Color.accentColor, lineWidth: 3)
                                        .frame(width: proxy.size.width * box.width, height: proxy.size.height * box.height)
                                        .position(x: proxy.size.width * box.midX, y: proxy.size.height * box.midY)
                                }
                            }
                        }
                        .frame(maxHeight: 310)
                        .allowsHitTesting(false)
                    TextField("输入完整标签，例如「生成」", text: Binding(
                        get: { session.target }, set: { session.edit($0) }
                    ))
                    .onSubmit { session.ask() }
                    Button("在这张图里查找") { session.ask() }.disabled(!session.canAsk)
                }
                if load != nil || job != nil {
                    ProgressView(load != nil ? "检查这一张文件…" : "仅在本机识字…").controlSize(.small)
                }
                if let notice = session.notice {
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("localScreenshotOutcome")
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 520, minHeight: 480)
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.png, .jpeg], allowsMultipleSelection: false) {
            outcome in
            guard let choice else { return }
            session.picked((try? outcome.get()) ?? [], choice: choice)
        } onCancellation: {
            if let choice { session.picked([], choice: choice) }
        }
        .task(id: load?.id) {
            guard let load, session.loading == load, !Task.isCancelled else { return }
            let result = await ScreenshotAdviceWorker.shared.load(load)
            guard !Task.isCancelled else { return }
            session.loaded(load, frame: result)
        }
        .task(id: job?.id) {
            guard let frame, let job, session.reading?.id == job.id, !Task.isCancelled else { return }
            let result = await ScreenshotAdviceWorker.shared.inspect(frame, job: job)
            guard !Task.isCancelled else { return }
            session.complete(job, result: result)
        }
        .task(id: job?.ticket.requestID) {
            guard let job else { return }
            do { try await ContinuousClock().sleep(until: job.ticket.deadline, tolerance: .zero) } catch { return }
            guard !Task.isCancelled else { return }
            session.expire(job.ticket)
        }
        .onDisappear { session.clear() }
    }
}
