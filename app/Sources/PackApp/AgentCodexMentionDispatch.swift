#if DEBUG
import Darwin
import Foundation
import PackCore

enum AgentCodexMention {
    /// Reserve the leading explicit command, including an empty command.
    /// Email addresses, inline mentions and longer member names remain chat.
    static func text(in body: String) -> String? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipient = trimmed.prefix { !$0.isWhitespace }
        guard recipient.lowercased() == "@codex" else { return nil }
        return trimmed.dropFirst(recipient.count).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class AgentCodexMentionDispatch {
    enum Preparation: Equatable {
        case idle
        case preparing
        case ready
        case notPrepared
        case cancelled
    }

    private let profileID: UUID
    private let route: AgentCodexRoomTextRoute
    private var task: Task<Void, Never>?
    private var publishing = false
    private(set) var preview: AgentCodexRoomTextRoute.Preview?
    var onPreparationChange: (@MainActor (Preparation) -> Void)?
    private(set) var preparation: Preparation = .idle {
        didSet {
            if oldValue != preparation { onPreparationChange?(preparation) }
        }
    }

    init(profileID: UUID, route: AgentCodexRoomTextRoute) {
        self.profileID = profileID
        self.route = route
    }

    @discardableResult
    func start(text: String, room: String) -> Bool {
        guard task == nil, !publishing, preview == nil, !text.isEmpty,
              let target = route.captureTarget(), target.room == room else { return false }
        preparation = .preparing
        task = Task { [weak self] in
            guard let self else { return }
            defer { task = nil }
            do {
                let next = try await route.prepare(profileID: profileID, text: text, expectedTarget: target)
                guard !Task.isCancelled else { return }
                preview = next
                preparation = .ready
            } catch {
                if !Task.isCancelled { preparation = .notPrepared }
            }
        }
        return true
    }

    func waitForPreparation() async {
        await task?.value
    }

    func canConfirm(previewID: UUID) -> Bool {
        guard let preview, preview.id == previewID, !publishing else { return false }
        return route.captureTarget() == preview.target
    }

    /// Confirm by the identifier of the immutable room-bound review.
    /// A failed or uncertain publication never restores the approval.
    func confirm(previewID: UUID) async -> AgentRoomReplyOutcome {
        guard preview?.id == previewID else { return .notSent("没有可确认的本机回复。") }
        preview = nil
        preparation = .idle
        publishing = true
        defer { publishing = false }
        return await route.confirm(previewID: previewID)
    }

    func cancel() {
        let wasPending = preparation == .preparing || preparation == .ready
        task?.cancel()
        route.cancel()
        preview = nil
        if wasPending {
            preparation = .cancelled
        } else if preparation == .notPrepared {
            preparation = .idle
        }
    }
}

enum AgentCodexMentionSimulationScope {
    static let flag = "--pack-debug-codex-fixture"
    static let directoryName = "Pack-Debug-Codex-Fixture"
    static let markerName = ".pack-debug-codex-fixture"
    static let markerBytes = Data("pack-debug-codex-fixture-v1\n".utf8)

    static func permits(arguments: [String], launch: PackTrialLaunch,
                        active: PackTrialLaunch.Session?, hubURL: String?) -> Bool {
        guard arguments.filter({ $0 == flag }).count == 1,
              let launched = launch.session, launched == active,
              launched.workspace.lastPathComponent == directoryName,
              hubURL == PackTrialLaunch.hubURL else { return false }

        let path = launched.workspace.appendingPathComponent(markerName).path
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o170000 == 0o100000, info.st_mode & 0o077 == 0,
              info.st_size == markerBytes.count else { return false }
        var bytes = [UInt8](repeating: 0, count: markerBytes.count + 1)
        let count = bytes.withUnsafeMutableBytes { buffer in
            Darwin.read(fd, buffer.baseAddress, buffer.count)
        }
        return count == markerBytes.count && Data(bytes.prefix(markerBytes.count)) == markerBytes
    }
}

extension AppState {
    /// An explicit Debug launch flag installs a fixed local simulation only.
    /// This profile lives in this window, with no login or registry write.
    func enableCodexMentionSimulationIfRequested(arguments: [String]) {
        guard codexMentionDispatch == nil, let target = agentReplyTarget(),
              permitsCodexMentionSimulation(arguments: arguments, target: target) else { return }
        let id = UUID()
        let profile = AgentProfile(id: id, providerID: "codex", displayName: "Codex 本机模拟",
            mode: .nativeAccount, credentialReference: .forProfile(id: id, mode: .nativeAccount),
            contextBoundary: .providerAccount, memoryBoundary: .providerManaged, enabledCapabilities: [])
        let route = AgentCodexRoomTextRoute(
            profileForID: { $0 == id ? profile : nil },
            currentRoom: { [weak self] in
                guard let self, let current = self.agentReplyTarget(),
                      self.permitsCodexMentionSimulation(arguments: arguments, target: current) else { return nil }
                return current
            },
            runner: { _ in "这是 Pack 的本机模拟回复。" },
            publish: { [weak self] publication, target in
                guard let self, self.permitsCodexMentionSimulation(arguments: arguments, target: target) else {
                    return .notSent("本机试用群聊已变化，未发布。")
                }
                return await self.publishAgentReply(publication, to: target)
            })
        codexMentionDispatch = AgentCodexMentionDispatch(profileID: id, route: route)
    }

    private func permitsCodexMentionSimulation(arguments: [String], target: AgentRoomReplyTarget) -> Bool {
        AgentCodexMentionSimulationScope.permits(arguments: arguments, launch: .current,
                                                 active: mediaTrialSession, hubURL: target.hubURL)
    }

    /// The shared app installs no runner by default. Selection is explicit at composition,
    /// and the route revalidates that same local profile before review and send.
    func bindCodexMentionFixture(profileID: UUID, model: AgentManagementModel,
                                 fixtureRunner: AgentCodexRoomTextRoute.FixtureRunner? = nil) {
        codexMentionDispatch = makeCodexRoomTextRoute(model: model, fixtureRunner: fixtureRunner).map {
            AgentCodexMentionDispatch(profileID: profileID, route: $0)
        }
    }
}
#endif
