#if DEBUG
import Foundation
import PackCore

/// Explicit, local fixture seam. Nothing in the shared model supplies a runner.
@MainActor
final class AgentCodexRoomTextRoute {
    struct Input: Equatable {
        let profileID: UUID
        let text: String
    }

    struct Preview: Identifiable, Equatable {
        let id: UUID
        let profileID: UUID
        let profileLabel: String
        let target: AgentRoomReplyTarget
        let publication: AgentReplyPublication
    }

    enum Refusal: Error, Equatable {
        case busy
        case invalidBinding
        case invalidText
        case contextChanged
    }

    typealias FixtureRunner = @MainActor (Input) async throws -> String
    typealias RoomPublisher = @MainActor (AgentReplyPublication, AgentRoomReplyTarget) async -> AgentRoomReplyOutcome

    private let profileForID: @MainActor (UUID) -> AgentProfile?
    private let currentRoom: @MainActor () -> AgentRoomReplyTarget?
    private let runner: FixtureRunner
    private let publish: RoomPublisher
    private var revision = UUID()
    private var busy = false
    private var pending: (profile: AgentProfile, preview: Preview)?

    init(profileForID: @escaping @MainActor (UUID) -> AgentProfile?,
         currentRoom: @escaping @MainActor () -> AgentRoomReplyTarget?,
         runner: @escaping FixtureRunner,
         publish: @escaping RoomPublisher) {
        self.profileForID = profileForID
        self.currentRoom = currentRoom
        self.runner = runner
        self.publish = publish
    }

    private func boundProfile(_ id: UUID) -> AgentProfile? {
        guard let profile = profileForID(id), profile.id == id, profile.providerID == "codex",
              profile.mode == .nativeAccount,
              profile.credentialReference == .forProfile(id: id, mode: .nativeAccount),
              profile.enabledCapabilities.isEmpty, (try? profile.validate()) != nil else { return nil }
        return profile
    }

    func captureTarget() -> AgentRoomReplyTarget? {
        currentRoom()
    }

    func prepare(profileID: UUID, text: String, expectedTarget: AgentRoomReplyTarget? = nil) async throws -> Preview {
        guard !busy, pending == nil else { throw Refusal.busy }
        guard let profile = boundProfile(profileID), let target = currentRoom(),
              target.roomID > 0, target.hubURL == PackTrialLaunch.hubURL else { throw Refusal.invalidBinding }
        guard expectedTarget == nil || expectedTarget == target else { throw Refusal.contextChanged }
        guard Self.validText(text) else { throw Refusal.invalidText }
        let revision = self.revision
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        let reply = try await runner(Input(profileID: profileID, text: text))
        guard !Task.isCancelled, self.revision == revision,
              boundProfile(profileID) == profile, currentRoom() == target else { throw Refusal.contextChanged }
        guard Self.validText(reply) else { throw Refusal.invalidText }
        let publication = try AgentReplyPublication(profile: profile, reply: reply)
        let preview = Preview(id: UUID(), profileID: profileID,
                              profileLabel: "\(profile.displayName) · Codex · 本机假接线",
                              target: target, publication: publication)
        pending = (profile, preview)
        return preview
    }

    /// Called only after explicit review of the returned immutable preview.
    func confirm(previewID: UUID) async -> AgentRoomReplyOutcome {
        guard !busy, let item = pending, item.preview.id == previewID else {
            return .notSent("没有可确认的本机回复。")
        }
        pending = nil
        guard !Task.isCancelled, boundProfile(item.profile.id) == item.profile,
              currentRoom() == item.preview.target else {
            return .notSent("配置或房间已变化，未发布。")
        }
        busy = true
        defer { busy = false }
        return await publish(item.preview.publication, item.preview.target)
    }

    func cancel() {
        revision = UUID()
        pending = nil
    }

    private static func validText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 4096
            && !text.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) && $0.value != 10 && $0.value != 9
            }
    }
}

extension AppState {
    func makeCodexRoomTextRoute(model: AgentManagementModel,
                                fixtureRunner: AgentCodexRoomTextRoute.FixtureRunner? = nil) -> AgentCodexRoomTextRoute? {
        guard let fixtureRunner else { return nil }
        return AgentCodexRoomTextRoute(
            profileForID: { [weak model] id in model?.profiles.first { $0.id == id } },
            currentRoom: { [weak self] in self?.agentReplyTarget() },
            runner: fixtureRunner,
            publish: { [weak self] publication, target in
                guard let self else { return .notSent("房间已关闭。") }
                return await self.publishAgentReply(publication, to: target)
            })
    }
}
#endif
