import Foundation
import PackCore

/// One character per active trial owner connection and room. Ephemeral by
/// design: neither adoption nor editing creates a durable outbox entry.
struct CharacterChat {
    typealias Book = CharacterContinuity
    typealias Field = Book.Field

    struct Adoption {
        let target: AgentRoomReplyTarget
        let scope: Book.Scope
        let book: Book
        let look: Book.Look
        let jpeg: Data
        var summary: String { CharacterChat.describe(look).joined(separator: " · ") }
    }

    struct Draft {
        let target: AgentRoomReplyTarget
        let adoption: UUID?
        let card: MediaCard
        let jpeg: Data?
        let change: String
        let kept: String
    }

    enum Request {
        case adopt([Field: Book.Edit], Set<Field>)
        case edit(Field, String)
        case style(String)
        case forget
    }

    private(set) var adopted: Adoption?
    private(set) var draft: Draft?
    private let ownerSession = UUID() // Rotates on owner/room changes, not an account identifier.
    private static let names: [(Field, String)] = [
        (.hair, "发型"), (.wardrobe, "服装"), (.accessory, "配饰"),
        (.expression, "表情"), (.pose, "姿势"), (.framing, "构图")
    ]

    static let draftNote = "角色模式内的草稿单独保存在本机；普通草稿开启备份后可能同步。"
    static let modeNotice = "角色草稿模式 · 普通消息不发群。先移除附件和回复，说“忘记角色参考”清除本机角色草稿并恢复原群聊草稿。"
    static let starts = ["采用这张图作为角色参考", "把这张图设为角色参考", "采用这张角色参考图"]

    static func adoptionPrefix(_ text: String) -> (entered: Bool, typing: Bool) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return (false, false) }
        if s.hasPrefix("请") { s.removeFirst(); s = s.trimmingCharacters(in: .whitespacesAndNewlines) }
        return (starts.contains { s.hasPrefix($0) }, starts.contains { $0.hasPrefix(s) })
    }
    static let help = "没发送。请附一张图说“采用这张图作为角色参考，锁定发型：黑短发，服装：白衬衫”。之后可说“只把服装改成蓝西装，其他不变”，或“只参考风格：暖色电影感，生成一张图”。" + draftNote

    // Wider than the supported grammar: unclear role edits must not fall
    // through to a normal text broadcast or a generic attached-image plan.
    static func claims(_ text: String) -> Bool {
        let s = text.filter { !$0.isWhitespace }
        func matches(_ pattern: String) -> Bool { s.range(of: pattern, options: .regularExpression) != nil }
        if matches(#"角色参考|人物参考|参考角色|角色设定|采用这(张|版)|(只|仅)(用|要|参考|保留|借鉴).{0,8}风格|风格参考|其他不变|其余不变"#) {
            return true
        }
        // Reserve the field itself, not just fully formed "改成 + value".
        // "只把服装改一下" is a local clarification even without an attachment.
        let field = #"(发型|服装|衣服|配饰|表情|姿势|构图)"#
        return matches(#"(锁定|(只|仅)(把|将)?(换|改|调|修改|更换|调整)?)"# + field)
            || matches(field + #"(改|换|调|变|修改|更换|调整)"#)
    }

    static func parse(_ text: String) throws -> Request {
        guard text.utf8.count <= 1024 else { throw Book.Problem.invalid }
        var words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if words.hasPrefix("请") { words.removeFirst() }
        if words.last == "。" { words.removeLast() }
        if words == "忘记角色参考" || words == "清除角色参考" { return .forget }
        let parts = words.components(separatedBy: CharacterSet(charactersIn: ",，;；\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = parts.first else { throw Book.Problem.clarify }

        if starts.contains(first) {
            guard (2...7).contains(parts.count) else { throw Book.Problem.clarify }
            var fields = [Field: Book.Edit]()
            var locked = Set<Field>()
            for part in parts.dropFirst() {
                let terms = part.components(separatedBy: CharacterSet(charactersIn: ":："))
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                guard terms.count == 2 else { throw Book.Problem.clarify }
                let lock = terms[0].hasPrefix("锁定")
                let name = lock ? String(terms[0].dropFirst(2)) : terms[0]
                guard let field = names.first(where: { $0.1 == name })?.0, fields[field] == nil else {
                    throw Book.Problem.clarify
                }
                fields[field] = .set(try value(terms[1]))
                if lock { locked.insert(field) }
            }
            return .adopt(fields, locked)
        }
        for prefix in ["只参考风格：", "只参考风格:", "仅参考风格：", "仅参考风格:"] where first.hasPrefix(prefix) {
            guard parts.count == 2, ["生成一张图", "生成一张图片"].contains(parts[1]) else {
                throw Book.Problem.clarify
            }
            return .style(try value(String(first.dropFirst(prefix.count))))
        }
        guard parts.count == 1 || (parts.count == 2 && ["其他不变", "其余不变"].contains(parts[1])) else {
            throw Book.Problem.clarify
        }
        for (field, name) in names {
            for prefix in ["只把\(name)改成", "只把\(name)换成", "只改\(name)为", "只换\(name)为"] where first.hasPrefix(prefix) {
                return .edit(field, try value(String(first.dropFirst(prefix.count))))
            }
        }
        throw Book.Problem.clarify
    }

    private static func value(_ word: String) throws -> String {
        let s = word.trimmingCharacters(in: .whitespaces)
        guard s.range(of: #"^[\p{Han}A-Za-z0-9 ]{1,48}$"#, options: .regularExpression) != nil,
              s.range(of: #"还是|或|不确定|随便|改成|改为|换成|换为|再改|去掉|不要|保留|视频|生成|发群|上传|参考|这张|图片|同一张脸|发型|服装|配饰|表情|姿势|构图|另加|同时|并且"#, options: .regularExpression) == nil
        else { throw Book.Problem.clarify }
        return s
    }

    private static func describe(_ look: Book.Look, except: Field? = nil, showLocks: Bool = true) -> [String] {
        names.compactMap { field, name in
            guard field != except, let value = look.fields[field] else { return nil }
            return name + "：" + value + (showLocks && look.locked.contains(field) ? "（锁定）" : "")
        }
    }

    mutating func expire() { draft = nil }

    /// Keep the stripped, previewed JPEG itself, never a mutable file path
    /// or a previously uploaded Hub ID. Submission is a separate decision.
    mutating func apply(_ request: Request, trial: String, target: AgentRoomReplyTarget,
                        anchor: Int?, selected: [PendingAttachment]) throws -> UUID? {
        draft = nil
        let room = target.roomID
        switch request {
        case .forget:
            guard selected.isEmpty else { throw Book.Problem.clarify }
            adopted = nil
            return nil
        case .adopt(let fields, let locks):
            guard selected.count == 1, let selected = selected.first, selected.uploadedID == nil,
                  !selected.uploading, selected.error == nil, let data = selected.preparedBytes else {
                throw Book.Problem.clarify
            }
            let shot = MediaPlan(kind: .image, portrait: false, seconds: 0, prompt: "生成一张图片")
            let jpeg = try ChatMediaFile.reference(data, plan: shot)
            let scope = Book.Scope(trial: trial, owner: ownerSession, room: room, character: UUID())
            var book = Book()
            let look = try book.propose(in: scope, basedOn: 0,
                intent: .selectedIdentity(source: scope, selection: selected.id), edits: fields, lock: locks)
            try book.adopt(look.reviewID, in: scope)
            adopted = Adoption(target: target, scope: scope, book: book, look: look, jpeg: jpeg)
            return look.reviewID
        case .edit(let field, let value):
            guard selected.isEmpty, let base = adopted, base.target == target,
                  base.scope.trial == trial, base.scope.owner == ownerSession, base.scope.room == room,
                  let old = base.look.fields[field], old != value,
                  let name = Self.names.first(where: { $0.0 == field })?.1 else { throw Book.Problem.clarify }
            // A one-off edit never silently changes the adopted baseline.
            var book = base.book
            let look = try book.propose(in: base.scope, basedOn: base.look.version,
                                        intent: .reuseAdoptedIdentity, edits: [field: .set(value)])
            guard look.identitySelection != nil, look.identitySelection == base.look.identitySelection else {
                throw Book.Problem.stale
            }
            let fields = Self.describe(look, showLocks: false).joined(separator: "，")
            let unchanged = ["已采用的角色参考图"] + Self.describe(look, except: field)
            try stage("生成一张图片，按参考图设计角色。" + fields + "。", jpeg: base.jpeg, trial: trial,
                target: target, anchor: anchor, adoption: base.look.reviewID,
                change: "仅本次改动 · \(name)：\(old) → \(value)",
                kept: "保留：" + unchanged.joined(separator: " · ") + "。不保证精确还原同一张脸。")
        case .style(let words):
            // No inheritance: a text-only style draft cannot read an attachment
            // or retain the last look's fields, selection or identity.
            guard selected.count <= 1 else { throw Book.Problem.clarify }
            var fresh = Book()
            let scope = Book.Scope(trial: trial, owner: ownerSession, room: room, character: UUID())
            let look = try fresh.propose(in: scope, basedOn: 0, intent: .styleOnly(words), edits: [:])
            guard look.identitySelection == nil, let style = look.styleWords else { throw Book.Problem.invalid }
            try stage("生成一张图片，仅按文字风格创作新角色：" + style + "。", jpeg: nil, trial: trial,
                target: target, anchor: anchor, adoption: nil, change: "仅用文字风格 · 参考图 0 张",
                kept: "不沿用人物设定，不传图片。本次角色参考已清除。")
            adopted = nil
        }
        return draft?.card.id
    }

    private mutating func stage(_ prompt: String, jpeg: Data?, trial: String, target: AgentRoomReplyTarget,
                                anchor: Int?, adoption: UUID?, change: String, kept: String) throws {
        guard let plan = try MediaPlan.parse(prompt, references: jpeg == nil ? 0 : 1), plan.kind == .image else {
            throw Book.Problem.clarify
        }
        let card = MediaCard(id: UUID(), trial: trial, room: target.roomID, anchor: anchor, plan: plan,
                             reference: jpeg.map(mediaDigest), created: Date())
        draft = Draft(target: target, adoption: adoption, card: card, jpeg: jpeg, change: change, kept: kept)
    }
}
