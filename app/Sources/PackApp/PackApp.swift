import SwiftUI
import CryptoKit
import AppKit
import Security
import PackCore

struct RoomItem: Identifiable {
    let id: Int
    let name: String
    let lastMessageId: Int
}

/// In-memory only. An attachment picked in chat is not consent to publish it
/// to a room. Bind the destination and all staged bytes before asking approval.
struct AttachmentPostReview: Identifiable {
    let id = UUID()
    let target: AgentRoomReplyTarget
    let session: PackTrialLaunch.Session
    let message: FailedChatMessage
    let retry: Bool

    func matches(_ current: FailedChatMessage) -> Bool {
        guard message.id == current.id, message.room == current.room, message.body == current.body,
              message.wireBody == current.wireBody, message.reply == current.reply,
              message.attachments.count == current.attachments.count, !current.attachments.isEmpty else { return false }
        return zip(message.attachments, current.attachments).allSatisfy { pair in
            let (first, second) = pair
            return !second.uploading && second.error == nil && (second.uploadedID ?? 1) > 0
                && first.preparedMIME != nil && first.preparedMIME == second.preparedMIME
                && first.preview != nil && second.preview != nil
                && first.id == second.id && first.uploadedID == second.uploadedID
                && first.preparedBytes != nil && first.preparedBytes == second.preparedBytes
        }
    }
}

enum AgentHubBindingOperationError: LocalizedError {
    case hubUnavailable
    case memberNameAlreadyExists(String)
    case registrationOutcomeUncertain(String)
    case registrationRejected(String)
    case invalidRegistration
    case rollbackFailed(String)
    case differentHub
    case staleMemberIdentity

    var errorDescription: String? {
        switch self {
        case .hubUnavailable:
            return "Hub 未连接或地址不在 Pack 允许范围内。"
        case .memberNameAlreadyExists(let name):
            return "Hub 成员名 \(name) 已被占用；未自动删除现有成员。请核对该成员后再重试。"
        case .registrationOutcomeUncertain(let name):
            return "Hub 登记结果不确定，已保存待核对记录：\(name)。请使用 Agent 管理中的「核对并清理未完成登记」，完成核对后再重新登记。"
        case .registrationRejected(let name):
            return "Hub 明确拒绝登记 \(name)，本机未建立绑定。请检查当前调度员权限及 Hub 返回的成员规则。"
        case .invalidRegistration:
            return "Hub 登记结果缺少有效成员 ID 或成员令牌。"
        case .rollbackFailed(let name):
            return "本机绑定失败，且无法自动清理 Hub 成员 \(name)。请在 Hub 成员列表中核对后手动移除。"
        case .differentHub:
            return "当前 Hub 与此绑定记录的 Hub 不一致；未执行移除。"
        case .staleMemberIdentity:
            return "Hub 成员名称对应的 ID 已变化；为避免误删，已停止操作。"
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published var messages: [RoomMessage] = []
    @Published var tasks: [PackTask] = []
    @Published var members: [MemberInfo] = []
    @Published var connectionNote: String = "未连接"
    @Published var connected: Bool = false
    @Published var connectionFailed: Bool = false
    @Published var roomSummary: RoomSummary?
    @Published var roomLoading = true
    @Published var unreadCounts: [String: Int] = [:]
    @Published var summaryExpanded = true
    @Published var showAddMenu = false
    @Published var showSearch = false
    @Published var notificationStatus = "正在检查系统通知状态"
    @Published var selection: String? = "room" {
        didSet {
            if oldValue != selection && selection != "room" {
                stopLocalExtensionComposer()
                #if DEBUG
                cancelCodexMentionReview()
                #endif
            }
        }
    }
    #if DEBUG
    @Published private(set) var codexMentionPreparation: AgentCodexMentionDispatch.Preparation = .idle
    @Published private(set) var codexMentionReview: AgentCodexRoomTextRoute.Preview?
    var codexMentionDispatch: AgentCodexMentionDispatch? {
        didSet {
            guard oldValue !== codexMentionDispatch else { return }
            let hadReview = oldValue?.preparation == .preparing || oldValue?.preparation == .ready
            oldValue?.onPreparationChange = nil
            oldValue?.cancel()
            codexMentionReview = nil
            setCodexMentionPreparation(hadReview ? .cancelled : .idle)
            if let dispatch = codexMentionDispatch {
                dispatch.onPreparationChange = { [weak self, weak dispatch] phase in
                    guard let self, let dispatch, self.codexMentionDispatch === dispatch else { return }
                    self.setCodexMentionPreparation(phase)
                }
            }
        }
    }

    private func setCodexMentionPreparation(_ phase: AgentCodexMentionDispatch.Preparation) {
        codexMentionPreparation = phase
        switch phase {
        case .idle: break
        case .preparing: lastActionNote = "正在准备本机 Codex 回复。"
        case .ready:
            codexMentionReview = codexMentionDispatch?.preview
            lastActionNote = "本机回复已准备，等待确认。"
        case .notPrepared:
            codexMentionReview = nil
            lastActionNote = "本机 Codex 回复未准备完成。草稿已保留。"
        case .cancelled:
            codexMentionReview = nil
            lastActionNote = "已取消本机 Codex 检查。原群聊草稿已保留。"
        }
    }

    func canConfirmCodexMentionReview(_ id: UUID) -> Bool {
        guard let review = codexMentionReview, review.id == id, currentRoom == review.target.room,
              selection == "room", !composerArchiveFenced else { return false }
        return codexMentionDispatch?.canConfirm(previewID: id) == true
    }

    func confirmCodexMentionReview(_ id: UUID) async -> AgentRoomReplyOutcome {
        guard canConfirmCodexMentionReview(id), let dispatch = codexMentionDispatch else {
            return .notSent("回复已失效或已确认，未发布。")
        }
        // Keep the sheet item until dismissal so it can show the final receipt.
        // The dispatch consumes its approval before awaiting any send.
        return await dispatch.confirm(previewID: id)
    }

    func dismissCodexMentionReview(_ id: UUID) {
        guard codexMentionReview?.id == id else { return }
        cancelCodexMentionReview()
    }

    private func cancelCodexMentionReview() {
        codexMentionReview = nil
        codexMentionDispatch?.cancel()
    }
    #endif
    @Published var extensionChatComposer: AgentExtensionChatComposer?
    @Published var extensionChatPreview: AgentExtensionChatPreview?
    @Published var selectedTaskId: Int?
    @Published var boardFilter: String = "全部"
    @Published var highlightedMessageId: Int?
    @Published var expandedChatTaskId: Int?
    @Published var reviewInputTaskId: Int?
    @Published var reviewInput: String = ""
    @Published var reviewNotes: [Int: String] = [:]
    @Published var taskEvents: [[String: Any]] = []
    @Published var taskEventsTruncated = false
    @Published var taskRuns: [[String: Any]] = []
    @Published var taskTransfers: [[String: Any]] = []
    @Published var detailLoadNote: String = ""
    @Published var hoveredMessageId: Int?
    @Published var editingMessageId: Int?
    @Published var editingMessageText = ""
    private var draftPreferences = PackPreferences.current
    var mediaTrialSession: PackTrialLaunch.Session? { draftPreferences.launch.session }
    @Published var currentRoom = "pack-main" {
        didSet {
            if oldValue != currentRoom {
                stopLocalExtensionComposer()
                #if DEBUG
                cancelCodexMentionReview()
                #endif
                chatMedia?.forgetCharacter()
                if privateDrafts[oldValue] != nil || privateDrafts[currentRoom] != nil { showCurrentDraft() }
            }
            if draftPreferences.launch.session != nil {
                draftPreferences.set(currentRoom, forKey: "workspace.currentRoom")
            }
        }
    }
    @Published var rooms: [RoomItem] = []
    // The same repository ID can be disconnected/reconnected with different
    // settings. Invalidate outstanding reads synchronously on every replacement.
    @Published private(set) var privateExtensionCatalogGeneration = UUID()
    @Published var privateExtensionCatalog: AgentWorkflowCatalog? {
        didSet { privateExtensionCatalogGeneration = UUID() }
    }
    @Published var roomDrafts: [String: String] = PackPreferences.current.dictionary(forKey: "pack.roomDrafts") as? [String: String] ?? [:]
    @Published var showRoomDialog = false
    @Published var roomDialogName = ""
    @Published var roomRenameFrom: String?
    @Published var roomDialogError = ""
    @Published var selectedRoomAgents: Set<String> = []
    @Published var roomSaving = false
    private var roomCreationOperation = UUID()
    @Published var memberRunDurations: [Int: TimeInterval] = [:]
    @Published var memberRunsLoading = false
    @Published var memberSkills: [AssignedSkill] = []
    @Published var memberSkillsStatus = ""
    @Published var showAvatarPicker = false
    @Published var avatarRevision = 0
    @Published var claimingMembers: Set<String> = []
    @Published var hoveredMenuItem: String?
    @Published var avatarTargetName = ""
    @Published var avatarSaving = false
    @Published var avatarSaveError = ""
    @Published var editAvatarSpecies = "fox"
    @Published var editAvatarPalette = "orange"
    @Published var editAvatarAccessory = "none"
    @Published var editAvatarBackground = "cream"
    @Published var decisionsPending: Set<Int> = []
    @Published var decisionErrors: [Int: String] = [:]
    @Published var questionInputs: [Int: String] = [:]
    @Published var questionSending: Set<Int> = []
    @Published var questionErrors: [Int: String] = [:]
    @Published var questionResponderName: String?
    @Published var localQuestionAnswers: [Int: (author: String, body: String)] = [:]
    @Published var alwaysRuleInFlight: Set<Int> = []
    @Published var alwaysRuleErrors: [Int: String] = { (stored: [String: Any]) -> [Int: String] in
        var decoded: [Int: String] = [:]
        for key in stored.keys.sorted() {
            guard let id = Int(key), let text = stored[key] as? String else { continue }
            // Prefer the canonical key written by the current app.
            if key == String(id) || decoded[id] == nil { decoded[id] = text }
        }
        return decoded
    }(PackPreferences.current.dictionary(forKey: "pack.alwaysRuleErrors") ?? [:]) {
        didSet { PackPreferences.current.set(Dictionary(uniqueKeysWithValues: alwaysRuleErrors.map { (String($0.key), $0.value) }), forKey: "pack.alwaysRuleErrors") }
    }
    @Published var alwaysRuleSucceeded = Set(PackPreferences.current.array(forKey: "pack.alwaysRuleSucceeded") as? [Int] ?? []) {
        didSet { PackPreferences.current.set(Array(alwaysRuleSucceeded), forKey: "pack.alwaysRuleSucceeded") }
    }
    @Published var memberRunsFailed: Set<Int> = []
    @Published var selectedMemberName: String?
    @Published var showAddMember = false
    @Published var memberNameInput = ""
    @Published var memberActionError = ""
    @Published var avatarSpecies = "fox"
    @Published var avatarPalette = "orange"
    @Published var avatarAccessory = "none"
    @Published var avatarBackground = "cream"
    @Published var hoveredRoom: String?
    @Published var expandedMessages: Set<Int> = []
    @Published var lastSeenByRoom: [String: Int] = PackPreferences.current.dictionary(forKey: "pack.lastSeen") as? [String: Int] ?? [:]
    @Published var unreadBoundary: Int?
    @Published var showCatalog = false
    @Published var catalogKind = ""
    @Published var catalogItems: [[String: Any]] = []
    @Published var catalogNote = ""
    @Published var catalogArgument = ""
    @Published var chatMedia: ChatMediaConversation?
    @Published var mediaFocus: UUID?
    @Published var attachmentPostReview: AttachmentPostReview?
    @Published var attachmentsByRoom: [String: [PendingAttachment]] = [:] {
        didSet { if !attachments.isEmpty { chatMedia?.expireCharacterDraft() } }
    }
    @Published var attachmentNoticeByRoom: [String: String] = [:]
    @Published var attachmentImages: [Int: NSImage] = [:]
    @Published var attachmentFailures: Set<Int> = []
    private var attachmentLoading: Set<Int> = []
    var attachments: [PendingAttachment] { attachmentsByRoom[currentRoom] ?? [] }
    @Published var artifactPreviewURL: URL?
    @Published var showArtifactPreview = false
    @Published var selectedArtifacts: [Int: Int] = [:]
    @Published var showMemberLogin = false
    @Published var loginTargetName = ""
    @Published var loginTargetProvider: String?
    @Published var memberLoginSaving = false
    @Published var memberHandoffInProgress: String?
    @Published var memberHandoffResults: [String: String] = PackPreferences.current.dictionary(forKey: "pack.memberHandoffResults") as? [String: String] ?? [:]
    @Published var memberRemovalInProgress = false
    @Published var memberRemovalReport = PackPreferences.current.string(forKey: "pack.memberRemovalReport") ?? ""
    @Published var showRemoveMember = false
    @Published var pendingMembers: [String] = PackPreferences.current.stringArray(forKey: "pack.pendingMembers") ?? []
    // Empty values are deliberate: the room stays protected even with an
    // empty composer or after losing the volatile character on reconnect.
    @Published private var privateDrafts: [String: String] = [:]
    // A failed/lost response is not proof that Hub did not archive the room.
    // The trial-local fence survives restart; repeating the explicit
    // archive-to-true operation is safe, reopening the composer is not.
    @Published private var archiveFences = Set<String>()
    @Published private var archiving = [String: UUID]()
    func archiveFenced(_ room: String) -> Bool { archiveFences.contains(room) }
    func archiveInFlight(_ room: String) -> Bool { archiving[room] != nil }
    var composerArchiveFenced: Bool { archiveFenced(currentRoom) }
    var composerArchiveNotice: String {
        archiveInFlight(currentRoom) ? "正在归档，此房间暂不可编辑或发送。"
            : "此房间已请求归档。若房间仍在列表中，可再次确认归档；编辑和发送保持关闭。"
    }

    private struct AdoptionPrefix { let previous: String?; let text: String }
    private var adoptionPrefixes: [String: AdoptionPrefix] = [:]
    var hasCharacterDrafts: Bool { !privateDrafts.isEmpty }
    func hasCharacterDraft(in room: String) -> Bool {
        privateDrafts[room] != nil || (room == currentRoom && chatMedia?.character.adopted != nil)
    }
    var characterModeActive: Bool { hasCharacterDraft(in: currentRoom) }

    private func savePrivateDrafts() {
        draftPreferences.set(privateDrafts, forKey: "chat.privateCharacterDrafts")
    }

    func protectCharacterDraft() {
        guard !composerArchiveFenced, privateDrafts[currentRoom] == nil, mediaTrialSession != nil else { return }
        privateDrafts[currentRoom] = ""
        savePrivateDrafts()
        if roomDrafts[currentRoom] == draftMessage {
            roomDrafts.removeValue(forKey: currentRoom)
            draftPreferences.set(roomDrafts, forKey: "pack.roomDrafts")
        }
    }

    func leaveCharacterMode() {
        guard privateDrafts.removeValue(forKey: currentRoom) != nil else {
            draftMessage = ""
            return
        }
        savePrivateDrafts()
        // Never copy a held correction into the ordinary sender or workspace.
        showCurrentDraft()
    }

    private var loadingWorkspaceDraft = false
    @Published var draftMessage: String = "" {
        didSet {
            if !loadingWorkspaceDraft, composerArchiveFenced || extensionChatComposer != nil {
                // Late callbacks from the ordinary editor cannot change a
                // frozen room draft or copy in-memory extension text into it.
                loadingWorkspaceDraft = true
                draftMessage = oldValue
                loadingWorkspaceDraft = false
                return
            }
            if !draftMessage.isEmpty { chatMedia?.expireCharacterDraft() }
            guard !loadingWorkspaceDraft else { return }
            persistDraft(draftMessage, in: currentRoom)
        }
    }

    private func persistDraft(_ text: String, in room: String) {
        guard !archiveFenced(room) else { return }
        if mediaTrialSession != nil {
            let start = CharacterChat.adoptionPrefix(text)
            let candidate = adoptionPrefixes.removeValue(forKey: room)
            if privateDrafts[room] != nil || start.entered {
                // Enter before persisting the adoption instruction. Preserve
                // the pre-existing normal draft even for incremental typing.
                privateDrafts[room] = text
                savePrivateDrafts()
                if let candidate, roomDrafts[room] == candidate.text {
                    roomDrafts[room] = candidate.previous
                    draftPreferences.set(roomDrafts, forKey: "pack.roomDrafts")
                }
                return
            }
            if start.typing {
                let prior: String?
                if let candidate, roomDrafts[room] == candidate.text { prior = candidate.previous }
                else { prior = roomDrafts[room] }
                adoptionPrefixes[room] = AdoptionPrefix(previous: prior, text: text)
            }
        }
        if text.isEmpty && draftPreferences.launch.session != nil {
            roomDrafts.removeValue(forKey: room)
        } else {
            roomDrafts[room] = text
        }
        draftPreferences.set(roomDrafts, forKey: "pack.roomDrafts")
    }

    @Published var replyByRoom: [String: ReplySnapshot] = [:]
    @Published var sendingReply: ReplySnapshot?
    @Published var sendingMessage: String?
    @Published var sendingRoom: String?
    @Published var sendingFailedID: UUID?
    @Published var failedMessagesByRoom: [String: [FailedChatMessage]] = [:]
    @Published var failedMessageNotices: [UUID: String] = [:]
    /// Draft text at the moment the user dismissed the @-mention popup
    /// (Esc / click elsewhere); the popup stays hidden while the draft
    /// still equals this, and reappears as soon as the text changes.
    @Published var mentionDismissedText: String?
    @Published var composerFocusRequest = 0
    @Published var showCreateTask: Bool = false
    @Published var showInlineTask: Bool = false
    @Published var inlineTaskSending = false
    @Published var inlineTaskError = ""
    @Published var showSidebar: Bool = true
    @Published var sidebarPinned: Bool = false
    @Published var roomExpanded: Bool = true
    @Published var newTitle: String = ""
    @Published var newBody: String = ""
    @Published var newAssignee: String = "absent"
    @Published var newNeedsApproval: Bool = false
    @Published var newUrgent = false
    @Published var urgentUpdating: Set<Int> = []
    @Published var urgentErrors: [Int: String] = [:]
    @Published var rejectReasons: [Int: String] = [:]
    @Published var lastActionNote: String = ""
    @Published var settingsHubURL = ""
    @Published var settingsMessage = ""
    @Published var settingsAddrToken = ""
    @Published var addrTokenStatus = "地址源令牌未配置"
    @Published var credentialStatus = "正在检查凭证…"
    @Published var showOnboarding = false
    @Published var approvalDefault: Bool = PackPreferences.current.bool(forKey: "pack.approvalDefault") {
        didSet { PackPreferences.current.set(approvalDefault, forKey: "pack.approvalDefault") }
    }
    @Published var appRefreshSeconds: Int = (PackPreferences.current.integer(forKey: "pack.appRefreshSeconds") > 0 ? PackPreferences.current.integer(forKey: "pack.appRefreshSeconds") : 15) {
        didSet { PackPreferences.current.set(appRefreshSeconds, forKey: "pack.appRefreshSeconds") }
    }

    private var client: HubClient?
    private var ownerClient: HubClient?
    private var pollTask: Task<Void, Never>?
    private var storedHubURL = ""
    private var manualHubURLSaved = false
    private var lastHubDiscoveryUptime: TimeInterval?
    private var discoveryInProgress = false
    @Published private(set) var clientGeneration = 0
    private var roomCatalogClientGeneration: Int?
    private var memberSnapshotRequest = 0
    private var lastAppliedMemberSnapshotRequest = 0
    private var consecutiveRefreshFailures = 0
    private let hubDiscoveryInterval: TimeInterval = 60
    private let hubDiscoveryTimeout: TimeInterval = 5
    private let taskListPageSize = 100
    private let taskListMaxPages = 10
    private var roomGeneration = 0
    private var unreadTask: Task<Void, Never>?
    private var notificationDiff = NotificationDiff()
    private var decisionRooms: [Int: String] = [:]
    private var pendingNotification: (kind: String, room: String, id: Int?, member: String?)?

    /// Displaying a missing draft is not an edit. In particular, do not turn a
    /// synced deletion into an empty string on receipt or the next app launch.
    func loadWorkspaceDrafts(from preferences: PackPreferences = .current) {
        stopLocalExtensionComposer()
        #if DEBUG
        cancelCodexMentionReview()
        #endif
        chatMedia?.forgetCharacter()
        if chatMedia?.store.session != preferences.launch.session { chatMedia = nil }
        if draftPreferences.launch.session != preferences.launch.session { archiving = [:] }
        draftPreferences = preferences
        archiveFences = preferences.launch.session == nil ? [] :
            Set((preferences.stringArray(forKey: "chat.requestedArchiveRooms") ?? []).filter { $0 != "pack-main" })
        adoptionPrefixes = [:]
        privateDrafts = preferences.launch.session == nil ? [:] :
            (preferences.dictionary(forKey: "chat.privateCharacterDrafts") as? [String: String] ?? [:])
        if let session = preferences.launch.session, chatMedia == nil {
            chatMedia = ChatMediaConversation(session: session, owner: self)
        }
        if let receipt = WorkspaceHeader.takeReceipt(from: preferences) {
            currentRoom = receipt.room
        } else if preferences.launch.session != nil,
                  let room = preferences.string(forKey: "workspace.currentRoom"), !room.isEmpty {
            currentRoom = room
        }
        roomDrafts = preferences.dictionary(forKey: "pack.roomDrafts") as? [String: String] ?? [:]
        lastSeenByRoom = preferences.dictionary(forKey: "pack.lastSeen") as? [String: Int] ?? [:]
        showCurrentDraft()
        if preferences.launch.session != nil {
            preferences.set(roomDrafts, forKey: "pack.roomDrafts")
        }
    }

    func showCurrentDraft() {
        loadingWorkspaceDraft = true
        draftMessage = privateDrafts[currentRoom] ?? roomDrafts[currentRoom] ?? ""
        loadingWorkspaceDraft = false
    }

    func start() {
        guard pollTask == nil else { return }
        loadWorkspaceDrafts()
        PackNotifications.shared.start(state: self)
        newNeedsApproval = approvalDefault
        refreshAddrTokenStatus()
        let loaded = PackConfig.load()
        credentialStatus = loaded.credentialStatus
        guard let cfg = loaded.config else {
            connectionNote = loaded.credentialStatus
            roomLoading = false
            showOnboarding = true
            return
        }
        guard installInitialClients(cfg) else { return }
        pollTask = Task { [weak self] in
            _ = await self?.followPublishedHubURL()
            while !Task.isCancelled {
                await self?.refresh()
                let seconds = max(5, self?.appRefreshSeconds ?? 15)
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            }
        }
    }

    /// Connection setup is separate from Keychain, notifications and polling.
    func installInitialClients(_ cfg: PackConfig) -> Bool {
        guard client == nil, ownerClient == nil, PackHubURLPolicy.isAllowed(cfg.hubUrl),
              (draftPreferences.launch.session == nil && !PackTrialLaunch.current.isCandidate)
                || cfg.hubUrl == PackTrialLaunch.hubURL else { return false }
        settingsHubURL = cfg.hubUrl
        storedHubURL = cfg.hubUrl
        client = HubClient(cfg: cfg)
        if let ownerToken = cfg.ownerToken, !ownerToken.isEmpty {
            var ownerCfg = cfg
            ownerCfg.token = ownerToken
            ownerClient = HubClient(cfg: ownerCfg)
        }
        return true
    }

    func refresh() async {
        guard let client else { return }
        let room = currentRoom
        let generation = roomGeneration
        let currentClientGeneration = clientGeneration
        do {
            let roomRes = try await client.call(name: "room_list")
            let msgRes = try await client.call(name: "room_read_new",
                                               args: ["room": room, "since_id": 0, "limit": 200, "tail": true])
            let taskRows = try await loadTaskPages(client, room: room)
            memberSnapshotRequest += 1
            let memberRequest = memberSnapshotRequest
            let memRes = try await client.call(name: "member_list")
            let summaryRes = try? await client.call(name: "room_summary_get", args: ["room": room])
            guard room == currentRoom, generation == roomGeneration, currentClientGeneration == clientGeneration else { return }
            if let summaryRes { roomSummary = summaryVal(summaryRes) }
            roomCatalogClientGeneration = nil
            if let arr = roomRes["rooms"] as? [[String: Any]] {
                let updated = arr.map { RoomItem(id: intVal($0["id"]), name: ($0["name"] as? String) ?? "?", lastMessageId: intVal($0["last_message_id"])) }.reversed()
                for item in updated where rooms.first(where: { $0.id == item.id })?.lastMessageId != item.lastMessageId {
                    unreadCounts.removeValue(forKey: item.name)
                }
                roomCatalogClientGeneration = currentClientGeneration
                rooms = Array(updated)
            }
            guard let arr = msgRes["messages"] as? [[String: Any]] else { throw HubError.badResponse("missing messages") }
            do {
                let parsedMessages = arr.map {
                    RoomMessage(id: intVal($0["id"]), author: ($0["author"] as? String) ?? "?",
                                kind: ($0["kind"] as? String) ?? "chat", body: ($0["body"] as? String) ?? "",
                                taskId: optIntVal($0["task_id"]), createdAt: doubleVal($0["created_at"]),
                                deleted: boolVal($0["deleted"]), edited: boolVal($0["edited"]),
                                attachments: (($0["attachments"] as? [[String: Any]]) ?? []).compactMap { item in
                                    guard let id = optIntVal(item["id"]), id > 0, let mime = item["mime"] as? String else { return nil }
                                    return MessageAttachment(id: id, mime: mime, size: intVal(item["size"]), filename: (item["filename"] as? String) ?? "图片")
                                }, replyToId: optIntVal($0["reply_to_id"]), questionPayload: QuestionPayload.parse($0["payload"]))
                }
                if roomLoading { messages = parsedMessages }
                else { withAnimation(DesignTokens.animStd) { messages = parsedMessages } }
            }
            if messages.contains(where: { $0.kind == "question" }) {
                let answerClient = ownerClient ?? client
                let identity = try? await answerClient.call(name: "heartbeat")
                guard room == currentRoom, generation == roomGeneration, currentClientGeneration == clientGeneration else { return }
                questionResponderName = identity?["member"] as? String
            }
            do {
                let arr = taskRows
                let previousTasks = tasks
                let updatedTasks = arr.map {
                    PackTask(id: intVal($0["id"]), title: ($0["title"] as? String) ?? "",
                             body: ($0["body"] as? String) ?? "", status: ($0["status"] as? String) ?? "",
                             assignee: optStringVal($0["assignee"]), attempts: intVal($0["attempts"]),
                             result: optStringVal($0["result"]), leaseExpires: optDoubleVal($0["lease_expires"]),
                             updatedAt: doubleVal($0["updated_at"]),
                             envelope: envelopeVal($0["envelope"]),
                             failClass: optStringVal($0["fail_class"]),
                             nextClaimAt: optDoubleVal($0["next_claim_at"]),
                             schedAt: optDoubleVal($0["sched_at"]),
                             createdBy: optStringVal($0["created_by"]), reviewNote: optStringVal($0["review_note"]),
                             urgent: boolVal($0["urgent"]), queueAhead: optIntVal($0["queue_ahead"]),
                             collaborationStepStatus: optStringVal($0["collaboration_step_status"]))
                }
                if !roomLoading {
                    let claimed = Set(updatedTasks.compactMap { task -> String? in
                        guard ["claimed", "working"].contains(task.status),
                              let previous = previousTasks.first(where: { $0.id == task.id }),
                              ["open", "released"].contains(previous.status) else { return nil }
                        return task.assignee
                    })
                    if !claimed.isEmpty {
                        withAnimation(DesignTokens.animFast) { claimingMembers.formUnion(claimed) }
                        Task {
                            try? await Task.sleep(nanoseconds: DesignTokens.memberClaimHighlightNanoseconds)
                            withAnimation(DesignTokens.animFast) { claimingMembers.subtract(claimed) }
                        }
                    }
                    withAnimation(DesignTokens.animStd) { tasks = updatedTasks }
                } else { tasks = updatedTasks }
            }
            if memberRequest > lastAppliedMemberSnapshotRequest,
               let arr = memRes["members"] as? [[String: Any]] {
                lastAppliedMemberSnapshotRequest = memberRequest
                members = arr.map {
                    MemberInfo(name: ($0["name"] as? String) ?? "?", role: ($0["role"] as? String) ?? "",
                               profile: optStringVal($0["profile"]),
                               avatar: avatarVal($0["avatar"]),
                               lastHeartbeat: optDoubleVal($0["last_heartbeat"]),
                               provider: optStringVal($0["provider"]).flatMap { $0.isEmpty ? nil : $0 },
                               loginState: optStringVal($0["login_state"]),
                               kind: optStringVal($0["kind"]),
                               accessMode: optStringVal($0["access_mode"]),
                               quotaWeekUsedPct: optDoubleVal($0["quota_week_used_pct"]),
                               quotaWeekResetAt: optDoubleVal($0["quota_week_reset_at"]),
                               quotaExtraLeft: optIntVal($0["quota_extra_left"]),
                               quotaUpdatedAt: optDoubleVal($0["quota_updated_at"]),
                               weekDone: ($0["week_done"] as? NSNumber)?.intValue)
                }
            }
            roomLoading = false
            connected = true
            consecutiveRefreshFailures = 0
            connectionFailed = false
            connectionNote = "已连接"
            for (taskId, decisionRoom) in decisionRooms where decisionRoom == room && tasks.contains(where: { $0.id == taskId }) && !pendingApprovals.contains(where: { $0.taskId == taskId }) {
                decisionsPending.remove(taskId)
                decisionRooms.removeValue(forKey: taskId)
            }
            processNotificationSnapshot(room: room)
            if let target = pendingNotification, target.room == room {
                pendingNotification = nil
                navigateNotification(kind: target.kind, id: target.id, member: target.member)
            }
            let snapshot = rooms
            if unreadTask == nil {
                unreadTask = Task { [weak self] in
                    await self?.refreshUnreadCounts(snapshot)
                    self?.unreadTask = nil
                }
            }
            scheduleMarkRoomRead(room, generation: generation)
        } catch {
            guard room == currentRoom, generation == roomGeneration, currentClientGeneration == clientGeneration else { return }
            roomLoading = false
            connected = false
            connectionFailed = true
            connectionNote = "连接中断，重试中"
            consecutiveRefreshFailures += 1
            if consecutiveRefreshFailures >= 2, await followPublishedHubURL(rebuildOnFailure: true) { await refresh() }
        }
    }

    private func loadTaskPages(_ client: HubClient, room: String) async throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        for page in 0..<taskListMaxPages {
            let result = try await client.call(name: "task_list", args: ["offset": page * taskListPageSize, "room": room])
            guard let batch = result["tasks"] as? [[String: Any]] else { throw HubError.badResponse("missing tasks") }
            rows.append(contentsOf: batch)
            if batch.count < taskListPageSize { break }
        }
        return rows
    }

    private func processNotificationSnapshot(room: String) {
        let approvals = pendingApprovals
        let reviews = tasks.filter { $0.status == "review" }
        let heartbeats = Dictionary(uniqueKeysWithValues: members.compactMap { member -> (String, Double)? in
            guard member.role == "member", member.name != "owner", let heartbeat = member.lastHeartbeat else { return nil }
            return (member.name, heartbeat)
        })
        let changes = notificationDiff.changes(room: room, approvals: Set(approvals.map(\.id)), reviews: Set(reviews.map(\.id)), heartbeats: heartbeats,
                                               now: Date().timeIntervalSince1970, onlineSeconds: DesignTokens.memberOnlineSeconds, offlineSeconds: DesignTokens.offlineAlertSeconds)
        let badge = approvals.count + reviews.count
        NSApp?.dockTile.badgeLabel = badge > 0 ? String(badge) : nil
        for message in approvals where changes.approvals.contains(message.id) {
            let task = tasks.first { $0.id == message.taskId }
            PackNotifications.shared.send(kind: "approval", room: room, id: message.id, title: "待批准", body: "\(message.author) · \(task?.title ?? message.body)")
        }
        for task in reviews where changes.reviews.contains(task.id) {
            PackNotifications.shared.send(kind: "review", room: room, id: task.id, title: "交活待验收", body: "\(task.assignee ?? "成员") · #\(task.id) \(task.title)")
        }
        for member in changes.offline.sorted() {
            PackNotifications.shared.send(kind: "offline", room: room, member: member, title: "成员已离线", body: "\(member) 已超过 10 分钟没有心跳")
        }
    }

    func openNotification(kind: String, room: String, id: Int?, member: String?) {
        if kind == "offline" { navigateNotification(kind: kind, id: id, member: member); return }
        guard !room.isEmpty else { return }
        if room != currentRoom || roomLoading {
            pendingNotification = (kind, room, id, member)
            if room != currentRoom { selectRoom(room) } else { Task { await refresh() } }
        } else { navigateNotification(kind: kind, id: id, member: member) }
    }

    private func navigateNotification(kind: String, id: Int?, member: String?) {
        switch kind {
        case "approval":
            if let id, messages.contains(where: { $0.id == id }) { selection = "room"; highlightedMessageId = id }
            else { selection = "approvals" }
        case "review":
            if let id, tasks.contains(where: { $0.id == id }) { openTaskDetail(id) }
            else { selection = "tasks"; selectedTaskId = nil }
        case "offline":
            selection = "members"
            selectedMemberName = member.flatMap { name in members.contains(where: { $0.name == name }) ? name : nil }
        default: break
        }
    }

    var hasUnreadRooms: Bool { rooms.contains { hasUnread($0) } }

    func hasUnread(_ room: RoomItem) -> Bool {
        room.lastMessageId > (lastSeenByRoom[room.name] ?? 0) && !(room.name == currentRoom && selection == "room" && !roomLoading)
    }

    private func refreshUnreadCounts(_ snapshot: [RoomItem]) async {
        guard let client else { return }
        for room in snapshot {
            let seen = lastSeenByRoom[room.name] ?? 0
            guard hasUnread(room) else { unreadCounts.removeValue(forKey: room.name); continue }
            do {
                var cursor = seen
                var count = 0
                while cursor < room.lastMessageId {
                    let result = try await client.call(name: "room_read_new", args: ["room": room.name, "since_id": cursor, "limit": 200])
                    guard let rows = result["messages"] as? [[String: Any]], !rows.isEmpty else { break }
                    let inSnapshot = rows.filter { intVal($0["id"]) <= room.lastMessageId }
                    count += inSnapshot.count
                    guard let last = rows.last.map({ intVal($0["id"]) }), last > cursor else { break }
                    cursor = last
                }
                guard (lastSeenByRoom[room.name] ?? 0) == seen,
                      rooms.first(where: { $0.id == room.id })?.lastMessageId == room.lastMessageId,
                      hasUnread(room), cursor >= room.lastMessageId else { continue }
                unreadCounts[room.name] = count
            } catch { unreadCounts.removeValue(forKey: room.name) }
        }
    }

    private func scheduleMarkRoomRead(_ room: String, generation: Int) {
        guard selection == "room", let last = messages.last?.id,
              last > (lastSeenByRoom[room] ?? 0) else { return }
        Task {
            try? await Task.sleep(nanoseconds: DesignTokens.unreadReadDelayNanoseconds)
            guard room == currentRoom, generation == roomGeneration, selection == "room", !roomLoading else { return }
            lastSeenByRoom[room] = max(lastSeenByRoom[room] ?? 0, last)
            PackPreferences.current.set(lastSeenByRoom, forKey: "pack.lastSeen")
            unreadCounts.removeValue(forKey: room)
            unreadBoundary = nil
        }
    }

    // MARK: - derived

    var selectedTask: PackTask? { tasks.first { $0.id == selectedTaskId } }

    private func refreshAddrTokenStatus() {
        guard !PackTrialLaunch.current.isCandidate else {
            addrTokenStatus = "试用模式无需地址源令牌"
            return
        }
        let status = AddressSource.status()
        addrTokenStatus = status == errSecSuccess ? "地址源令牌已存入钥匙串" : (status == errSecItemNotFound ? "地址源令牌未配置" : "地址源令牌状态无法读取")
    }

    func saveAddrToken() {
        if PackTrialLaunch.current.isCandidate {
            settingsAddrToken = ""
            addrTokenStatus = "试用模式无需地址源令牌"
            return
        }
        let status = AddressSource.save(settingsAddrToken)
        settingsAddrToken = ""
        if status == errSecSuccess || status == errSecItemNotFound { refreshAddrTokenStatus() }
        else { addrTokenStatus = "地址源令牌保存失败（钥匙串状态 \(status)）" }
    }

    func saveHubURL() {
        if persistHubURL(settingsHubURL.trimmingCharacters(in: .whitespacesAndNewlines), manual: true) {
            Task { await refresh() }
        }
    }

    // Manual and automatic updates share the same atomic configuration write
    // and credential reload. Automatic failures leave settings silent.
    private func persistHubURL(_ text: String, manual: Bool) -> Bool {
        func fail(_ message: String) -> Bool {
            if manual { settingsMessage = message }
            return false
        }
        guard !PackTrialLaunch.current.isCandidate else { return fail("试用 App 使用启动器指定的测试 Hub。") }
        guard let parts = URLComponents(string: text), ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else {
            return fail("地址格式无效，请使用不带凭证或查询参数的 HTTP(S) 地址。")
        }
        let path = PackConfig.configurationURL
        do {
            let loaded = PackConfig.load()
            credentialStatus = loaded.credentialStatus
            guard var cfg = loaded.config else { return fail("无法读取本机凭证") }
            let data = try Data(contentsOf: path)
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return fail("配置格式无效") }
            object["hubUrl"] = text
            let updated = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            let temporary = path.deletingLastPathComponent().appendingPathComponent(".config-\(UUID().uuidString).tmp")
            guard FileManager.default.createFile(atPath: temporary.path, contents: updated, attributes: [.posixPermissions: 0o600]) else { return fail("无法创建安全的配置临时文件") }
            defer { try? FileManager.default.removeItem(at: temporary) }
            _ = try FileManager.default.replaceItemAt(path, withItemAt: temporary)
            if manual { manualHubURLSaved = true }
            storedHubURL = text
            cfg.hubUrl = text
            installHubClients(cfg)
            settingsHubURL = text
            if manual { settingsMessage = "地址已保存，正在连接" }
            return true
        } catch { return fail("保存失败，请检查本机配置后重试") }
    }

    private func installHubClients(_ cfg: PackConfig) {
        chatMedia?.forgetCharacter()
        clientGeneration += 1
        roomCatalogClientGeneration = nil
        questionResponderName = nil
        localQuestionAnswers.removeAll()
        client = HubClient(cfg: cfg)
        if let token = cfg.ownerToken, !token.isEmpty {
            var ownerCfg = cfg; ownerCfg.token = token; ownerClient = HubClient(cfg: ownerCfg)
        } else { ownerClient = nil }
    }

    private func rebuildHubClients() -> Bool {
        let loaded = PackConfig.load()
        credentialStatus = loaded.credentialStatus
        guard var cfg = loaded.config else { return false }
        cfg.hubUrl = storedHubURL
        installHubClients(cfg)
        return true
    }

    private func followPublishedHubURL(rebuildOnFailure: Bool = false) async -> Bool {
        guard !discoveryInProgress, rebuildOnFailure || !manualHubURLSaved else { return false }
        if !PackHubURLPolicy.allowsPublishedDiscovery(storedHubURL, pinned: PackConfig.pinHubAtLaunch) {
            return rebuildOnFailure && rebuildHubClients()
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastHubDiscoveryUptime, now - last < hubDiscoveryInterval { return false }
        lastHubDiscoveryUptime = now
        discoveryInProgress = true
        defer { discoveryInProgress = false }
        if manualHubURLSaved { return rebuildOnFailure && rebuildHubClients() }
        let generation = clientGeneration
        if let value = await AddressSource.privateURL(timeout: hubDiscoveryTimeout) {
            guard generation == clientGeneration, !manualHubURLSaved else { return false }
            if value != storedHubURL, persistHubURL(value, manual: false) { return true }
            if value == storedHubURL { return rebuildOnFailure && rebuildHubClients() }
        }
        guard generation == clientGeneration, !manualHubURLSaved else { return false }
        guard let source = URL(string: "https://raw.githubusercontent.com/cyou1314/Pack/main/runtime/hub-url.txt") else {
            return rebuildOnFailure && rebuildHubClients()
        }
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: hubDiscoveryTimeout)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            NSLog("地址源 raw.githubusercontent.com HTTP %d", (response as? HTTPURLResponse)?.statusCode ?? 0)
            // A manual save or another client change while the request was in flight wins.
            guard generation == clientGeneration, !manualHubURLSaved else { return false }
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               let parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
               let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
               parts.query == nil, parts.fragment == nil, value != storedHubURL,
               persistHubURL(value, manual: false) { return true }
        } catch {
            guard generation == clientGeneration, !manualHubURLSaved else { return false }
        }
        return rebuildOnFailure && generation == clientGeneration && rebuildHubClients()
    }

    func toggleMember(_ name: String) {
        selectedMemberName = selectedMemberName == name ? nil : name
        selection = "members"
    }

    func loadMemberRunDurations(_ name: String, taskIds: [Int]) async {
        memberRunDurations = [:]; memberRunsFailed = []
        guard let client else { memberRunsFailed = Set(taskIds); memberRunsLoading = false; return }
        memberRunsLoading = true
        for id in taskIds {
            guard !Task.isCancelled, selectedMemberName == name else { return }
            do {
                let result = try await client.call(name: "task_audit", args: ["task_id": id])
                guard !Task.isCancelled, selectedMemberName == name else { return }
                let runs = (result["runs"] as? [[String: Any]]) ?? []
                if let run = runs.last(where: { ($0["member"] as? String) == name && ($0["status"] as? String) == "closed" && optDoubleVal($0["started_at"]) != nil && optDoubleVal($0["ended_at"]) != nil }),
                   let start = optDoubleVal(run["started_at"]), let end = optDoubleVal(run["ended_at"]), end >= start {
                    memberRunDurations[id] = end - start
                }
            } catch {
                guard !Task.isCancelled, selectedMemberName == name else { return }
                memberRunsFailed.insert(id)
            }
        }
        if selectedMemberName == name { memberRunsLoading = false }
    }

    func loadMemberSkills(_ name: String) async {
        memberSkills = []; memberSkillsStatus = "正在读取技能…"
        guard let client else { memberSkillsStatus = "技能读取失败：中枢未连接"; return }
        do {
            let response = try await client.call(name: "skill_list")
            guard !Task.isCancelled, selectedMemberName == name else { return }
            guard let skills = response["skills"] as? [[String: Any]], skills.allSatisfy({ $0["assignees"] is [[String: Any]] }) else {
                memberSkillsStatus = "技能读取失败：中枢未返回指派信息"; return
            }
            memberSkills = skills.compactMap { skill in
                guard let assignments = skill["assignees"] as? [[String: Any]],
                      assignments.contains(where: { ($0["member"] as? String) == name && boolVal($0["enabled"]) }),
                      let skillName = skill["name"] as? String else { return nil }
                let version = skill["version"].map { String(describing: $0) } ?? "未知版本"
                return AssignedSkill(name: skillName, version: version)
            }
            memberSkillsStatus = memberSkills.isEmpty ? "暂无已启用技能" : ""
        } catch {
            if !Task.isCancelled && selectedMemberName == name { memberSkillsStatus = "技能读取失败，请稍后重试" }
        }
    }

    func openAvatarPicker(_ member: MemberInfo) {
        avatarTargetName = member.name
        editAvatarSpecies = member.avatar?.species ?? "fox"
        editAvatarPalette = member.avatar?.palette ?? "orange"
        editAvatarAccessory = member.avatar?.accessory ?? "none"
        editAvatarBackground = member.avatar?.bg ?? "cream"
        avatarSaveError = ""
        showAvatarPicker = true
    }

    func restoreDesignedAvatar() {
        guard !avatarSaving else { return }
        var customNames = Set(PackPreferences.current.stringArray(forKey: "pack.customAvatarNames") ?? [])
        customNames.remove(avatarTargetName)
        PackPreferences.current.set(Array(customNames), forKey: "pack.customAvatarNames")
        avatarRevision += 1
        showAvatarPicker = false
    }

    func saveMemberAvatar() {
        guard !avatarSaving, let client else { return }
        let name = avatarTargetName
        let combo = ["species": editAvatarSpecies, "palette": editAvatarPalette, "accessory": editAvatarAccessory, "bg": editAvatarBackground]
        guard let bytes = try? JSONSerialization.data(withJSONObject: combo, options: [.sortedKeys]) else { avatarSaveError = "头像组合无法编码"; return }
        avatarSaving = true; avatarSaveError = ""
        Task {
            defer { avatarSaving = false }
            do {
                _ = try await client.call(name: "member_avatar_set", args: ["name": name, "avatar_combo": String(decoding: bytes, as: UTF8.self)])
                var customNames = Set(PackPreferences.current.stringArray(forKey: "pack.customAvatarNames") ?? [])
                customNames.insert(name)
                PackPreferences.current.set(Array(customNames), forKey: "pack.customAvatarNames")
                avatarRevision += 1
                showAvatarPicker = false
                await refresh()
            } catch let error as HubError {
                switch error {
                case .toolError(let message), .badResponse(let message): avatarSaveError = message
                }
            } catch { avatarSaveError = error.localizedDescription }
        }
    }

    func memberStatus(_ member: MemberInfo) -> String {
        if let login = loginStatus(member.loginState) { return login }
        if member.quotaExhausted { return "额度耗尽" }
        if let task = tasks.first(where: { $0.assignee == member.name && ["claimed", "working"].contains($0.status) }) { return "执行中 · #\(task.id)" }
        if member.isOnline { return "在线" }
        if pendingMembers.contains(member.name) && member.lastHeartbeat == nil { return "接入中 · 等待登录" }
        return "离线"
    }

    func loginStatus(_ value: String?) -> String? {
        switch value {
        case "pending": return "接入中 · 等待登录"
        case "logged_in": return "已登录 · 待引擎接入"
        case "expired": return "登录已失效 · 待重新登录"
        default: return nil
        }
    }

    func openMemberLogin(_ member: MemberInfo) {
        loginTargetName = member.name
        loginTargetProvider = member.provider
        memberActionError = ""
        showMemberLogin = true
    }

    func completeMemberLogin() {
        guard !memberLoginSaving else { return }
        guard let client else { memberActionError = "中枢未连接，登录状态未保存"; return }
        let name = loginTargetName
        memberLoginSaving = true
        memberActionError = ""
        Task {
            defer { memberLoginSaving = false }
            do {
                _ = try await client.call(name: "member_login_state_set", args: ["name": name, "state": "logged_in"])
                showMemberLogin = false
                await refresh()
            } catch let error as HubError {
                switch error {
                case .toolError(let message), .badResponse(let message): memberActionError = "登录状态保存失败：\(message)"
                }
            } catch { memberActionError = "登录状态保存失败：\(error.localizedDescription)" }
        }
    }

    private func saveHandoffResult(_ name: String, _ result: String) {
        memberHandoffResults[name] = "\(Date().formatted()) · \(result)"
        PackPreferences.current.set(memberHandoffResults, forKey: "pack.memberHandoffResults")
    }

    private func applyEngineState(_ state: String, member: String) async -> String {
        guard state == "needs_login" else { return state == "not_found" ? "引擎无此账号" : "引擎状态：\(state)" }
        guard let client else { return "引擎会话已失效；中枢未连接，失效状态未写回" }
        do {
            _ = try await client.call(name: "member_login_state_set", args: ["name": member, "state": "expired"])
            await refresh()
            return "引擎会话已失效，已标记待重新登录"
        } catch { return "引擎会话已失效，但中枢状态写回失败：\(error.localizedDescription)" }
    }

    func checkMemberEngine(_ member: MemberInfo) {
        guard !PackTrialLaunch.current.isCandidate, memberHandoffInProgress == nil else { return }
        memberHandoffInProgress = member.name
        Task {
            defer { memberHandoffInProgress = nil }
            do { saveHandoffResult(member.name, await applyEngineState(try await MemberHandoff.operation("status", member: member.name), member: member.name)) }
            catch { saveHandoffResult(member.name, "状态查询失败：\(error.localizedDescription)") }
        }
    }

    func handoffMember(_ member: MemberInfo) {
        guard !PackTrialLaunch.current.isCandidate,
              memberHandoffInProgress == nil, member.loginState == "logged_in" else { return }
        memberHandoffInProgress = member.name
        Task {
            defer { memberHandoffInProgress = nil }
            do {
                let (result, state) = try await MemberHandoff.perform(member: member.name)
                let suffix = state == "needs_login" ? " · " + (await applyEngineState(state, member: member.name)) : ""
                saveHandoffResult(member.name, result + suffix)
            } catch { saveHandoffResult(member.name, "交接失败：\(error.localizedDescription)") }
        }
    }

    func registerMember() {
        guard let client else { memberActionError = "中枢未连接"; return }
        let name = memberNameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { memberActionError = "请输入成员名称"; return }
        Task {
            do {
                let combo = ["species": avatarSpecies, "palette": avatarPalette, "accessory": avatarAccessory, "bg": avatarBackground]
                let data = try JSONSerialization.data(withJSONObject: combo, options: [.sortedKeys])
                let response = try await client.call(name: "member_register", args: ["name": name, "avatar_combo": String(decoding: data, as: UTF8.self), "provider": "muse"])
                guard let token = response["token"] as? String, let bytes = token.data(using: .utf8) else { memberActionError = "登记结果缺少凭证，请联系调度员处理"; return }
                let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: PackTrialLaunch.current.service("member", regular: "com.cyou.pack.member"), kSecAttrAccount as String: name, kSecValueData as String: bytes, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
                let result = SecItemAdd(query as CFDictionary, nil)
                guard result == errSecSuccess else { memberActionError = "成员已登记，但凭证未能存入钥匙串；请联系调度员重置"; return }
                if !pendingMembers.contains(name) { pendingMembers.append(name); PackPreferences.current.set(pendingMembers, forKey: "pack.pendingMembers") }
                showAddMember = false; memberNameInput = ""; selectedMemberName = name; selection = "members"
                await refresh()
            } catch { memberActionError = "登记未完成，请检查名称和头像组合后重试" }
        }
    }

    func removeSelectedMember() {
        guard !memberRemovalInProgress, let name = selectedMemberName, name != "owner", name != "dispatcher", let client else { return }
        memberRemovalInProgress = true
        let isProviderMember = members.first(where: { $0.name == name })?.provider == "muse"
        Task {
            defer { memberRemovalInProgress = false }
            var lines: [String] = []
            do { lines.append(try await MemberLoginWebView.removeStore(for: name) ? "登录分区：已清除" : "登录分区：无记录") }
            catch { lines.append("登录分区：清除失败（\(error.localizedDescription)）") }
            if isProviderMember, !PackTrialLaunch.current.isCandidate {
                do {
                    let status = try await MemberHandoff.operation("remove", member: name)
                    lines.append(status == "not_found" ? "引擎账号与分区：无此账号" : "引擎账号与分区：已清除")
                } catch { lines.append("引擎账号与分区：清除失败（\(error.localizedDescription)）") }
            } else if PackTrialLaunch.current.isCandidate {
                lines.append("试用 App 未连接本机引擎")
            } else { lines.append("引擎账号与分区：非登录容器成员，未操作") }
            do {
                _ = try await client.call(name: "member_remove", args: ["name": name])
                lines.append("中枢成员：已移除")
                SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: PackTrialLaunch.current.service("member", regular: "com.cyou.pack.member"), kSecAttrAccount as String: name] as CFDictionary)
                pendingMembers.removeAll { $0 == name }; PackPreferences.current.set(pendingMembers, forKey: "pack.pendingMembers")
                selectedMemberName = nil; await refresh()
            } catch { lines.append("中枢成员：移除失败（\(error.localizedDescription)）") }
            memberRemovalReport = "\(name)\n" + lines.joined(separator: "\n")
            PackPreferences.current.set(memberRemovalReport, forKey: "pack.memberRemovalReport")
        }
    }

    func workflowVersion(reference: String) async throws -> AgentWorkflowVersion {
        if let id = AgentWorkflowVersion.privateRepositoryID(for: reference) {
            guard let catalog = privateExtensionCatalog, catalog.privateRepositoryID == id else {
                throw AgentWorkflowCatalogError.versionNotFound
            }
            return try await catalog.version(reference: reference)
        }
        return try await AgentWorkflowCatalog().version(reference: reference)
    }

    func extensionSkillNames() async throws -> [String] {
        guard let client else { throw HubError.badResponse("skill catalog unavailable") }
        let result = try await client.call(name: "skill_list")
        guard let rows = result["skills"] as? [[String: Any]] else {
            throw HubError.badResponse("invalid skill catalog")
        }
        return rows.compactMap { $0["name"] as? String }.sorted()
    }

    func loadCatalog(_ kind: String) {
        guard let client else { return }
        catalogKind = kind; catalogItems = []; catalogNote = "加载中…"; showCatalog = true
        Task {
            do {
                let result = try await client.call(name: kind == "技能" ? "skill_list" : "template_list")
                catalogItems = (result[kind == "技能" ? "skills" : "templates"] as? [[String: Any]]) ?? []
                catalogNote = catalogItems.isEmpty ? "暂无\(kind)" : ""
            } catch { catalogNote = "读取未完成，请检查连接后重试" }
        }
    }

    func fireTemplate(_ name: String) {
        let room = currentRoom; let argument = catalogArgument
        act("已从模板创建任务") { try await $0.call(name: "template_fire", args: ["name": name, "arg": argument, "room": room]) }
        showCatalog = false; catalogArgument = ""
    }

    func selectRoom(_ room: String) {
        guard room != currentRoom else { selection = "room"; return }
        if let last = messages.last?.id { lastSeenByRoom[currentRoom] = last; PackPreferences.current.set(lastSeenByRoom, forKey: "pack.lastSeen") }
        currentRoom = room
        roomGeneration += 1
        roomLoading = true
        roomSummary = nil
        unreadBoundary = lastSeenByRoom[room]
        showCurrentDraft()
        messages = []; tasks = []; selectedTaskId = nil; highlightedMessageId = nil
        expandedChatTaskId = nil; mentionDismissedText = nil; selection = "room"
        Task { await refresh() }
    }

    func openRoomDialog(rename: String? = nil) {
        roomRenameFrom = rename; roomDialogName = rename ?? ""; roomDialogError = ""; showRoomDialog = true
        selectedRoomAgents = []
        roomCreationOperation = UUID()
    }

    func saveRoom() {
        guard !roomSaving else { return }
        guard let client else { roomDialogError = "中枢未连接"; return }
        let name = roomDialogName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40, !name.contains(where: { $0.isWhitespace || $0 == "/" || $0 == "\\" }) else {
            roomDialogError = "名称须为 1–40 字，不能包含空格或斜杠"; return
        }
        let old = roomRenameFrom
        guard !archiveFenced(name), old.map({ !archiveFenced($0) }) ?? true else {
            roomDialogError = "该房间已请求归档，不能重新命名。"
            return
        }
        guard name == old || privateDrafts[name] == nil else {
            roomDialogError = "目标房间保留了角色草稿，请先核对。"
            return
        }
        let selected = selectedRoomAgents.sorted()
        let operation = roomCreationOperation.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let generation = clientGeneration
        roomSaving = true
        Task {
            defer { roomSaving = false }
            do {
                if let old {
                    _ = try await client.call(name: "room_rename", args: ["room": old, "new_name": name])
                    if let draft = roomDrafts.removeValue(forKey: old) {
                        roomDrafts[name] = draft
                        draftPreferences.set(roomDrafts, forKey: "pack.roomDrafts")
                    }
                    if let draft = privateDrafts.removeValue(forKey: old) {
                        privateDrafts[name] = draft
                        savePrivateDrafts()
                    }
                    adoptionPrefixes[old] = nil
                    if currentRoom == old { currentRoom = name }
                } else if selected.isEmpty {
                    _ = try await client.call(name: "room_create", args: ["name": name])
                } else {
                    _ = try await client.call(name: "room_team_create", args: [
                        "name": name, "member_names": selected, "operation_id": operation
                    ])
                }
                guard generation == clientGeneration else { return }
                showRoomDialog = false
                if currentRoom != name { selectRoom(name) } else { await refresh() }
            } catch HubError.toolError(let detail) {
                roomDialogError = detail
            } catch {
                roomDialogError = "没有收到可靠回执。请保持原房间名和成员选择，再次核对提交。"
            }
        }
    }

    func exportWorkspace(_ session: PackTrialLaunch.Session) async throws -> Data {
        guard let client, session == PackTrialLaunch.current.session, storedHubURL == PackTrialLaunch.hubURL else {
            throw WorkspaceIssue.unavailable
        }
        let ticket = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let file = session.workspace.appendingPathComponent(".pack-export-" + ticket)
        defer { try? FileManager.default.removeItem(at: file) }
        let report = try await client.roomWorkerCall("workspace_export", ["ticket": ticket])
        guard report["ticket"] as? String == ticket, let size = report["bytes"] as? Int,
              size > 0, size <= WorkspaceArchive.limit, storedHubURL == PackTrialLaunch.hubURL else {
            throw WorkspaceIssue.invalid
        }
        return try await WorkspaceArchive.pack(file: file, bytes: size, prefs: workspaceHeader(ticket))
    }

    func workspaceHeader(_ ticket: String) -> WorkspaceHeader {
        WorkspaceHeader(id: ticket, drafts: roomDrafts, seen: lastSeenByRoom,
            room: currentRoom, repository: privateExtensionCatalog?.privateRepositoryName
                ?? draftPreferences.string(forKey: "workspace.repository"))
    }

    func roomTeam() async throws -> PackRoomTeam {
        guard let client else { throw HubError.badResponse("Hub unavailable") }
        let scope = collaborationScope
        let response = try await client.roomTeamRoster(room: currentRoom)
        let knownRoom = rooms.first { $0.name == currentRoom }
        guard collaborationScope == scope, knownRoom.map({ $0.id == response.id }) ?? true else {
            throw HubError.badResponse("Room changed")
        }
        return response
    }

    func moveTeam(room: Int, task: Int, recipient: String, confirm: String = "",
                  source: GoogleRoomReceipt.HandoffProof? = nil) async throws -> GoogleRoomReceipt {
        guard let client, rooms.contains(where: { $0.id == room && $0.name == currentRoom }) else {
            throw GoogleConnectionError.unavailable
        }
        let scope = collaborationScope
        let result = try await GoogleRoomHandoffRoute.call(room: room, task: task, recipient: recipient,
                                                          confirm: confirm, source: source) { tool, arguments in
            try await client.roomWorkerCall(tool, arguments)
        }
        guard scope == collaborationScope else { throw GoogleConnectionError.unavailable }
        let receipt = try JSONDecoder().decode(GoogleRoomReceipt.self, from: JSONSerialization.data(withJSONObject: result))
        try receipt.snapshot.validate()
        guard receipt.digest.count == 64, receipt.digest.hasPrefix(receipt.snapshot.id) else {
            throw GoogleConnectionError.invalid
        }
        return receipt
    }

    func launchRoomTeam(roomID: Int, title: String, brief: String, work: [PackRoomWorkItem],
                        reviewer: PackRoomWorkItem?, delegate: Bool, operation: UUID,
                        workers: [RoomAPIWorker], budget: Int64, transfer: RoomTransfer?) async throws -> [Int] {
        // A handoff transfers progress, not authority to spend from this Mac.
        guard transfer == nil || workers.isEmpty else {
            throw HubError.toolError("跨 Mac 接手不能使用官方 API 执行、接力或复核。请选择其他成员。")
        }
        guard let client, rooms.contains(where: { $0.id == roomID && $0.name == currentRoom }) else {
            throw HubError.badResponse("Room changed")
        }
        let scope = collaborationScope
        let dispatch = RoomTeamDispatch(roomID: roomID, title: title, brief: brief, work: work,
                                        reviewer: reviewer, delegate: delegate, operation: operation)
        var arguments = dispatch.arguments
        if let transfer {
            try transfer.validate()
            guard operation == transfer.operation, work.count + (reviewer == nil ? 0 : 1) == transfer.items.count else {
                throw GoogleConnectionError.invalid
            }
            arguments["resume"] = ["memory": transfer.memory, "checkpoints": transfer.items.map(\.checkpoint)] as [String: Any]
        }
        let recovery = mediaTrialSession.map { RoomTeamDispatchRecovery(session: $0) }
        if recovery != nil {
            func valid(_ text: String, max: Int) -> Bool {
                !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && text.utf8.count <= max && !text.utf8.contains(0)
            }
            guard valid(title, max: 180), valid(brief, max: 6000),
                  work.allSatisfy({ valid($0.work, max: 3000) }),
                  reviewer.map({ valid($0.work, max: 3000) }) ?? true else {
                throw HubError.toolError("请将标题、目标或分工缩短后再派发。")
            }
        }
        let generation = clientGeneration
        if !workers.isEmpty {
            arguments["api_members"] = workers.map { $0.target.binding.memberName }
        }
        var pending: RoomTeamPendingDispatch?
        if let recovery {
            pending = try await recovery.reserve(client: client, roomID: roomID, operationID: operation) {
                self.collaborationScope == scope && self.mediaTrialSession == recovery.session
            }
        }
        let response: [String: Any]
        if let prepared = pending, let recovery {
            guard scope == collaborationScope, connected else { throw RoomTeamDispatchRecovery.Problem.stale }
            let attempted = try recovery.markAttempt(prepared)
            pending = attempted
            // No generic transport retry for an ambiguous trial group send.
            response = try await RoomTeamDispatchRecovery.dispatch(client: client, pending: attempted,
                                                                   arguments: arguments)
        } else {
            response = try await client.call(name: "room_team_launch", args: arguments)
        }
        guard scope == collaborationScope else {
            throw HubError.badResponse("Team operation receipt could not be verified")
        }
        let taskIDs = try dispatch.taskIDs(response)
        if let pending, let recovery { try recovery.finish(pending, taskIDs: taskIDs) }
        let batch = RoomAPIBatch(operation: operation, roomID: roomID, title: title, brief: brief,
                                 budget: budget, deadline: Date().addingTimeInterval(7200))
        let items = work + (reviewer.map { [$0] } ?? [])
        for (index, item) in items.enumerated() {
            for worker in workers {
                let binding = worker.target.binding
                guard item.member == binding.memberName || item.backups.contains(binding.memberName) else { continue }
                Task { [weak self] in
                    await worker.watch(batch: batch, taskID: taskIDs[index], work: item.work,
                                       review: index == work.count) { [weak self] in
                        guard let self, self.clientGeneration == generation else { return false }
                        let agents = AgentManagementModel.shared
                        return agents.hubBinding(profileID: binding.profileID, hubURL: self.agentBindingHubURL) == binding
                            && agents.credentialAvailability[binding.profileID] == .available
                    }
                }
            }
        }
        return taskIDs
    }

    func localRoomTeamPendingDispatch() throws -> RoomTeamPendingDispatch? {
        guard let session = mediaTrialSession else { return nil }
        return try RoomTeamDispatchRecovery(session: session).pending()
    }

    func cancelPreparedRoomTeamDispatch(_ pending: RoomTeamPendingDispatch) throws {
        guard let session = mediaTrialSession else { throw RoomTeamDispatchRecovery.Problem.stale }
        try RoomTeamDispatchRecovery(session: session).cancelPrepared(pending)
    }

    func readRoomTeamPendingDispatch(_ pending: RoomTeamPendingDispatch) async throws -> [Int] {
        guard pending.stage == .possiblySent, let session = mediaTrialSession, connected, let client,
              try RoomTeamDispatchRecovery(session: session).pending() == pending else {
            throw RoomTeamDispatchRecovery.Problem.stale
        }
        // Only a saved exact scope may look up an old (possibly archived)
        // room. Never query an arbitrary other room from this surface.
        let scope = collaborationScope
        let observation = try await RoomTeamDispatchRecovery.lookup(client: client, roomID: pending.scope.roomID,
            operationID: pending.operationID, pin: pending)
        guard scope == collaborationScope, connected, mediaTrialSession == session else {
            throw RoomTeamDispatchRecovery.Problem.stale
        }
        return observation.taskIDs
    }

    func acknowledgeRoomTeamPendingDispatch(_ pending: RoomTeamPendingDispatch, observedIDs: [Int]) async throws {
        guard !observedIDs.isEmpty, let session = mediaTrialSession, connected else {
            throw RoomTeamDispatchRecovery.Problem.unresolved
        }
        let context = collaborationScope
        let verified = try await readRoomTeamPendingDispatch(pending)
        guard observedIDs == verified, mediaTrialSession == session, connected, collaborationScope == context else {
            throw RoomTeamDispatchRecovery.Problem.stale
        }
        try RoomTeamDispatchRecovery(session: session).finish(pending, taskIDs: verified)
    }

    func readScopedRoomTeamProgress(target: AgentRoomReplyTarget, taskID: Int) async throws -> RoomTeamProgress {
        guard let session = mediaTrialSession, agentReplyTarget() == target, let client else {
            throw RoomTeamDispatchRecovery.Problem.stale
        }
        // Use the same authenticated lane as launch, not a different owner
        // credential with a coincidentally valid room/task number.
        let proof = try? RoomTeamDispatchRecovery(session: session).proof(roomID: target.roomID, taskID: taskID)
        let progress = try await RoomTeamProgress.read(client, room: target.roomID, task: taskID, proof: proof)
        guard agentReplyTarget() == target, mediaTrialSession == session else {
            throw RoomTeamDispatchRecovery.Problem.stale
        }
        return progress
    }

    private func canArchive(_ name: String) -> Bool {
        guard name != "pack-main", !archiveInFlight(name) else { return false }
        guard !hasCharacterDraft(in: name) else {
            lastActionNote = "操作未完成：请先进入该房间，说“忘记角色参考”清除本机角色草稿，再归档。"
            return false
        }
        if mediaTrialSession != nil {
            let activeComposer = name == currentRoom && (!draftMessage.isEmpty || showInlineTask || editingMessageId != nil)
            guard !activeComposer, roomDrafts[name, default: ""].isEmpty, replyByRoom[name] == nil,
                  attachmentsByRoom[name, default: []].isEmpty, failedMessagesByRoom[name, default: []].isEmpty,
                  attachmentPostReview?.message.room != name, sendingRoom != name, !roomSaving else {
                let notice = "该房间还有草稿或未完成操作。请先保留并处理这些内容，再归档。"
                lastActionNote = "操作未完成：" + notice
                attachmentNoticeByRoom[name] = notice
                return false
            }
        }
        return true
    }

    func archiveRoom(_ name: String) {
        guard canArchive(name), let client else { return }
        if mediaTrialSession != nil {
            _ = archiveTrialRoom(name) {
                try await client.call(name: "room_archive", args: ["room": name, "archived": true])
            }
        } else {
            Task {
                do {
                    _ = try await client.call(name: "room_archive", args: ["room": name, "archived": true])
                    if currentRoom == name { selectRoom("pack-main") } else { await refresh() }
                } catch { lastActionNote = "操作未完成，请检查连接后重试" }
            }
        }
    }

    /// The fence and one active request are claimed synchronously, before the
    /// Hub call can suspend. An ambiguous interruption keeps the room
    /// read-only until the same archive operation is explicitly confirmed.
    @discardableResult
    func archiveTrialRoom(_ name: String,
                          submit: @escaping @MainActor () async throws -> [String: Any]) -> Task<Void, Never>? {
        guard let session = mediaTrialSession, canArchive(name),
              let target = rooms.first(where: { $0.name == name }), target.id > 0 else { return nil }
        let id = UUID()
        let clientEpoch = clientGeneration
        let newlyFenced = archiveFences.insert(name).inserted
        draftPreferences.set(archiveFences.sorted(), forKey: "chat.requestedArchiveRooms")
        guard draftPreferences.store.synchronize() else {
            if newlyFenced { archiveFences.remove(name) }
            lastActionNote = "操作未完成：本机无法保留归档状态，未发送归档请求。"
            return nil
        }
        archiving[name] = id
        return Task {
            defer { if archiving[name] == id { archiving[name] = nil } }
            do {
                let receipt = try await submit()
                guard mediaTrialSession == session, clientGeneration == clientEpoch, archiving[name] == id else { return }
                guard receipt["name"] as? String == name, receipt["room_id"] as? Int == target.id,
                      receipt["archived"] as? Bool == true else { throw HubError.badResponse("archive not confirmed") }
                rooms.removeAll { $0.name == name }
                if currentRoom == name { selectRoom("pack-main") } else { await refresh() }
            } catch {
                guard mediaTrialSession == session, archiving[name] == id else { return }
                lastActionNote = "操作未完成：归档未确认。此房间保持只读，可在房间菜单再次确认归档。"
            }
        }
    }

    /// Range of the trailing token of the draft when it is an unfinished
    /// mention: the token starts at the beginning of the text or right
    /// after a space/newline and its first character is @ or ＠.
    /// (v1 assumes the cursor is at the end of the text while typing.)
    private var mentionTokenRange: Range<String.Index>? {
        let text = draftMessage
        guard !text.isEmpty else { return nil }
        var start = text.startIndex
        if let ws = text.lastIndex(where: { $0 == " " || $0 == "\n" }) {
            start = text.index(after: ws)
        }
        guard start < text.endIndex else { return nil }
        let first = text[start]
        guard first == "@" || first == "＠" else { return nil }
        return start..<text.endIndex
    }

    /// The text after the @ of the unfinished mention, nil when the draft
    /// does not end in a mention token.
    var mentionQuery: String? {
        guard let r = mentionTokenRange else { return nil }
        return String(draftMessage[r].dropFirst())
    }

    /// Members the popup offers: assignable members (same role filter as
    /// the 派活 picker) minus the App's own chat identity "owner",
    /// prefix-filtered by the query, case-insensitive.
    var mentionCandidates: [MemberInfo] {
        guard let q = mentionQuery?.lowercased() else { return [] }
        return members.filter { m in
            m.role == "member" && m.name != "owner" &&
            (q.isEmpty || m.name.lowercased().hasPrefix(q))
        }.sorted { a, b in
            let aAvailable = a.isOnline && !a.quotaExhausted
            let bAvailable = b.isOnline && !b.quotaExhausted
            return aAvailable == bAvailable ? a.name < b.name : aAvailable && !bAvailable
        }
    }

    func mentionStatus(_ member: MemberInfo) -> String {
        if member.quotaExhausted { return "额度耗尽" }
        if !member.isOnline { return pendingMembers.contains(member.name) && member.lastHeartbeat == nil ? "接入中" : "离线" }
        return memberStatus(member)
    }

    var mentionPopupVisible: Bool {
        mentionQuery != nil && !mentionCandidates.isEmpty &&
        draftMessage != mentionDismissedText
    }

    /// approval_request messages whose task is still waiting and has not
    /// been approved or rejected by the dispatcher afterwards.
    func approvalDecision(for request: RoomMessage) -> RoomMessage? {
        guard let tid = request.taskId else { return nil }
        for item in messages where item.id > request.id {
            if item.kind == "approval_request" && item.taskId == tid { return nil }
            guard item.author == "dispatcher" else { continue }
            for prefix in ["批准 任务#\(tid)", "拒绝 任务#\(tid)"] where item.body.hasPrefix(prefix) {
                let tail = item.body.dropFirst(prefix.count)
                if tail.first?.isNumber != true { return item }
            }
        }
        return nil
    }

    var pendingApprovals: [RoomMessage] {
        messages.filter { m in
            guard m.kind == "approval_request", let tid = m.taskId,
                  let task = tasks.first(where: { $0.id == tid }),
                  task.status == "claimed" || task.status == "working" else { return false }
            let newerRequest = messages.contains { $0.id > m.id && $0.kind == "approval_request" && $0.taskId == tid }
            return !newerRequest && approvalDecision(for: m) == nil
        }
    }

    func questionAnswer(for question: RoomMessage) -> (author: String, body: String)? {
        if let answer = messages.first(where: { $0.kind == "question_answer" && !$0.deleted && $0.replyToId == question.id }) {
            return (answer.author, answer.body)
        }
        return localQuestionAnswers[question.id]
    }

    var questionLinksUnavailable: Bool {
        messages.contains { $0.kind == "question_answer" && !$0.deleted && $0.replyToId == nil }
    }

    func answerQuestion(_ question: RoomMessage, body: String) {
        guard ["owner", "dispatcher"].contains(questionResponderName ?? ""),
              !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              questionAnswer(for: question) == nil, !questionLinksUnavailable,
              !questionSending.contains(question.id), let answerClient = ownerClient ?? client else { return }
        let room = currentRoom
        let author = questionResponderName ?? ""
        questionSending.insert(question.id)
        questionErrors[question.id] = nil
        Task {
            defer { questionSending.remove(question.id) }
            do {
                _ = try await answerClient.call(name: "room_post", args: ["room": room, "kind": "question_answer", "body": body, "reply_to_id": question.id])
                localQuestionAnswers[question.id] = (author: author, body: body)
                questionInputs[question.id] = nil
                if currentRoom == room { await refresh() }
            } catch {
                questionErrors[question.id] = "答复未确认，请检查网络及提问状态。"
                if currentRoom == room { await refresh() }
            }
        }
    }

    // MARK: - actions

    private func act(_ note: String, _ op: @escaping (HubClient) async throws -> [String: Any]) {
        guard let client else { return }
        Task {
            do {
                _ = try await op(client)
                lastActionNote = note
                await refresh()
            } catch {
                lastActionNote = "操作未完成，请检查连接后重试"
            }
        }
    }

    func addAttachments(_ urls: [URL]) {
        let room = currentRoom
        guard !composerArchiveFenced, extensionChatComposer == nil else { return }
        guard let ownerClient else { attachmentNoticeByRoom[room] = "缺少 owner 凭证，无法上传图片。"; return }
        let available = max(0, AttachmentLimits.maxCount - (attachmentsByRoom[room]?.count ?? 0))
        guard available > 0 else { attachmentNoticeByRoom[room] = "每条消息最多添加 4 张图片。"; return }
        attachmentNoticeByRoom[room] = urls.count > available ? "每条消息最多添加 4 张图片，多余图片未添加。" : nil
        for url in urls.prefix(available) {
            let item = PendingAttachment(id: UUID(), url: url)
            attachmentsByRoom[room, default: []].append(item)
            uploadAttachment(item.id, room: room, client: ownerClient)
        }
    }

    /// Use the validated bytes, including on retry. Never follow a file path
    /// that could have changed after the user previewed this result.
    func attachMediaImage(_ card: MediaCard, from conversation: ChatMediaConversation) throws {
        guard extensionChatComposer == nil, chatMedia === conversation, conversation.authorized(room: card.room),
              card.plan.kind == .image, card.status == .completed, let ownerClient,
              let target = agentReplyTarget(), target.roomID == card.room,
              attachments.count < AttachmentLimits.maxCount else { throw ChatMediaError.stale }
        let data = try conversation.store.bytes(card)
        guard data.count <= AttachmentLimits.maxBytes else { throw ChatMediaError.limit }
        _ = try ChatMediaFile.decode(data, expected: card.plan)
        var item = PendingAttachment(id: UUID(), url: conversation.store.url(card))
        item.generatedJPEG = data
        attachmentsByRoom[currentRoom, default: []].append(item)
        attachmentNoticeByRoom[currentRoom] = nil
        uploadAttachment(item.id, room: currentRoom, client: ownerClient)
    }

    func removeAttachment(_ id: UUID) {
        attachmentsByRoom[currentRoom]?.removeAll { $0.id == id }
    }

    func retryAttachment(_ id: UUID) {
        guard let ownerClient else { attachmentNoticeByRoom[currentRoom] = "缺少 owner 凭证，无法上传图片。"; return }
        let room = currentRoom
        guard let index = attachmentsByRoom[room]?.firstIndex(where: { $0.id == id }) else { return }
        attachmentsByRoom[room]?[index].uploading = true
        attachmentsByRoom[room]?[index].error = nil
        uploadAttachment(id, room: room, client: ownerClient)
    }

    private var localAttachmentReviewRequired: Bool {
        chatMedia != nil || draftPreferences.launch.session != nil || PackTrialLaunch.current.isCandidate
    }

    private func uploadAttachment(_ id: UUID, room: String, client: HubClient) {
        guard let attachment = attachmentsByRoom[room]?.first(where: { $0.id == id }) else { return }
        let url = attachment.url
        let keepLocal = localAttachmentReviewRequired
        Task {
            do {
                let prepared: (filename: String, mime: String, data: Data)
                if let bytes = attachment.generatedJPEG {
                    prepared = ("Pack.jpg", "image/jpeg", bytes)
                } else {
                    let original = try await Task.detached { try AttachmentImage.prepare(url) }.value
                    prepared = (original.filename, original.mime, original.data)
                }
                guard let previewIndex = attachmentsByRoom[room]?.firstIndex(where: { $0.id == id }) else { return }
                attachmentsByRoom[room]?[previewIndex].preview = NSImage(data: prepared.data)
                if keepLocal || localAttachmentReviewRequired {
                    // Trial media uses the exact in-memory bytes. No attachment ID
                    // or Hub-visible row exists before a destination approval.
                    attachmentsByRoom[room]?[previewIndex].preparedBytes = prepared.data
                    attachmentsByRoom[room]?[previewIndex].preparedMIME = prepared.mime
                    attachmentsByRoom[room]?[previewIndex].uploadedID = nil
                    attachmentsByRoom[room]?[previewIndex].uploading = false
                    return
                }
                let result = try await client.call(name: "attachment_put", args: ["room": room, "filename": prepared.filename,
                    "mime": prepared.mime, "data_base64": prepared.data.base64EncodedString()])
                guard let attachmentID = optIntVal(result["attachment_id"]), attachmentID > 0 else { throw HubError.badResponse("上传结果缺少附件编号") }
                guard let index = attachmentsByRoom[room]?.firstIndex(where: { $0.id == id }) else { return }
                attachmentsByRoom[room]?[index].uploadedID = attachmentID
                attachmentsByRoom[room]?[index].preview = NSImage(data: prepared.data)
                attachmentsByRoom[room]?[index].uploading = false
            } catch {
                guard let index = attachmentsByRoom[room]?.firstIndex(where: { $0.id == id }) else { return }
                attachmentsByRoom[room]?[index].uploading = false
                if let error = error as? HubError {
                    switch error { case .badResponse(let message), .toolError(let message): attachmentsByRoom[room]?[index].error = message }
                } else { attachmentsByRoom[room]?[index].error = error.localizedDescription }
            }
        }
    }

    func loadMessageAttachment(_ id: Int, retry: Bool = false) async {
        if retry { attachmentFailures.remove(id) }
        guard attachmentImages[id] == nil, !attachmentFailures.contains(id), !attachmentLoading.contains(id) else { return }
        guard let client else { attachmentFailures.insert(id); return }
        attachmentLoading.insert(id)
        defer { attachmentLoading.remove(id) }
        do {
            let result = try await client.call(name: "attachment_get", args: ["attachment_id": id])
            guard let encoded = result["data_base64"] as? String, let data = Data(base64Encoded: encoded),
                  data.count <= AttachmentLimits.maxBytes, let image = NSImage(data: data) else { throw HubError.badResponse("图片数据不可用") }
            if attachmentImages.count >= AttachmentLimits.imageCacheCount, let key = attachmentImages.keys.first { attachmentImages.removeValue(forKey: key) }
            attachmentImages[id] = image
        } catch { attachmentFailures.insert(id) }
    }

    func agentReplyTarget() -> AgentRoomReplyTarget? {
        guard !composerArchiveFenced, connected, !roomLoading, ownerClient != nil,
              roomCatalogClientGeneration == clientGeneration,
              let room = rooms.first(where: { $0.name == currentRoom }), room.id > 0 else {
            return nil
        }
        return AgentRoomReplyTarget(roomID: room.id, room: room.name,
                                    hubURL: storedHubURL, clientGeneration: clientGeneration,
                                    roomGeneration: roomGeneration)
    }

    var collaborationScope: String { "\(clientGeneration):\(roomGeneration):\(currentRoom)" }

    // Capture the existing owner connection. Each collaboration request uses
    // a fresh session without following a later discovery or room switch.
    func collaborationClient(for target: AgentRoomReplyTarget) throws -> HubClient {
        guard agentReplyTarget() == target, let ownerClient else {
            throw HubError.badResponse("collaboration target changed")
        }
        return ownerClient
    }

    /// Current Hub endpoint used to scope device-local Agent bindings.
    var agentBindingHubURL: String { storedHubURL }

    func registerAgentHubMember(
        profile: AgentProfile,
        bindingStore: AgentHubMemberBindingStore,
        tokenVault: AgentHubMemberTokenVault
    ) async throws -> AgentHubMemberBinding {
        try profile.validate()
        guard profile.mode == .officialAPI,
              profile.enabledCapabilities.contains(.chat),
              AgentProviderCatalog.candidates.contains(where: {
                  $0.id == profile.providerID && $0.modes.contains(.officialAPI)
              }) else {
            throw AgentHubBindingError.unsupportedProfile
        }
        guard connected, let targetClient = client else {
            throw AgentHubBindingOperationError.hubUnavailable
        }
        let targetGeneration = clientGeneration
        let targetHubURL = try AgentHubMemberBindingStore.canonicalHubURL(storedHubURL)
        if try await bindingStore.binding(profileID: profile.id, hubURL: targetHubURL) != nil {
            throw AgentHubBindingError.duplicateProfile
        }
        if let pending = try await bindingStore.pendingRegistration(
            profileID: profile.id, hubURL: targetHubURL) {
            throw AgentHubBindingOperationError.registrationOutcomeUncertain(
                pending.memberName)
        }

        let profileSuffix = profile.id.uuidString
            .replacingOccurrences(of: "-", with: "").lowercased()
        let memberPrefix = "pack-agent-\(profile.providerID)-\(profileSuffix)-"
        let memberList = try await targetClient.call(name: "member_list")
        guard let existingMembers = memberList["members"] as? [[String: Any]] else {
            throw HubError.badResponse("member_list missing members")
        }
        // A previous registration may have committed remotely while its reply
        // was lost. Refuse to create another member until that orphan is reconciled.
        let legacyMemberName = "pack-agent-\(profile.providerID)-\(profileSuffix.prefix(8))"
        if let existingName = existingMembers.compactMap({ $0["name"] as? String })
            .first(where: { $0.hasPrefix(memberPrefix) || $0 == legacyMemberName }) {
            if PackTrialLaunch.current.session != nil, storedHubURL == PackTrialLaunch.hubURL,
               existingName.hasPrefix(memberPrefix),
               PackPreferences.current.string(forKey: "workspace.applied") != nil,
               let row = existingMembers.first(where: { $0["name"] as? String == existingName }),
               let id = optIntVal(row["id"]), id > 0 {
                // Save first. A lost response can be retried with the same digest, without
                // rotating a live member's token or removing their history and assignments.
                let binding = AgentHubMemberBinding(profileID: profile.id, hubURL: targetHubURL,
                    memberID: id, memberName: existingName)
                let local: String
                do {
                    local = try await tokenVault.read(for: binding)
                } catch AgentVaultError.missing {
                    let secret = SymmetricKey(size: .bits256)
                    let value = "pk-mem-" + secret.withUnsafeBytes { GoogleOAuth.base64URL(Data($0)) }
                    try await tokenVault.insert(value, for: binding)
                    local = value
                }
                let hash = SHA256.hash(data: Data(local.utf8)).map { String(format: "%02x", $0) }.joined()
                let response = try await targetClient.roomWorkerCall("workspace_reconnect",
                    ["member_id": id, "name": existingName, "digest": hash])
                if response["bound"] as? Bool == true {
                    guard targetGeneration == clientGeneration, storedHubURL == PackTrialLaunch.hubURL else {
                        throw AgentHubBindingOperationError.differentHub
                    }
                    try await bindingStore.insert(binding, profile: profile)
                    await refresh()
                    return binding
                }
            }
            let orphan = AgentHubPendingRegistration(
                profileID: profile.id, hubURL: targetHubURL, memberName: existingName)
            try await bindingStore.beginRegistration(orphan, profile: profile)
            throw AgentHubBindingOperationError.registrationOutcomeUncertain(existingName)
        }
        // Hub member names remain reserved after soft deletion. A fresh suffix
        // permits an explicit unbind followed by a clean rebind of the same Agent.
        let attemptSuffix = String(
            UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        let memberName = memberPrefix + attemptSuffix
        let pending = AgentHubPendingRegistration(
            profileID: profile.id, hubURL: targetHubURL, memberName: memberName)
        try await bindingStore.beginRegistration(pending, profile: profile)

        let response: [String: Any]
        do {
            response = try await targetClient.call(name: "member_register", args: [
                "name": memberName,
                "profile": "Pack API Agent · \(profile.providerID)"
            ])
        } catch HubError.toolError(let detail) {
            // A structured MCP tool rejection is a definite non-commit unless
            // a concurrent registration created this exact member meanwhile.
            if detail.contains("member name already exists") {
                do {
                    let latest = try await targetClient.call(name: "member_list")
                    guard let rows = latest["members"] as? [[String: Any]] else {
                        throw HubError.badResponse("member_list missing members")
                    }
                    if rows.contains(where: { ($0["name"] as? String) == memberName }) {
                        throw AgentHubBindingOperationError.registrationOutcomeUncertain(
                            memberName)
                    }
                } catch let error as AgentHubBindingOperationError {
                    throw error
                } catch {
                    throw AgentHubBindingOperationError.registrationOutcomeUncertain(
                        memberName)
                }
            }
            try? await bindingStore.clearPendingRegistration(
                profileID: profile.id, hubURL: targetHubURL)
            throw AgentHubBindingOperationError.registrationRejected(memberName)
        } catch {
            // A transport error may arrive after the remote write committed.
            // Do not retry or delete by name without a confirmed registration receipt.
            throw AgentHubBindingOperationError.registrationOutcomeUncertain(memberName)
        }
        let memberID = optIntVal(response["member_id"]) ?? 0
        guard memberID > 0, let token = response["token"] as? String, !token.isEmpty else {
            do {
                _ = try await targetClient.call(name: "member_remove", args: ["name": memberName])
                try await bindingStore.clearPendingRegistration(
                    profileID: profile.id, hubURL: targetHubURL)
            } catch {
                throw AgentHubBindingOperationError.rollbackFailed(memberName)
            }
            throw AgentHubBindingOperationError.invalidRegistration
        }

        let binding = AgentHubMemberBinding(
            profileID: profile.id,
            hubURL: targetHubURL,
            memberID: memberID,
            memberName: memberName)
        do {
            try await bindingStore.recordPendingMemberID(
                profileID: profile.id, hubURL: targetHubURL, memberID: memberID)
            try await tokenVault.insert(token, for: binding)
            try await bindingStore.insert(binding, profile: profile)
        } catch {
            var cleanupFailed = false
            do {
                _ = try await targetClient.call(
                    name: "member_remove", args: ["name": memberName])
            } catch {
                cleanupFailed = true
            }
            do {
                try await tokenVault.remove(for: binding)
            } catch AgentVaultError.missing {
                // The Keychain write did not commit, or cleanup already ran.
            } catch {
                cleanupFailed = true
            }
            if cleanupFailed {
                throw AgentHubBindingOperationError.rollbackFailed(memberName)
            }
            try? await bindingStore.clearPendingRegistration(
                profileID: profile.id, hubURL: targetHubURL)
            throw error
        }
        try? await bindingStore.clearPendingRegistration(
            profileID: profile.id, hubURL: targetHubURL)

        guard targetGeneration == clientGeneration,
              (try? AgentHubMemberBindingStore.canonicalHubURL(storedHubURL)) == targetHubURL else {
            // The Hub changed while registration was in flight. Remove the
            // just-created identity from the original endpoint, not the new one.
            do {
                _ = try await targetClient.call(
                    name: "member_remove", args: ["name": memberName])
            } catch {
                throw AgentHubBindingOperationError.rollbackFailed(memberName)
            }
            do {
                try await tokenVault.remove(for: binding)
            } catch AgentVaultError.missing {
                // A previous cleanup attempt may already have removed it.
            } catch {
                throw AgentHubBindingOperationError.rollbackFailed(memberName)
            }
            do {
                _ = try await bindingStore.remove(
                    profileID: profile.id, hubURL: targetHubURL)
            } catch {
                throw AgentHubBindingOperationError.rollbackFailed(memberName)
            }
            throw AgentHubBindingOperationError.differentHub
        }

        await refresh()
        return binding
    }

    func removeAgentHubMember(
        _ binding: AgentHubMemberBinding,
        bindingStore: AgentHubMemberBindingStore,
        tokenVault: AgentHubMemberTokenVault
    ) async throws {
        guard let targetClient = client else {
            throw AgentHubBindingOperationError.hubUnavailable
        }
        let targetHubURL = try AgentHubMemberBindingStore.canonicalHubURL(storedHubURL)
        guard targetHubURL == binding.hubURL else {
            throw AgentHubBindingOperationError.differentHub
        }

        let memberList = try await targetClient.call(name: "member_list")
        guard let rows = memberList["members"] as? [[String: Any]] else {
            throw HubError.badResponse("member_list missing members")
        }
        if let sameName = rows.first(where: { ($0["name"] as? String) == binding.memberName }) {
            guard optIntVal(sameName["id"]) == binding.memberID else {
                throw AgentHubBindingOperationError.staleMemberIdentity
            }
            _ = try await targetClient.call(
                name: "member_remove", args: ["name": binding.memberName])
        }

        do {
            try await tokenVault.remove(for: binding)
        } catch AgentVaultError.missing {
            // Remote member may have been removed before a previous cleanup attempt.
        }
        _ = try await bindingStore.remove(
            profileID: binding.profileID, hubURL: binding.hubURL)
        await refresh()
    }

    func reconcilePendingAgentHubRegistration(
        _ pending: AgentHubPendingRegistration,
        bindingStore: AgentHubMemberBindingStore,
        tokenVault: AgentHubMemberTokenVault
    ) async throws {
        guard connected, let targetClient = client else {
            throw AgentHubBindingOperationError.hubUnavailable
        }
        let targetHubURL = try AgentHubMemberBindingStore.canonicalHubURL(storedHubURL)
        guard targetHubURL == pending.hubURL else {
            throw AgentHubBindingOperationError.differentHub
        }

        let memberList = try await targetClient.call(name: "member_list")
        guard let rows = memberList["members"] as? [[String: Any]] else {
            throw HubError.badResponse("member_list missing members")
        }
        var resolvedMemberID = pending.memberID
        if let existing = rows.first(where: {
            ($0["name"] as? String) == pending.memberName
        }) {
            guard let memberID = optIntVal(existing["id"]), memberID > 0 else {
                throw HubError.badResponse("pending member missing a valid id")
            }
            if let pendingID = pending.memberID, pendingID != memberID {
                throw AgentHubBindingOperationError.staleMemberIdentity
            }
            resolvedMemberID = memberID
            _ = try await targetClient.call(
                name: "member_remove", args: ["name": pending.memberName])
        }
        if let memberID = resolvedMemberID {
            let orphan = AgentHubMemberBinding(
                profileID: pending.profileID,
                hubURL: pending.hubURL,
                memberID: memberID,
                memberName: pending.memberName,
                createdAt: pending.createdAt)
            do {
                try await tokenVault.remove(for: orphan)
            } catch AgentVaultError.missing {
                // The process may have stopped before the one-time token was stored.
            }
        }
        try await bindingStore.clearPendingRegistration(
            profileID: pending.profileID, hubURL: pending.hubURL)
        await refresh()
    }

    func publishAgentReply(_ publication: AgentReplyPublication,
                           to target: AgentRoomReplyTarget) async -> AgentRoomReplyOutcome {
        guard agentReplyTarget() == target, let ownerClient else {
            return .notSent("房间或 Hub 连接已变化，未发布。请关闭窗口并重新选择目标。")
        }
        do {
            let receipt = try await ownerClient.publishAgentReply(
                roomID: target.roomID, room: target.room, body: publication.body)
            guard let messageID = optIntVal(receipt["message_id"]), messageID > 0,
                  optIntVal(receipt["room_id"]) == target.roomID else {
                return .uncertain
            }
            if clientGeneration == target.clientGeneration { await refresh() }
            return .published(messageID)
        } catch {
            // Never assume an error means no write occurred, or repeat it.
            return .uncertain
        }
    }

    func sendDraft() {
        guard !composerArchiveFenced, extensionChatComposer == nil else { return }
        let room = currentRoom
        let selected = attachmentsByRoom[room] ?? []
        guard sendingMessage == nil, attachmentPostReview == nil else { return }
        #if DEBUG
        if let text = AgentCodexMention.text(in: draftMessage) {
            guard codexMentionReview == nil else { return }
            enableCodexMentionSimulationIfRequested(arguments: Array(CommandLine.arguments.dropFirst()))
            if let dispatch = codexMentionDispatch {
                guard selection == "room", selected.isEmpty, replyByRoom[room] == nil,
                      !showInlineTask, !characterModeActive else {
                    lastActionNote = "Codex 本机入口只接收当前群聊的独立纯文本。未发送。"
                    return
                }
                if !dispatch.start(text: text, room: room),
                   dispatch.preparation != .preparing, dispatch.preparation != .ready {
                    lastActionNote = "当前群聊或文本不可核对。未发送。"
                }
                return
            }
            lastActionNote = "Codex 本机入口未启用。草稿已保留。"
            return
        }
        #endif
        guard selected.allSatisfy({ !$0.uploading && $0.error == nil && (localAttachmentReviewRequired ? $0.preparedBytes != nil : $0.uploadedID != nil) }) else {
            attachmentNoticeByRoom[room] = "请等待图片就绪，或移除／重试处理失败的图片。"; return
        }
        let body = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty || !selected.isEmpty else { return }
        if prepareMediaIfRequested(text: body, selected: selected) { return }
        guard let ownerClient else { lastActionNote = "操作失败：缺少 owner 凭证"; return }
        let reply = replyByRoom[room]
        let outgoing = FailedChatMessage(id: UUID(), room: room, body: body,
                                         wireBody: ReplyCodec.encode(body, reply: reply),
                                         reply: reply, attachments: selected)
        sendChat(outgoing, client: ownerClient, retry: false)
    }

    func retryFailedMessage(_ message: FailedChatMessage) {
        guard sendingMessage == nil, let ownerClient,
              failedMessagesByRoom[message.room]?.contains(where: { $0.id == message.id }) == true else { return }
        failedMessageNotices[message.id] = nil
        sendChat(message, client: ownerClient, retry: true)
    }

    func approveAttachmentPost(_ id: UUID) {
        guard let review = attachmentPostReview, review.id == id else { return }
        // Consume once even if the sheet is stale or a double click races it.
        attachmentPostReview = nil
        let original = review.message
        let current: FailedChatMessage?
        if review.retry {
            current = failedMessagesByRoom[original.room]?.first { $0.id == original.id }
        } else {
            let body = draftMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            let reply = replyByRoom[currentRoom]
            current = FailedChatMessage(id: original.id, room: currentRoom, body: body,
                wireBody: ReplyCodec.encode(body, reply: reply), reply: reply, attachments: attachments)
        }
        guard let ownerClient, sendingMessage == nil, let current, review.matches(current),
              review.retry || !showInlineTask, review.target == agentReplyTarget(),
              draftPreferences.launch.session == review.session else {
            attachmentNoticeByRoom[original.room] = "群聊或草稿已变化，未发送。请重新核对。"
            return
        }
        sendChat(original, client: ownerClient, retry: review.retry, approved: review)
    }

    private func checkPublication(_ review: AttachmentPostReview, client: HubClient) throws {
        guard review.target == agentReplyTarget(), review.session == draftPreferences.launch.session,
              ownerClient === client else { throw ChatMediaError.stale }
    }

    private func stageApprovedImage(_ item: PendingAttachment, approval: AttachmentPostReview,
                                    client: HubClient) async throws -> Int {
        try checkPublication(approval, client: client)
        if let id = item.uploadedID { return id }
        guard let bytes = item.preparedBytes, let mime = item.preparedMIME,
              let ext = ["image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/gif": "gif"][mime]
        else { throw ChatMediaError.badFile }
        let result = try await client.call(name: "attachment_put", args: [
            "room": approval.target.room, "filename": "Pack." + ext,
            "mime": mime, "data_base64": bytes.base64EncodedString()
        ])
        guard let id = optIntVal(result["attachment_id"]), id > 0, result["mime"] as? String == mime,
              optIntVal(result["size"]) == bytes.count, result["sha256"] as? String == mediaDigest(bytes)
        else { throw ChatMediaError.badFile }
        return id
    }

    private func sendChat(_ message: FailedChatMessage, client: HubClient, retry: Bool,
                          approved: AttachmentPostReview? = nil) {
        // Also guard the retry and pre-existing approval paths, which bypass
        // the current composer's parser. Adoption is never a room permission.
        guard !composerArchiveFenced, !archiveFenced(message.room) else { return }
        #if DEBUG
        guard AgentCodexMention.text(in: message.body) == nil else {
            lastActionNote = "Codex 本机指令不能通过群聊重发。"
            if retry { failedMessageNotices[message.id] = lastActionNote }
            return
        }
        #endif
        guard !characterModeActive, privateDrafts[message.room] == nil else {
            attachmentNoticeByRoom[currentRoom] = CharacterChat.modeNotice
            if retry { failedMessageNotices[message.id] = CharacterChat.modeNotice }
            return
        }
        if !message.attachments.isEmpty && localAttachmentReviewRequired {
            guard let session = draftPreferences.launch.session, let target = agentReplyTarget(),
                  target.room == message.room, target.hubURL == PackTrialLaunch.hubURL else {
                attachmentNoticeByRoom[message.room] = "无法确认附件的接收群，未发送。"
                return
            }
            if let approved {
                guard approved.target == target, approved.session == session,
                      approved.retry == retry, approved.matches(message) else { return }
            } else {
                guard attachmentPostReview == nil else { return }
                let review = AttachmentPostReview(target: target, session: session, message: message, retry: retry)
                guard review.matches(message) else {
                    attachmentNoticeByRoom[message.room] = "附件无法核对，请重新选择。"
                    return
                }
                attachmentPostReview = review
                return
            }
        }
        if !retry {
            replyByRoom[message.room] = nil
            let selectedIDs = Set(message.attachments.map(\.id))
            attachmentsByRoom[message.room]?.removeAll { selectedIDs.contains($0.id) }
            attachmentNoticeByRoom[message.room] = nil
            draftMessage = ""
        }
        sendingRoom = message.room
        sendingMessage = message.body
        sendingReply = message.reply
        sendingFailedID = retry ? message.id : nil
        Task {
            var staged = message.attachments
            do {
                await client.discoverBeforeSending()
                var args: [String: Any] = ["room": message.room, "body": message.wireBody, "kind": "chat"]
                if let approved {
                    for index in staged.indices {
                        let id = try await stageApprovedImage(staged[index], approval: approved, client: client)
                        staged[index].uploadedID = id
                    }
                }
                let ids = staged.compactMap(\.uploadedID)
                guard ids.count == staged.count else { throw ChatMediaError.badFile }
                if !ids.isEmpty {
                    let json = try JSONSerialization.data(withJSONObject: ids)
                    args["attachment_ids"] = String(decoding: json, as: UTF8.self)
                }
                if let approved {
                    try checkPublication(approved, client: client)
                    guard approved.matches(message) else { throw ChatMediaError.stale }
                }
                _ = try await client.call(name: "room_post", args: args)
                failedMessagesByRoom[message.room]?.removeAll { $0.id == message.id }
                failedMessageNotices[message.id] = nil
                sendingReply = nil; sendingMessage = nil; sendingRoom = nil; sendingFailedID = nil
                lastActionNote = "已发送"
                await refresh()
            } catch {
                let failed = FailedChatMessage(id: message.id, room: message.room, body: message.body,
                    wireBody: message.wireBody, reply: message.reply, attachments: staged)
                failedMessagesByRoom[message.room]?.removeAll { $0.id == message.id }
                failedMessagesByRoom[message.room, default: []].append(failed)
                sendingReply = nil; sendingMessage = nil; sendingRoom = nil; sendingFailedID = nil
                lastActionNote = "操作未完成，请检查连接后重试"
            }
        }
    }

    func discardFailedMessage(_ message: FailedChatMessage) {
        guard sendingFailedID != message.id,
              failedMessagesByRoom[message.room]?.contains(where: { $0.id == message.id }) == true else { return }
        // Discard means restore to the ordinary composer. A private slot
        // must neither absorb that failed message nor lose its own draft.
        guard !archiveFenced(message.room), !hasCharacterDraft(in: message.room) else {
            failedMessageNotices[message.id] = "失败消息已保留。请先在原房间退出角色草稿模式，再恢复消息。"
            return
        }
        let existingReply = replyByRoom[message.room]
        if let reply = message.reply, let existingReply, existingReply != reply {
            failedMessageNotices[message.id] = "当前草稿已有其他引用，请先处理引用再放弃此消息。"; return
        }
        let existingAttachments = attachmentsByRoom[message.room] ?? []
        guard existingAttachments.count + message.attachments.count <= AttachmentLimits.maxCount else {
            failedMessageNotices[message.id] = "当前草稿图片数量已满，请先移除图片再放弃此消息。"; return
        }
        let existingText = message.room == currentRoom ? draftMessage : (roomDrafts[message.room] ?? "")
        let restored = [existingText, message.body].filter { !$0.isEmpty }.joined(separator: "\n")
        if message.room == currentRoom { draftMessage = restored }
        else { persistDraft(restored, in: message.room) }
        if let reply = message.reply, existingReply == nil { replyByRoom[message.room] = reply }
        attachmentsByRoom[message.room] = existingAttachments + message.attachments
        failedMessagesByRoom[message.room]?.removeAll { $0.id == message.id }
        failedMessageNotices[message.id] = nil
    }

    func replyTo(_ message: RoomMessage) {
        guard !composerArchiveFenced, extensionChatComposer == nil else { return }
        let visible = message.deleted ? "（已删除）" : ReplyCodec.decode(message.body).body
        let snapshot = String(visible.prefix(DesignTokens.replySnapshotLimit))
        replyByRoom[currentRoom] = ReplySnapshot(author: message.author, text: snapshot)
        selection = "room"
        composerFocusRequest += 1
    }

    func editMessage(_ message: RoomMessage) {
        guard message.author == "owner", message.kind == "chat", !message.deleted else { return }
        editingMessageId = message.id
        editingMessageText = ReplyCodec.decode(message.body).body
    }

    func saveMessageEdit(_ message: RoomMessage) {
        let text = editingMessageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard message.author == "owner", message.kind == "chat", !message.deleted, !text.isEmpty, let ownerClient else { return }
        let wireText = ReplyCodec.encode(text, reply: ReplyCodec.decode(message.body).reply)
        Task {
            do {
                _ = try await ownerClient.call(name: "message_edit", args: ["message_id": message.id, "new_body": wireText])
                editingMessageId = nil; editingMessageText = ""
                await refresh()
            } catch { lastActionNote = "操作未完成，请检查连接后重试" }
        }
    }

    func deleteMessage(_ message: RoomMessage) {
        guard message.author == "owner", message.kind == "chat", !message.deleted, let ownerClient else { return }
        Task {
            do {
                _ = try await ownerClient.call(name: "message_delete", args: ["message_id": message.id])
                await refresh()
            } catch { lastActionNote = "操作未完成，请检查连接后重试" }
        }
    }

    /// Replace the unfinished @… token with "@成员名 " — always the
    /// half-width @ and the member's canonical hub name, because the
    /// room watcher turns plain-text @全名 into task cards.
    func completeMention(_ member: MemberInfo) {
        guard let r = mentionTokenRange else { return }
        draftMessage.replaceSubrange(r, with: "@\(member.name) ")
        mentionDismissedText = nil
        composerFocusRequest += 1
    }

    func dismissMentions() {
        mentionDismissedText = draftMessage
    }

    func submitComposer() {
        // Ignore callbacks from a replaced ordinary text editor. The local field
        // has its own handler, bound to one exact composer session.
        guard !composerArchiveFenced, extensionChatComposer == nil else { return }
        if showInlineTask {
            if characterModeActive || (mediaTrialSession != nil && CharacterChat.claims(draftMessage)) {
                inlineTaskError = "请关闭派活。角色参考仅在本机对话处理。" + CharacterChat.draftNote
                return
            }
            guard replyByRoom[currentRoom] == nil else { inlineTaskError = "回复消息请先关闭派活"; return }
            createTaskFromDraft()
        } else { sendDraft() }
    }

    private func createTaskFromDraft() {
        guard !inlineTaskSending else { return }
        guard attachments.isEmpty else { inlineTaskError = "派活暂不支持图片，请先移除所选图片或关闭派活。"; return }
        let original = draftMessage
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let client else { inlineTaskError = "中枢未连接，草稿已保留"; return }
        let parts = original.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        var title = String(parts[0]).trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { inlineTaskError = "请在首行填写任务标题"; return }
        let body = parts.count > 1 ? String(parts[1]) : ""
        let tag = "【需批准】"
        if newNeedsApproval && !title.contains(tag) { title = tag + title }
        let assignee = newAssignee
        let room = currentRoom
        let urgent = newUrgent
        inlineTaskError = ""
        inlineTaskSending = true
        Task {
            defer { inlineTaskSending = false }
            do {
                _ = try await client.call(name: "task_create", args: ["room": room, "title": title, "body": body, "assignee_name": assignee, "urgent": urgent])
                newUrgent = false
                if currentRoom == room && draftMessage == original {
                    draftMessage = ""
                    showInlineTask = false
                    newNeedsApproval = approvalDefault
                } else if currentRoom != room && roomDrafts[room] == original {
                    persistDraft("", in: room)
                }
                lastActionNote = "已派活"
                await refresh()
            } catch {
                inlineTaskError = "派活结果未确认，请先查看任务板，草稿已保留"
            }
        }
    }

    func createTask() {
        let tag = "\u{3010}\u{9700}\u{6279}\u{51C6}\u{3011}"
        var title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if newNeedsApproval && !title.contains(tag) { title = tag + title }
        let body = newBody
        let assignee = newAssignee
        let room = currentRoom
        showCreateTask = false
        newTitle = ""; newBody = ""; newNeedsApproval = approvalDefault
        act("已派活") { try await $0.call(name: "task_create",
                                          args: ["room": room, "title": title, "body": body, "assignee_name": assignee]) }
    }

    func approveTask(_ tid: Int) { decideTask(tid, approve: true) }
    func approveAlways(_ task: PackTask, requestID: Int) {
        decideTask(task.id, approve: true, always: (requestID, task.title, task.assignee))
    }
    func rejectTask(_ tid: Int) { decideTask(tid, approve: false) }

    private func decideTask(_ tid: Int, approve: Bool, always: (requestID: Int, title: String, assignee: String?)? = nil) {
        guard !decisionsPending.contains(tid), let client else { return }
        decisionsPending.insert(tid)
        decisionErrors[tid] = nil
        if let always {
            alwaysRuleInFlight.insert(always.requestID)
            alwaysRuleErrors[always.requestID] = nil
            alwaysRuleSucceeded.remove(always.requestID)
        }
        let room = currentRoom
        decisionRooms[tid] = room
        let reason = (rejectReasons[tid] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = approve ? "批准 任务#\(tid)（群主已在 App 批准）" : "拒绝 任务#\(tid)" + (reason.isEmpty ? "" : "：\(reason)")
        Task {
            defer { if let always { alwaysRuleInFlight.remove(always.requestID) } }
            var posted = false
            do {
                _ = try await client.call(name: "room_post", args: ["room": room, "body": body, "kind": "decision"])
                posted = true
                if let always {
                    if let target = always.assignee?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
                        let pattern = try? NSRegularExpression(pattern: #"\[[A-Za-z0-9_-]+\]"#)
                        let range = NSRange(always.title.startIndex..., in: always.title)
                        let match = pattern?.firstMatch(in: always.title, range: range)
                        let action = match.flatMap { Range($0.range, in: always.title) }.map { String(always.title[$0]) } ?? ""
                        do {
                            _ = try await client.call(name: "rule_upsert", args: ["action": action, "target": target, "effect": "allow", "source": "app-always"])
                            alwaysRuleSucceeded.insert(always.requestID)
                        } catch {
                            alwaysRuleErrors[always.requestID] = "本次已批准，但总是允许规则保存未确认，请检查规则后重试。"
                        }
                    } else {
                        alwaysRuleErrors[always.requestID] = "本次已批准，但任务没有指派成员，未保存总是允许规则。"
                    }
                }
                if !approve { _ = try await client.call(name: "task_cancel", args: ["task_id": tid]) }
                lastActionNote = approve ? "已批准任务 #\(tid)" : "已拒绝并取消任务 #\(tid)"
                await refresh()
                if room == currentRoom && connected && !pendingApprovals.contains(where: { $0.taskId == tid }) {
                    decisionsPending.remove(tid); decisionRooms.removeValue(forKey: tid)
                } else {
                    decisionErrors[tid] = "决议已发送，正在等待状态确认"
                }
            } catch {
                decisionErrors[tid] = posted && !approve ? "拒绝已发送，取消任务未确认，请检查任务状态" : "决议结果未确认，请检查房间记录后再操作"
                await refresh()
                if room == currentRoom && connected && !pendingApprovals.contains(where: { $0.taskId == tid }) {
                    decisionsPending.remove(tid); decisionRooms.removeValue(forKey: tid)
                }
            }
        }
    }

    func reviewTask(_ tid: Int, approve: Bool, note: String = "") {
        guard let client else { return }
        let reason = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard approve || !reason.isEmpty else { lastActionNote = "请填写打回理由"; return }
        Task {
            do {
                _ = try await client.call(name: "task_review", args: ["task_id": tid, "approve": approve, "note": reason])
                if !approve { reviewNotes[tid] = reason }
                reviewInputTaskId = nil
                reviewInput = ""
                lastActionNote = approve ? "已关单 #\(tid)" : "已打回 #\(tid)"
                await refresh()
            } catch { lastActionNote = "操作未完成，请检查连接后重试" }
        }
    }

    func openTaskDetail(_ tid: Int) {
        selectedTaskId = tid
        selection = "tasks"
        taskEvents = []; taskRuns = []; taskTransfers = []; taskEventsTruncated = false
        if selectedTask?.isCollaborationTask == true {
            detailLoadNote = ""
            return
        }
        detailLoadNote = "正在读取任务记录…"
        guard let client else { detailLoadNote = "记录暂时无法读取"; return }
        Task {
            do {
                let audit = try await client.call(name: "task_audit", args: ["task_id": tid])
                guard selectedTaskId == tid else { return }
                taskEvents = (audit["events"] as? [[String: Any]]) ?? []
                taskEventsTruncated = boolVal(audit["events_truncated"])
                taskRuns = (audit["runs"] as? [[String: Any]]) ?? []
                taskTransfers = (audit["transfers"] as? [[String: Any]]) ?? []
                detailLoadNote = taskEventsTruncated ? "审计记录仅显示前 200 条" : ""
            } catch { if selectedTaskId == tid { detailLoadNote = "记录暂时无法读取，请重新打开任务重试" } }
        }
    }

    func toggleChatTask(_ tid: Int) { openTaskDetail(tid) }

    func setTaskUrgent(_ task: PackTask) {
        guard !urgentUpdating.contains(task.id) else { return }
        guard let client else { urgentErrors[task.id] = "中枢未连接"; return }
        let tid = task.id
        urgentUpdating.insert(tid)
        urgentErrors[tid] = nil
        Task {
            defer { urgentUpdating.remove(tid) }
            do {
                _ = try await client.call(name: "task_set_urgent", args: ["task_id": tid, "urgent": !task.urgent])
                await refresh()
            } catch let error as HubError {
                switch error {
                case .toolError(let message), .badResponse(let message): urgentErrors[tid] = message
                }
            } catch { urgentErrors[tid] = "加急状态未能更新，请检查连接后重试" }
        }
    }

    func cancelTask(_ tid: Int) {
        act("已取消任务 #\(tid)") { try await $0.call(name: "task_cancel", args: ["task_id": tid]) }
    }
}

@main
struct PackApp: App {
    @NSApplicationDelegateAdaptor(AgentLongTaskAppDelegate.self) private var longTaskLifecycle
    @Environment(\.openWindow) private var openWindow

    init() {
        if !PackTrialLaunch.current.isCandidate { MemberHandoff.cleanupStaleTickets() }
    }

    var body: some Scene {
        WindowGroup {
            if PackTrialLaunch.current == .blocked {
                VStack(alignment: .leading, spacing: 10) {
                    Text("请从试用启动器打开 Pack").font(.headline)
                    Text("启动器会校验版本，并准备与这个 App 对应的独立测试 Hub。")
                    Button("退出 Pack 试用") { NSApplication.shared.terminate(nil) }
                }
                .padding(24)
            } else {
                ContentView()
            }
        }.defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("官方 Freefall（本机检测）") { openWindow(id: "pack-official-freefall") }
                    .disabled(PackTrialLaunch.current == .blocked)
                Button("桌面操作预览（离线）") { openWindow(id: "pack-offline-desktop-preview") }
                    .disabled(PackTrialLaunch.current == .blocked)
            }
        }
        Window("官方 Freefall", id: "pack-official-freefall") {
            if PackTrialLaunch.current == .blocked {
                Text("请先通过试用启动器打开 Pack。").padding(24)
            } else {
                OfficialFreefallView()
            }
        }.defaultSize(width: 575, height: 460)
        Window("桌面操作预览", id: "pack-offline-desktop-preview") {
            if PackTrialLaunch.current == .blocked {
                Text("请先通过试用启动器打开 Pack。").padding(24)
            } else {
                DesktopPreviewDemoView()
            }
        }.defaultSize(width: 570, height: 390)
    }
}
