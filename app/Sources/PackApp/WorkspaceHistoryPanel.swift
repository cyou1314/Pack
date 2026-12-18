import AppKit
import SwiftUI
import PackCore

/// One active journal per signed-in trial. Closing settings does not interrupt a
/// backup. Signing out, revoked credentials, stopping or switching accounts does.
@MainActor
final class HistoryCoordinator: ObservableObject {
    @Published private(set) var root: PackDrive.File?
    @Published private(set) var graph: HistoryGraph?
    @Published private(set) var cursor: HistoryCursor?
    @Published private(set) var review: HistoryReview?
    @Published private(set) var busy = false
    @Published private(set) var automatic = false
    @Published private(set) var status = ""
    @Published private(set) var health = WorkspaceSyncHealth()
    @Published private(set) var catalogNeedsCheck = false
    @Published private(set) var catalogAuditStatus = ""
    @Published private(set) var canRememberVisibleCatalog = false
    @Published private(set) var auditingCatalog = false
    @Published private(set) var catalogAuditHasUncertainty = false
    // A later list cannot prove an unacknowledged publication or its uploads
    // never happened. Keep the warning for this opened space.
    @Published private(set) var possibleUnconfirmedWrites = false
    private let uptime: () -> TimeInterval
    private var history: WorkspaceHistory?
    private var catalogScope: String?
    private var operation: Task<Void, Never>?
    private var catalogAudit: Task<Void, Never>?
    private var catalogReview: HistoryGraph?
    private var timer: Task<Void, Never>?
    private var generation = UUID()
    private var reviewGeneration = UUID()
    func inspectionTicket() -> UUID { reviewGeneration }
    func acceptsInspection(_ ticket: UUID) -> Bool { ticket == reviewGeneration }

    func stop() {
        generation = UUID()
        reviewGeneration = UUID()
        timer?.cancel()
        operation?.cancel()
        catalogAudit?.cancel()
        catalogAudit = nil
        catalogReview = nil
        catalogAuditStatus = ""
        canRememberVisibleCatalog = false
        auditingCatalog = false
        catalogAuditHasUncertainty = false
        timer = nil
        operation = nil
        busy = false
        automatic = false
        health.stop()
        catalogNeedsCheck = false
        possibleUnconfirmedWrites = false
        graph = nil
        cursor = nil
        root = nil
        history = nil
        catalogScope = nil
        review = nil
        status = ""
    }

    private func check(_ drive: PackDrive, _ session: PackTrialLaunch.Session) throws {
        try Task.checkCancellation()
        try WorkspaceRecovery.requireIdentity(drive.identity, current: PackGoogleAccount.shared.drive?.identity,
                                              session: session, active: PackTrialLaunch.current.session)
    }

    private func perform(_ work: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        review = nil
        let epoch = generation
        operation = Task {
            defer { if generation == epoch { busy = false; operation = nil } }
            do {
                try Task.checkCancellation()
                try await work()
            } catch {
                guard generation == epoch else { return }
                // A failed create, review or apply is never scheduled again.
                // In particular a lost resolve response may already have written.
                if automatic {
                    timer?.cancel()
                    timer = nil
                    automatic = false
                    health.pause()
                }
                if let issue = error as? HistoryIssue {
                    if issue == .changed || issue == .missing { catalogNeedsCheck = true }
                    status = issue.localizedDescription
                }
                else if let issue = error as? WorkspaceIssue { status = issue.localizedDescription }
                else if let issue = error as? GoogleConnectionError { status = issue.localizedDescription }
                else { status = "本次结果未确认。请先刷新核对，不会自动重试。" }
            }
        }
    }

    private let prefs: PackPreferences

    init(preferences: PackPreferences = .current,
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        prefs = preferences
        self.uptime = uptime
    }

    func checkpoint(_ history: WorkspaceHistory, session: PackTrialLaunch.Session) throws -> HistoryCursor? {
        guard prefs.launch.session == session else { throw HistoryIssue.invalid }
        let key = history.checkpointKey()
        if let pending = prefs.dictionary(forKey: key + ".restore") as? [String: String],
           let applied = prefs.string(forKey: "workspace.applied"), pending["ticket"] == applied {
            let receipt = try Data(contentsOf: session.workspace.appendingPathComponent(".pack-restore-receipt"))
            let result = try HistoryCursor.restored(receipt: receipt, applied: applied, pending: pending)
            save(result, history)
            return result
        }
        guard let record = prefs.dictionary(forKey: key) else { return nil }
        guard let id = record["version"] as? String, let hash = record["baseline"] as? String else {
            throw HistoryIssue.invalid
        }
        return HistoryCursor(id: id, baseline: hash, imported: record["imported"] as? Bool ?? false)
    }

    func save(_ value: HistoryCursor, _ history: WorkspaceHistory) {
        let key = history.checkpointKey()
        prefs.set(["version": value.id, "baseline": value.baseline,
                                     "imported": value.imported] as [String: Any], forKey: key)
        prefs.removeObject(forKey: key + ".restore")
        cursor = value
    }

    /// The launcher, not the active database, consumes the staged request.
    func stageRestore(_ content: HistoryContent, version: String, history: WorkspaceHistory,
                      state: AppState, session: PackTrialLaunch.Session,
                      authorization: WorkspaceRecovery.Authorization, expected: GoogleIdentity,
                      current: GoogleIdentity?, active: PackTrialLaunch.Session?) throws {
        guard prefs.launch.session == session else { throw HistoryIssue.invalid }
        let ticket = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let bytes = try content.stageData(ticket: ticket)
        try WorkspaceRecovery.validate(authorization, expected: expected, current: current,
                                       session: session, active: active)
        try WorkspaceRecovery.stage(bytes, state: state, session: session)
        prefs.set(["ticket": ticket, "version": version], forKey: history.checkpointKey() + ".restore")
    }

    func open(_ file: PackDrive.File?, drive: PackDrive, state: AppState, session: PackTrialLaunch.Session) {
        guard !busy else { return }
        stop()
        perform { [self] in
            try check(drive, session)
            status = "正在连接同步空间…"
            let chosen: PackDrive.File
            if let file { chosen = file }
            else {
                chosen = try await drive.createHistory()
                try check(drive, session)
                await PackGoogleAccount.shared.refresh()
            }
            try check(drive, session)
            let stream = try await WorkspaceHistory(drive: drive, root: chosen)
            let listed = try await stream.list()
            try check(drive, session)
            let saved = try checkpoint(stream, session: session)
            guard saved.map({ listed.byID[$0.id] != nil }) ?? true else { throw HistoryIssue.missing }
            history = stream
            catalogScope = stream.checkpointKey()
            root = chosen
            cursor = saved
            graph = listed
            status = "仅查看。可下载版本核对，或开启本次会话的增量备份。"
            if file == nil {
                try await synchronize(drive, state, session)
            }
        }
    }

    var syncLabel: String {
        if automatic && review != nil { return "核对期间暂停" }
        return WorkspaceSyncStatus.label(health.phase, now: uptime())
    }

    var requiresCheck: Bool {
        if catalogNeedsCheck { return true }
        switch health.phase {
        case .waiting, .paused: return true
        default: return false
        }
    }

    // One timer per session. After a read-only connectivity failure use
    // bounded monotonic deadlines rather than replaying every five minutes.
    private func schedule(_ drive: PackDrive, _ state: AppState, _ session: PackTrialLaunch.Session) {
        timer?.cancel()
        timer = nil
        guard automatic else { return }
        let delay: TimeInterval
        switch health.phase {
        case .ready: delay = 300
        case .waiting(_, _, let next): delay = max(1, next - uptime())
        default: return
        }
        let epoch = generation
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            while !Task.isCancelled {
                guard let self, epoch == self.generation, self.automatic else { return }
                if !self.busy && self.review == nil {
                    self.sync(drive, state, session, scheduled: true)
                    return
                }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }

    func sync(_ drive: PackDrive, _ state: AppState, _ session: PackTrialLaunch.Session, scheduled: Bool = false) {
        guard review == nil, !catalogNeedsCheck, scheduled ? automatic : !requiresCheck else { return }
        perform { [self] in
            try check(drive, session)
            try await synchronize(drive, state, session, scheduled: scheduled)
        }
    }

    private func synchronize(_ drive: PackDrive, _ state: AppState, _ session: PackTrialLaunch.Session,
                             scheduled: Bool = false) async throws {
        guard let history else { throw HistoryIssue.missing }
        let epoch = generation
        await runBackup(history, scheduled: scheduled, validate: { try self.check(drive, session) },
                        snapshot: { try await HistoryContent(export: state.exportWorkspace(session)) })
        if generation == epoch { schedule(drive, state, session) }
    }

    /// Manual retry always means re-read, never resubmit. Stop the pending
    /// scheduler and require fresh consent before a subsequent upload.
    func recheck(_ drive: PackDrive, _ session: PackTrialLaunch.Session) {
        guard !busy, requiresCheck, review == nil, let history else { return }
        perform { [self] in
            try await recheckListing(history) { try self.check(drive, session) }
        }
    }

    func refresh(_ drive: PackDrive, _ session: PackTrialLaunch.Session) {
        guard !busy, !automatic, review == nil, let history else { return }
        perform { [self] in
            try await refreshListing(history) { try self.check(drive, session) }
        }
    }

    func recheckListing(_ stream: WorkspaceHistory, validate: @MainActor () throws -> Void) async throws {
        guard requiresCheck else { throw HistoryIssue.changed }
        timer?.cancel()
        timer = nil
        automatic = false
        health.pause()
        let epoch = generation
        try await refreshListing(stream, validate: validate)
        guard epoch == generation else { throw CancellationError() }
        health.stop()
        status = possibleUnconfirmedWrites
            ? "已重新读取云端目录，未上传。仍无法确认上次上传的全部结果。请核对版本；如需继续，请重新开启。"
            : "已重新读取云端目录，未上传。请核对版本；如需继续备份，请重新开启。"
    }

    /// Independent from sync/restore. A local receipt cannot clear any other
    /// safety gate or grant a newly approved backup, import or rollback.
    func auditVisibleCatalog(_ drive: PackDrive, _ session: PackTrialLaunch.Session, remember: Bool = false) {
        guard !busy, !automatic, !auditingCatalog, prefs.launch.session == session, let history
        else { return }
        let reviewed = remember && canRememberVisibleCatalog ? catalogReview : nil
        guard !remember || reviewed != nil else { return }
        let epoch = generation
        catalogReview = nil
        canRememberVisibleCatalog = false
        auditingCatalog = true
        catalogAuditHasUncertainty = true
        catalogAuditStatus = "正在只读核对历史目录…"
        catalogAudit = Task {
            defer {
                if generation == epoch { auditingCatalog = false; catalogAudit = nil }
            }
            do {
                let result = try await history.auditCatalog(in: session, recording: reviewed) {
                    guard generation == epoch, !busy, !automatic, review == nil
                    else { throw CancellationError() }
                    try check(drive, session)
                }
                guard generation == epoch else { return }
                switch result.observation {
                case .noReference:
                    catalogAuditStatus = "本机没有可核实的旧对照。只能看到当前 \(result.graph.recordCount) 条记录，历史完整性未知。"
                    catalogReview = result.graph
                    canRememberVisibleCatalog = true
                case .preserved(let prior, let added):
                    catalogAuditHasUncertainty = false
                    catalogAuditStatus = "仍可看到本机曾记住的 \(prior) 条记录，另见 \(added) 条。没有覆盖对照，也没有检查版本内容。"
                case .remembered(let count):
                    catalogAuditStatus = "已记住本次可见的 \(count) 条记录，仅作以后本机对照。不能证明过去记录完整或内容可恢复。"
                }
            } catch {
                guard generation == epoch else { return }
                if let failure = error as? HistoryCatalogPinIssue {
                    catalogAuditStatus = failure.localizedDescription
                } else if let failure = error as? HistoryIssue, failure == .changed {
                    catalogAuditStatus = "可见目录已变化。未更新本机对照，请重新核对。"
                } else {
                    catalogAuditStatus = "未能核对。请检查原账号和连接；历史完整性未知。"
                }
            }
        }
    }

    /// The production refresh button and the safety recheck use the same
    /// read-only path. Refreshing an open space does not discard earlier pins.
    func refreshListing(_ stream: WorkspaceHistory, validate: @MainActor () throws -> Void) async throws {
        let scope = stream.checkpointKey()
        guard catalogScope == nil || catalogScope == scope else { throw HistoryIssue.changed }
        let epoch = generation
        status = "正在核对云端目录，不上传…"
        catalogNeedsCheck = true
        try validate()
        let listed = try await stream.list()
        try validate()
        guard epoch == generation else { throw CancellationError() }
        try validateListing(listed)
        catalogScope = scope
        graph = listed
        catalogNeedsCheck = false
        status = "已刷新云端目录，未上传。"
    }

    // An incomplete listing must not be used to decide that an upload was lost.
    private func validateListing(_ listed: HistoryGraph, retaining prior: HistoryGraph? = nil) throws {
        if let cursor, listed.byID[cursor.id] == nil { throw HistoryIssue.missing }
        if let observed = prior ?? graph, !listed.preservesCatalog(observed) { throw HistoryIssue.changed }
    }

    /// The production path and deterministic transport test share all phases.
    /// Only listing can automatically retry. The local Hub export and publish
    /// boundaries are intentionally conservative, including lost POST receipts.
    func runBackup(_ stream: WorkspaceHistory, scheduled: Bool,
                   validate: @MainActor () throws -> Void,
                   snapshot: @MainActor () async throws -> HistoryContent) async {
        let scope = stream.checkpointKey()
        guard review == nil, !catalogNeedsCheck, catalogScope == nil || catalogScope == scope else { return }
        if !automatic {
            guard !scheduled, health.phase == .disabled else { return }
            health.start()
            automatic = true
        }
        guard let ticket = health.begin(at: uptime()) else { return }
        let epoch = generation
        var stage = WorkspaceSyncStatus.Stage.listing
        @MainActor func checkSession() throws {
            try Task.checkCancellation()
            guard generation == epoch else { throw CancellationError() }
            try validate()
        }
        do {
            try checkSession()
            status = "正在检查云端版本…"
            let before = try await stream.list()
            try checkSession()
            try validateListing(before)
            catalogScope = scope
            graph = before
            stage = .exporting
            status = "正在读取本机快照…"
            let current = try await snapshot()
            try checkSession()
            stage = .publishing
            status = "正在备份并核对云端结果…"
            let saved: HistoryCursor
            do {
                saved = try await stream.backup(current, cursor: cursor, graph: before, verifyUnchanged: !scheduled)
            } catch is WorkspaceHistory.CapacityRefusedBeforeWrite {
                guard generation == epoch else { return }
                // This attempt is known not to have written a snapshot. Keep
                // any older unknown result and the inspected catalog intact.
                automatic = false
                timer?.cancel()
                timer = nil
                health.stop()
                status = possibleUnconfirmedWrites
                    ? "同步空间已满，本次未上传快照；此前的上传结果仍需核对。旧版本保留。"
                    : "同步空间已满，本次未上传快照。旧版本可查看，可另建空间继续备份。"
                return
            }
            let metadataOnly = scheduled && saved == cursor
            try checkSession()
            let after = try await stream.list()
            try checkSession()
            try validateListing(after, retaining: before)
            guard after.byID[saved.id] != nil else { throw HistoryIssue.changed }
            save(saved, stream)
            graph = after
            health.finish(ticket, at: uptime())
            if after.tips.count > 1 {
                status = "多台设备有不同改动。各版本均保留，请逐一核对后选择。"
            } else if after.tips != [saved.id] {
                status = "云端有新版本，请核对后接收。本机未被覆盖。"
            } else if metadataOnly {
                status = "本机无改动，仅核对了版本列表。立即备份可重新校验全部文件。"
            } else {
                status = "已核对本次快照 · " + Date().formatted(date: .omitted, time: .standard)
            }
        } catch {
            guard epoch == generation else { return }
            health.finish(ticket, failure: WorkspaceSyncStatus.failure(error, stage: stage), at: uptime())
            if stage == .publishing { possibleUnconfirmedWrites = true }
            // A normal bounded retry is still allowed after a failed read.
            // The status model blocks estimates while waiting or paused.
            status = WorkspaceSyncStatus.detail(error, stage: stage)
        }
        if case .paused = health.phase {
            automatic = false
            timer?.cancel()
            timer = nil
        }
    }

    func inspect(_ id: String, drive: PackDrive, state: AppState, session: PackTrialLaunch.Session) {
        guard !requiresCheck else { return }
        let request = inspectionTicket()
        perform { [self] in
            guard let history else { throw HistoryIssue.missing }
            try check(drive, session)
            status = "正在下载并核对…"
            let latest = try await history.list()
            try check(drive, session)
            try validateListing(latest)
            graph = latest
            let current = try await HistoryContent(export: state.exportWorkspace(session))
            let result = try await history.review(id, graph: latest, local: current, cursor: cursor)
            try check(drive, session)
            graph = latest
            guard acceptsInspection(request) else { status = ""; return }
            review = result
            status = result.protected ? "已核对。所有历史版本都将保留。" : "本机安全副本未通过核对或尚未保存。请先检查原版本并备份本机，暂不可替换。"
        }
    }

    func dismissReview() {
        reviewGeneration = UUID()
        if review != nil { status = "" }
        review = nil
    }

    enum Application { case recover, resolve, drafts }

    struct Confirmation {
        let action: Application
        let operation: UUID
    }

    // Called only after fresh identity, catalog, review, and composer checks.
    // The transport can prove only its dedicated capacity refusal was pre-write.
    func resolveReviewedVersion(_ preview: HistoryReview, stream: WorkspaceHistory, latest: HistoryGraph,
                                current: HistoryContent, validate: @MainActor () throws -> Void) async throws {
        let id: String
        let after: HistoryGraph
        let epoch = generation
        graph = latest
        do {
            id = try await stream.resolve(preview, graph: latest, current: current, cursor: cursor)
            after = try await stream.list()
            try validate()
            try validateListing(after, retaining: latest)
            guard after.byID[id] != nil else { throw HistoryIssue.changed }
        } catch is WorkspaceHistory.CapacityRefusedBeforeWrite {
            guard generation == epoch else { return }
            try validate()
            automatic = false
            timer?.cancel()
            timer = nil
            health.stop()
            status = possibleUnconfirmedWrites
                ? "同步空间已满，本次未写入云端；此前的上传结果仍需核对。旧版本保留。"
                : "同步空间已满，本次未写入云端。旧版本仍可下载查看。"
            return
        } catch {
            if generation == epoch {
                possibleUnconfirmedWrites = true
                catalogNeedsCheck = true
            }
            throw error
        }
        graph = after
        if try preview.content.baseline() == preview.local {
            save(HistoryCursor(id: id, baseline: preview.local), stream)
        }
        status = after.tips == [id] ? "已设为云端最新。未替换本机，可核对后接收。"
            : "出现并发改动，已保存为独立分支。请再次核对。"
    }

    func apply(_ confirmation: Confirmation, drive: PackDrive, state: AppState, session: PackTrialLaunch.Session) {
        guard !requiresCheck, let preview = review, preview.operation == confirmation.operation else { return }
        let action = confirmation.action
        perform { [self] in
            guard let history else { throw HistoryIssue.missing }
            try check(drive, session)
            status = "正在复查本机和云端…"
            if action != .recover {
                guard preview.protected, let graph else { throw HistoryIssue.changed }
                let prior = try await HistoryContent(export: state.exportWorkspace(session))
                try await history.verifySafety(cursor, local: prior, graph: graph)
                try check(drive, session)
            }
            // Re-snapshot after the network read. No suspension from the last
            // composer/state check to the actual local write.
            let latest = try await history.list()
            try check(drive, session)
            try validateListing(latest)
            let authorization: WorkspaceRecovery.Authorization?
            if action == .resolve {
                authorization = nil
            } else {
                // Read the broker again without forcing another exchange of
                // a still-valid credential. The snapshot below may suspend.
                authorization = try await WorkspaceRecovery.authorize(drive.identity,
                    current: { PackGoogleAccount.shared.drive?.identity },
                    session: session, active: { PackTrialLaunch.current.session },
                    access: { try await drive.renewal.access() })
            }
            let current = try await HistoryContent(export: state.exportWorkspace(session))
            try check(drive, session)
            try preview.validate(graph: latest, current: current, cursor: cursor)
            let stored = prefs.dictionary(forKey: "pack.roomDrafts")
            guard (stored as? [String: String]) == current.header.drafts,
                  state.roomDrafts == current.header.drafts, state.currentRoom == current.header.room,
                  state.lastSeenByRoom == current.header.seen else { throw HistoryIssue.changed }
            switch action {
            case .resolve:
                try await resolveReviewedVersion(preview, stream: history, latest: latest, current: current,
                                                 validate: { try self.check(drive, session) })
            case .drafts:
                guard preview.draftOnly, preview.protected, !WorkspaceRecovery.hasPendingWork(state),
                      state.draftMessage == (current.header.drafts[state.currentRoom] ?? "")
                else { throw HistoryIssue.changed }
                let baseline = try preview.content.baseline()
                guard let authorization else { throw WorkspaceIssue.unavailable }
                try WorkspaceRecovery.validate(authorization, expected: drive.identity,
                    current: PackGoogleAccount.shared.drive?.identity, session: session,
                    active: PackTrialLaunch.current.session)
                state.roomDrafts = preview.content.header.drafts
                state.showCurrentDraft()
                prefs.set(state.roomDrafts, forKey: "pack.roomDrafts")
                save(HistoryCursor(id: preview.version.id, baseline: baseline), history)
                graph = latest
                status = "已同步核对过的草稿，原版本保留。"
            case .recover:
                guard let authorization else { throw WorkspaceIssue.unavailable }
                try stageRestore(preview.content, version: preview.version.id, history: history,
                    state: state, session: session, authorization: authorization, expected: drive.identity,
                    current: PackGoogleAccount.shared.drive?.identity, active: PackTrialLaunch.current.session)
                stop()
                status = "已准备恢复，请退出 Pack，让启动器检查空白工作区并重启。"
                NSApplication.shared.terminate(nil)
            }
        }
    }
}

@MainActor
struct WorkspaceHistoryPanel: View {
    @ObservedObject var state: AppState
    let session: PackTrialLaunch.Session
    @ObservedObject var coordinator: HistoryCoordinator
    let drive: PackDrive
    let spaces: [PackDrive.File]
    let occupied: Bool
    @State private var selected = ""
    @State private var version = ""
    @State private var newSpace = false
    @State private var authorize = false
    @State private var confirm: HistoryCoordinator.Confirmation?

    private var chosen: PackDrive.File? { spaces.first { $0.id == selected } ?? spaces.first }
    private func label(_ file: PackDrive.File) -> String { "同步空间 " + String(file.name.suffix(8)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let root = coordinator.root, let graph = coordinator.graph {
                HStack {
                    Text(label(root)).bold()
                    Text(coordinator.syncLabel)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("停止并关闭") { coordinator.stop() }
                }
                if graph.tips.count > 1 {
                    Text("冲突：\(graph.tips.count) 个分支。不会自动合并、覆盖本机或执行任务。")
                        .foregroundStyle(.orange)
                }
                if graph.tips.count > 16 || graph.recordCount >= HistoryGraph.writeLimit {
                    Text("已超过分支或写入上限。可分别在空白目录恢复所需版本，再新建空间，不会覆盖历史。")
                        .font(.caption)
                }
                if coordinator.review == nil {
                    HStack {
                        if coordinator.requiresCheck {
                            Button("重新核对云端（不上传）") { coordinator.recheck(drive, session) }
                        } else if coordinator.automatic {
                            Button("立即增量备份并刷新") { coordinator.sync(drive, state, session) }
                        } else {
                            Button("开启本次会话增量备份…") { newSpace = false; authorize = true }
                            Button("刷新版本（不上传）") { coordinator.refresh(drive, session) }
                        }
                    }.disabled(coordinator.busy)
                }
                WorkspaceRetentionStatus(coordinator: coordinator, graph: graph)
                HStack {
                    Button("核对曾见目录（不上传）") { coordinator.auditVisibleCatalog(drive, session) }
                    if coordinator.canRememberVisibleCatalog {
                        Button("记住本次可见清单（仅本机）") {
                            coordinator.auditVisibleCatalog(drive, session, remember: true)
                        }
                    }
                }.disabled(coordinator.busy || coordinator.automatic || coordinator.auditingCatalog
                           || coordinator.review != nil)
                if !coordinator.catalogAuditStatus.isEmpty {
                    Text(coordinator.catalogAuditStatus).font(.caption).textSelection(.enabled)
                }
                versions(graph).disabled(coordinator.busy || coordinator.requiresCheck)
            } else {
                HStack {
                    Button("新建同步空间并自动备份…") { newSpace = true; authorize = true }
                    if let chosen {
                        Picker("同一账号", selection: Binding(get: { self.chosen?.id ?? "" }, set: { selected = $0 })) {
                            ForEach(spaces) { item in Text(label(item)).tag(item.id) }
                        }
                        Button("查看版本") { coordinator.open(chosen, drive: drive, state: state, session: session) }
                    }
                }.disabled(coordinator.busy)
                if coordinator.busy { Button("停止连接") { coordinator.stop() } }
            }
            if coordinator.busy { ProgressView().controlSize(.small) }
            if !coordinator.status.isEmpty { Text(coordinator.status).font(.callout).textSelection(.enabled) }
        }
        .confirmationDialog("向 \(drive.identity.email) 开启本次会话自动增量备份？", isPresented: $authorize) {
            Button("确认开启并备份本机") {
                if newSpace { coordinator.open(nil, drive: drive, state: state, session: session) }
                else if coordinator.root != nil { coordinator.sync(drive, state, session) }
            }
        } message: {
            Text("将立即并每 5 分钟检查，读取目录遇到临时网络问题会限次重试；上传结果不明时暂停。仅上传有变动的工作内容（含消息、任务、记忆、草稿和附件，单次快照上限 64 MiB）。密钥同存于 Drive 应用空间。首次加入已有空间会把本机另存为分支。停止、退出或登录过期后不再自动备份。")
        }
        .confirmationDialog("确认应用已核对的版本？", isPresented: Binding(
            get: { confirm != nil }, set: { if !$0 { confirm = nil } }
        ), presenting: confirm) { action in
            Button("确认") { coordinator.apply(action, drive: drive, state: state, session: session) }
        } message: { confirmation in
            switch confirmation.action {
            case .resolve: Text("所选内容将成为云端最新版本，所有原分支保留。本机不会被替换。")
            case .drafts: Text("仅将本机草稿替换为所选版本，包括删除的草稿。本机原稿已有备份，任务和消息不变。")
            case .recover: Text("Pack 将退出并重新打开。启动器将再次检查目录为空，运行中的任务不会自动执行，登录需要重新授权。")
            }
        }
        .onChange(of: drive.identity.epoch) { _, _ in
            selected = ""; version = ""; confirm = nil; authorize = false
        }
        .onDisappear { confirm = nil; authorize = false; coordinator.dismissReview() }
    }

    @ViewBuilder private func versions(_ graph: HistoryGraph) -> some View {
        if let review = coordinator.review {
            Text(review.version.label).font(.headline)
            Text(review.summary).font(.caption)
            let drafts = review.content.header.drafts.sorted { $0.key < $1.key }
            if !drafts.isEmpty {
                DisclosureGroup("查看该版本草稿（\(drafts.count)）") {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(drafts, id: \.key) { pair in
                                Text(pair.key).bold()
                                Text(verbatim: pair.value).textSelection(.enabled)
                            }
                        }
                    }.frame(maxHeight: 160)
                }
            }
            HStack {
                if review.draftOnly { Button("接收草稿…") { confirm = .init(action: .drafts, operation: review.operation) } }
                if graph.tips != [review.version.id] {
                    Button("将此版设为云端最新…") { confirm = .init(action: .resolve, operation: review.operation) }.disabled(!review.protected || graph.tips.count > 16 || graph.recordCount >= HistoryGraph.writeLimit)
                }
                if !occupied {
                    Button("恢复到空白工作区…") { confirm = .init(action: .recover, operation: review.operation) }
                }
                Button("返回") { coordinator.dismissReview() }
            }
            if occupied { Text("完整恢复请使用新解压的空白试用目录。").font(.caption) }
        } else if let item = graph.byID[version] ?? graph.versions.first {
            Picker("历史版本", selection: Binding(get: { item.id }, set: { version = $0 })) {
                ForEach(graph.versions) { entry in
                    Text((graph.tips.contains(entry.id) ? "分支 · " : "")
                         + (coordinator.cursor?.id == entry.id ? "本机基线 · " : "") + entry.label).tag(entry.id)
                }
            }
            Button("下载并核对该版本") {
                coordinator.inspect(item.id, drive: drive, state: state, session: session)
            }
        }
    }
}
