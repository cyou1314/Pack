import Foundation
import AppKit
import SwiftUI
import AVKit

@MainActor
final class ChatMediaConversation: ObservableObject {
    @Published private(set) var cards: [MediaCard] = []
    @Published private(set) var busy = Set<UUID>()
    @Published private(set) var notices = [UUID: String]()
    @Published private(set) var unavailable = false
    private var watchers = [UUID: Task<Void, Never>]()
    let store: ChatMediaStore
    let ark: ArkMedia

    private weak var owner: AppState?

    init(session: PackTrialLaunch.Session, owner: AppState? = nil, wire: any MediaWire = ArkWire()) {
        self.owner = owner
        store = ChatMediaStore(session: session)
        ark = ArkMedia(wire: wire)
        reload()
    }

    // Synthetic wires have no live permissions. Both UI and service methods
    // must agree on the active, authenticated trial before any real request.
    func authorized(room: Int) -> Bool {
        guard ark.wire is ArkWire else { return true }
        guard let owner, owner.chatMedia === self, let target = owner.agentReplyTarget() else { return false }
        return target.roomID == room && target.hubURL == PackTrialLaunch.hubURL
            && store.session == PackTrialLaunch.current.session
    }

    private func reload() {
        do { cards = try store.all(); unavailable = false }
        catch { unavailable = true }
    }

    func prepare(plan: MediaPlan, room: Int, anchor: Int?, attachment: Data?) throws -> UUID {
        guard room > 0, authorized(room: room), !unavailable else { throw ChatMediaError.unavailable }
        let ref = try attachment.map { try ChatMediaFile.reference($0, plan: plan) }
        let card = MediaCard(id: UUID(), trial: store.session.id, room: room, anchor: anchor,
                             plan: plan, reference: ref.map(mediaDigest), created: Date())
        try store.save(card, data: ref)
        reload()
        return card.id
    }

    func discard(_ card: MediaCard, room: Int) {
        guard card.room == room, card.status == .review, !busy.contains(card.id) else { return }
        var next = card
        next.status = .cancelled
        do { try store.save(next, replacing: card) }
        catch { notices[card.id] = "状态已改变，请重新核对。" }
        reload()
    }

    func reconcile(_ card: MediaCard, room: Int) {
        guard authorized(room: room), room == card.room, !watching(card.id), !busy.contains(card.id),
              [.uncertain, .polling, .downloading].contains(card.status) else { return }
        var next = card
        next.status = .reconciled
        do { try store.save(next, replacing: card); notices[card.id] = nil }
        catch { notices[card.id] = "请刷新记录并核对当前状态。" }
        reload()
    }

    /// Only the explicit in-chat approval can cross this boundary. Timeout,
    /// malformed response or process death leaves an unrepeatable local claim.
    func confirm(_ original: MediaCard, room: Int, key: String) async {
        guard authorized(room: room), !unavailable, original.status == .review, original.room == room,
              ArkMedia.validKey(key),
              busy.insert(original.id).inserted else { return }
        defer { busy.remove(original.id); reload() }
        var card = original
        notices[card.id] = nil
        do {
            guard try MediaPlan.parse(card.plan.prompt, references: card.reference == nil ? 0 : 1) == card.plan else {
                notices[card.id] = "此旧草稿需要重新确认格式。请取消后在对话中重新输入。"
                return
            }
            let image = try card.reference.map { _ in try store.bytes(card, reference: true) }
            card.account = mediaDigest(Data(key.utf8))
            card.status = .uncertain
            card.submitted = Date()
            try store.save(card, replacing: original)
            reload()
            let response = try await ark.submit(card.plan, image: image, key: key)
            var next = card
            switch response {
            case .accepted(let receipt):
                next.status = .polling
                next.receipt = receipt
                try store.save(next, replacing: card)
            case .image(let data):
                next.status = .invalidOutput
                try store.save(next, replacing: card)
                card = next
                guard let data, (try? ChatMediaFile.decode(data, expected: card.plan)) != nil else { return }
                next.output = mediaDigest(data)
                next.status = .completed
                try store.save(next, replacing: card, data: data)
            case .failed:
                next.status = .failed
                try store.save(next, replacing: card)
            default: throw ChatMediaError.uncertain
            }
        } catch ChatMediaError.rejected {
            var denied = card
            denied.status = .rejected
            do { try store.save(denied, replacing: card) }
            catch { notices[card.id] = "服务拒绝提交，未能保存拒绝记录。请核对账单。" }
        } catch ChatMediaError.limit {
            notices[card.id] = "本地 24 小时预留或空间不足，未提交。"
        } catch {
            notices[card.id] = "未能确认提交结果。请核对本机记录与方舟账单，不会自动重发。"
        }
    }

    /// A known job can only use GET. Never persist the signed link, request
    /// headers or a raw error body. Download failure preserves its usage receipt.
    func check(_ id: UUID, room: Int, key: String) async -> Bool {
        guard authorized(room: room), busy.insert(id).inserted else { return false }
        defer { busy.remove(id); reload() }
        do {
            guard var card = try store.all().first(where: { $0.id == id }), card.room == room,
                  [.polling, .downloading].contains(card.status), let receipt = card.receipt,
                  card.account == mediaDigest(Data(key.utf8)) else { throw ChatMediaError.stale }
            notices[id] = nil
            let response = try await ark.poll(receipt, plan: card.plan, key: key)
            switch response {
            case .waiting:
                guard card.status == .polling else { throw ChatMediaError.invalid }
                return true
            case .failed:
                guard card.status == .polling else { throw ChatMediaError.invalid }
                var failed = card
                failed.status = .failed
                try store.save(failed, replacing: card)
            case .download(let signed, let usage):
                if let old = card.tokens, let usage, old != usage { throw ChatMediaError.meter }
                var next = card
                next.status = .downloading
                next.tokens = usage ?? card.tokens
                try store.save(next, replacing: card)
                card = next
                reload()
                guard let signed, ArkMedia.permitsDownload(signed) else { throw ChatMediaError.invalid }
                let data = try await ark.wire.request(signed, key: nil, body: nil, limit: ArkMedia.movieMax)
                try await store.verifyVideo(data, plan: card.plan)
                next.status = .completed
                next.output = mediaDigest(data)
                try store.save(next, replacing: card, data: data)
            default: throw ChatMediaError.invalid
            }
        } catch ChatMediaError.meter {
            notices[id] = "方舟回执的用量异常，已保留原记录。请核对账单或用原密钥重新查询。"
        } catch {
            notices[id] = "查询或下载未完成。请使用原密钥继续查询，不会重新生成。"
        }
        return false
    }

    func run(_ card: MediaCard, room: Int, key: String) {
        guard authorized(room: room), room == card.room, watchers[card.id] == nil else { return }
        let approvedTarget = owner?.agentReplyTarget()
        watchers[card.id] = Task { [weak self] in
            guard let self else { return }
            defer { watchers[card.id] = nil; objectWillChange.send() }
            guard !Task.isCancelled, owner?.agentReplyTarget() == approvedTarget else { return }
            if card.status == .review {
                await confirm(card, room: room, key: key)
                guard cards.contains(where: { $0.id == card.id && $0.status == .polling }) else { return }
            }
            for _ in 0..<90 {
                guard !Task.isCancelled, owner?.agentReplyTarget() == approvedTarget,
                      await check(card.id, room: room, key: key) else { return }
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
            }
        }
        objectWillChange.send()
    }

    func watching(_ id: UUID) -> Bool { watchers[id] != nil }
    func pause(_ id: UUID) { watchers[id]?.cancel() }
}

extension AppState {
    /// This path is intentionally local to the user's trial, not a room_post
    /// broadcast to every member. Normal sends, replies and mentions are intact.
    func prepareMediaIfRequested(text: String, selected: [PendingAttachment]) -> Bool {
        guard let media = chatMedia else { return false }
        let compact = text.filter { !$0.isWhitespace }
        if compact.range(of: #"(别|不要|不许|不能|不想|禁止|不用|请勿|切勿|勿|不要再).{0,40}(群发|(发|分享|公开|贴|传).{0,14}(群|房间|其他人|别人|大家))"#,
                         options: .regularExpression) != nil {
            attachmentNoticeByRoom[currentRoom] = "已按要求停在本机，未发群。请去掉发群说明、@ 和回复后再输入生成要求。"
            return true
        }
        guard replyByRoom[currentRoom] == nil else { return false }
        // Mentions inserted by the existing picker are complete, whitespace-
        // separated member tokens. Inline asset labels are not member mentions.
        let mentions = text.split(whereSeparator: { $0.isWhitespace }).filter { $0.first == "@" || $0.first == "＠" }
        if mentions.contains(where: { token in
            members.contains { $0.role == "member" && $0.name != "owner" && $0.name == String(token.dropFirst()) }
        }) {
            return false
        }
        do {
            guard let plan = try MediaPlan.parse(text, references: selected.count) else {
                let action = compact.range(of: #"生成|做成|重画|重绘|转成|制作|图生|动起来|变成|画一张"#,
                                           options: .regularExpression) != nil
                let leadingLabel = compact.hasPrefix("@") || compact.hasPrefix("＠")
                let negated = compact.range(of: #"^(请|请你|先|暂时|这次|帮我)?(别|不要|不用|不需要|不想|禁止|停止)"#,
                                            options: .regularExpression) != nil
                if action && (leadingLabel || negated && (!selected.isEmpty || compact.contains("这张"))) {
                    throw ChatMediaError.invalid
                }
                return false
            }
            guard connected, !roomLoading, let room = rooms.first(where: { $0.name == currentRoom }),
                  room.id > 0, selected.map(\.id) == attachments.map(\.id),
                  selected.allSatisfy({ !$0.uploading && $0.error == nil && $0.preparedBytes != nil }) else {
                throw ChatMediaError.stale
            }
            let anchor = messages.last(where: { !["task_card", "report", "question_answer"].contains($0.kind) })?.id
            mediaFocus = try media.prepare(plan: plan, room: room.id, anchor: anchor,
                                           attachment: selected.first?.preparedBytes)
            attachmentsByRoom[currentRoom] = []
            attachmentNoticeByRoom[currentRoom] = nil
            draftMessage = ""
        } catch ChatMediaError.blocked {
            attachmentNoticeByRoom[currentRoom] = "检测到人脸。此视频通道不接收人脸首帧，未向方舟提交。"
        } catch ChatMediaError.invalid {
            attachmentNoticeByRoom[currentRoom] = "请明确生成一张图片或一段 4–15 秒的整秒视频，横版或竖版。需要参考时只附一张图。若仅想发群聊，请明确 @ 群成员或使用回复。"
        } catch {
            attachmentNoticeByRoom[currentRoom] = "未生成确认卡，草稿保留。请检查房间、可用空间和参考图；视频首帧每边至少 300 像素。"
        }
        return true
    }
}

@MainActor
struct ChatMediaTimeline: View {
    @ObservedObject var state: AppState
    @ObservedObject var conversation: ChatMediaConversation
    let anchor: Int?
    let visible: Set<Int>

    var body: some View {
        if let room = state.rooms.first(where: { $0.name == state.currentRoom }), state.connected && !state.roomLoading,
           conversation.authorized(room: room.id) {
            if anchor == nil && conversation.unavailable {
                Text("本机媒体记录无法校验，已停止新提交。").foregroundStyle(.orange)
            }
            ForEach(conversation.cards.filter {
                guard $0.room == room.id else { return false }
                if let source = $0.anchor, visible.contains(source) { return anchor == source }
                return anchor == nil
            }) { card in
                ChatMediaBubble(state: state, conversation: conversation, card: card)
                    .id(card.id)
            }
        }
    }
}

@MainActor
private struct ChatMediaBubble: View {
    @ObservedObject var state: AppState
    @ObservedObject var conversation: ChatMediaConversation
    let card: MediaCard
    @State private var key = ""
    @State private var reference: NSImage?
    @State private var picture: NSImage?
    @State private var player: AVPlayer?
    @State private var fileError = ""
    @State private var confirmClose = false

    private var room: Int? {
        guard state.connected && !state.roomLoading else { return nil }
        return state.rooms.first { $0.name == state.currentRoom }?.id
    }
    private var correctKey: Bool {
        ArkMedia.validKey(key) && (card.account == nil || card.account == mediaDigest(Data(key.utf8)))
    }
    private var status: String {
        switch card.status {
        case .review: return "待你确认，尚未发给方舟"
        case .cancelled: return "已取消，未提交"
        case .uncertain: return conversation.busy.contains(card.id) ? "正在提交…" : "提交结果未知，费用待核。请到方舟核对，不自动重发。"
        case .polling: return "视频排队或生成中"
        case .downloading: return "视频已生成，待下载验证。请及时领取，链接可能过期。"
        case .failed: return "服务端未完成，未重试。扣费请以方舟账单为准。"
        case .rejected: return "方舟明确拒绝授权，已解除本次预留。"
        case .invalidOutput: return "方舟已返回 1 张用量，但未取得可验证的成品。不会重发，请核对账单。"
        case .reconciled: return "已手动结束，本卡不会再查询或重发。服务端任务和账单不受影响。"
        case .completed: return "已验证并保存在本机"
        }
    }

    private var detail: String {
        let format: String
        if card.plan.kind == .image {
            format = "1 张 JPEG · \(card.plan.size)"
        } else {
            format = "720p · \(card.plan.seconds) 秒 · 无声"
        }
        return "\(card.plan.model) · \(card.plan.ratio) · \(format)"
    }

    @ViewBuilder private var source: some View {
        if let digest = card.reference {
            if let reference { Image(nsImage: reference).resizable().scaledToFit().frame(maxHeight: 130) }
            Text(verbatim: "本条参考图 · JPEG · \(digest.prefix(12))").font(.caption).textSelection(.enabled)
        }
    }

    @ViewBuilder private var receipt: some View {
        if let id = card.receipt { Text(verbatim: "任务 \(id)").font(.caption).textSelection(.enabled) }
        if let account = card.account { Text(verbatim: "密钥指纹 \(account.prefix(12))").font(.caption) }
        if let count = card.tokens {
            let value = String(format: "%.2f", Double(count) * 46.0 / 1_000_000.0)
            Text(verbatim: "方舟用量 \(count) tokens · 按标准单价约 ¥\(value)")
        }
    }

    private var contents: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "Pack · 本机对话 · \(status)").font(.headline)
            Text(verbatim: detail)
            source
            receipt
            if [.review, .polling, .downloading].contains(card.status) { controls }
            if [.uncertain, .polling, .downloading].contains(card.status),
               !conversation.busy.contains(card.id), !conversation.watching(card.id) {
                Button("已核对方舟账单，结束此记录…") { confirmClose = true }
                    .alert("结束后本卡不能继续查询或下载", isPresented: $confirmClose) {
                        Button("取消", role: .cancel) { }
                        Button("已核对，结束记录", role: .destructive) {
                            if let room { conversation.reconcile(card, room: room) }
                        }
                    } message: {
                        Text("这不会取消服务端任务或退款。自提交起 24 小时内仍计预留。")
                    }
            }
            if card.status == .completed { result }
            if let notice = conversation.notices[card.id] { Text(notice).foregroundStyle(.orange) }
            if !fileError.isEmpty { Text(fileError).foregroundStyle(.orange) }
        }.padding(6).frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: card.plan.prompt).textSelection(.enabled)
                .padding(10).background(Color.accentColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                .frame(maxWidth: .infinity, alignment: .trailing)
            GroupBox { contents }
        }
        .task(id: card.output) { await loadFiles() }
        .onDisappear { key = ""; player?.pause(); player = nil; picture = nil; reference = nil }
    }

    @ViewBuilder private var controls: some View {
        if card.status == .review {
            Text(String(format: "预计 ¥%.2f · 本机预留 ¥%.2f · 本试用目录 24 小时预留限额 ¥24", Double(card.plan.estimateFen) / 100, Double(card.plan.holdFen) / 100))
            Text("确认后仅将上方文字和本条参考图发送至火山方舟（北京）。请确认你有权使用素材。实际费用以方舟为准，本地预留不保证封顶。待核、查询和未领取的任务会持续占用预留，直到完成或手动结束。视频首帧不支持真人脸。此卡片和成品不会自动发给群成员。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if conversation.watching(card.id) {
            Button("暂停查询（不会取消服务端任务或扣费）") { conversation.pause(card.id) }
        } else {
            SecureField("方舟 API Key · 仅用于此次操作，不保存", text: $key)
            if !key.isEmpty {
                Text("本次密钥指纹 " + String(mediaDigest(Data(key.utf8)).prefix(12))).font(.caption)
            }
            HStack {
                Button(card.status == .review ? "确认授权并付费生成" : "只继续查询和下载") {
                    guard let room, room == card.room, correctKey else { return }
                    conversation.run(card, room: room, key: key)
                    key = ""
                }.disabled(!correctKey || conversation.busy.contains(card.id) || (card.status == .review && card.reference != nil && reference == nil))
                if card.status == .review {
                    Button("取消") { if let room { conversation.discard(card, room: room) }; key = "" }
                }
            }
        }
    }

    @ViewBuilder private var result: some View {
        if let picture {
            Image(nsImage: picture).resizable().scaledToFit().frame(maxHeight: 360)
            Button("附到当前对话的下一条消息") {
                do { try state.attachMediaImage(card, from: conversation); fileError = "" }
                catch { fileError = "未附图，请检查当前会话、附件数量和图片大小。" }
            }
        }
        if let player { VideoPlayer(player: player).frame(height: 300) }
        Button("另存成品…") {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = card.plan.kind == .image ? "Pack.jpg" : "Pack.mp4"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do { try conversation.store.bytes(card).write(to: url, options: .withoutOverwriting) }
            catch { fileError = "无法另存，请选择不存在的文件名。" }
        }.disabled(player == nil && picture == nil)
    }

    private func loadFiles() async {
        do {
            if card.reference != nil {
                if let data = try? conversation.store.bytes(card, reference: true) { reference = NSImage(data: data) }
                if reference == nil { fileError = "本机参考图已丢失或损坏。" }
            }
            guard card.status == .completed else { return }
            let data = try conversation.store.bytes(card)
            if card.plan.kind == .image {
                _ = try ChatMediaFile.decode(data, expected: card.plan)
                picture = NSImage(data: data)
            } else {
                let url = conversation.store.url(card)
                try await ChatMediaFile.validateMovie(url, bytes: data, plan: card.plan)
                try Task.checkCancellation()
                player = AVPlayer(playerItem: AVPlayerItem(asset: ChatMediaFile.movie(url)))
            }
        } catch { fileError = "本机文件缺失或未通过校验，已停止预览。" }
    }
}
