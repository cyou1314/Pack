#if DEBUG
import Foundation
import XCTest
import PackCore
@testable import PackApp

@MainActor
private final class CodexMentionFixture {
    let profile: AgentProfile
    let state = AppState()
    var room: AgentRoomReplyTarget
    var inputs: [AgentCodexRoomTextRoute.Input] = []
    var published: [AgentRoomReplyTarget] = []
    var switchRoomDuringFixedReply = false
    var failPreparation = false
    var publishResult: AgentRoomReplyOutcome = .published(1)

    init(defaults: UserDefaults) {
        let id = UUID()
        profile = AgentProfile(id: id, providerID: "codex", displayName: "合成 Codex",
            mode: .nativeAccount, credentialReference: .forProfile(id: id, mode: .nativeAccount),
            contextBoundary: .providerAccount, memoryBoundary: .providerManaged, enabledCapabilities: [])
        room = AgentRoomReplyTarget(roomID: 7, room: "pack-main", hubURL: PackTrialLaunch.hubURL,
                                   clientGeneration: 1, roomGeneration: 1)
        state.loadWorkspaceDrafts(from: PackPreferences(launch: .regular, store: defaults))
    }

    private enum FixtureFailure: Error { case noReply }

    func install() -> AgentCodexMentionDispatch {
        let route = AgentCodexRoomTextRoute(
            profileForID: { [weak self] id in
                guard let self, self.profile.id == id else { return nil }
                return profile
            }, currentRoom: { [weak self] in self?.room },
            runner: { [weak self] input in
                guard let self else { throw CancellationError() }
                inputs.append(input)
                if failPreparation { throw FixtureFailure.noReply }
                if switchRoomDuringFixedReply {
                    state.currentRoom = "another-fixture-room"
                }
                return "合成回复"
            }, publish: { [weak self] _, target in
                guard let self else { return .notSent("Fixture gone.") }
                published.append(target)
                return publishResult
            })
        let dispatch = AgentCodexMentionDispatch(profileID: profile.id, route: route)
        state.codexMentionDispatch = dispatch
        return dispatch
    }
}

final class AgentCodexMentionDispatchTests: XCTestCase {
    @MainActor
    private func fixture() throws -> CodexMentionFixture {
        let name = "pack-codex-mention-fixture-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        return CodexMentionFixture(defaults: defaults)
    }

    func testOnlyLeadingExplicitRecipientIsReserved() {
        XCTAssertEqual(AgentCodexMention.text(in: "  @CoDeX  你好 "), "你好")
        XCTAssertEqual(AgentCodexMention.text(in: "@codex"), "")
        XCTAssertNil(AgentCodexMention.text(in: "@codex-other 你好"))
        XCTAssertNil(AgentCodexMention.text(in: "普通消息里的 @codex"))
        XCTAssertNil(AgentCodexMention.text(in: "text@codex"))
    }

    @MainActor
    func testDefaultOffSendRetainsReservedDraftWithoutFallback() throws {
        let f = try fixture()
        f.state.draftMessage = "@codex 私有合成指令"
        f.state.sendDraft()
        XCTAssertNil(f.state.codexMentionDispatch)
        XCTAssertEqual(f.state.draftMessage, "@codex 私有合成指令")
        XCTAssertEqual(f.state.lastActionNote, "Codex 本机入口未启用。草稿已保留。")
    }

    @MainActor
    func testSendDraftDispatchesOnceAndPublishesOnlyAfterReview() async throws {
        let f = try fixture()
        let dispatch = f.install()
        f.state.draftMessage = "@codex 你好"
        f.state.sendDraft()
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        let preview = try XCTUnwrap(f.state.codexMentionReview)
        XCTAssertEqual(preview, dispatch.preview)
        XCTAssertEqual(preview.profileID, f.profile.id)
        XCTAssertEqual(preview.target, f.room)
        XCTAssertEqual(f.state.codexMentionPreparation, .ready)
        XCTAssertEqual(f.inputs, [.init(profileID: f.profile.id, text: "你好")])
        XCTAssertTrue(f.published.isEmpty)
        f.state.draftMessage = "后来编辑的普通草稿"
        XCTAssertTrue(f.state.canConfirmCodexMentionReview(preview.id))
        let sent = await f.state.confirmCodexMentionReview(preview.id)
        XCTAssertEqual(sent, .published(1))
        XCTAssertEqual(f.state.draftMessage, "后来编辑的普通草稿")
        XCTAssertEqual(f.state.codexMentionReview?.id, preview.id, "Keep the sheet available to show the receipt.")
        let repeated = await f.state.confirmCodexMentionReview(preview.id)
        guard case .notSent = repeated else { return XCTFail("Approval must be consumed.") }
        XCTAssertEqual(f.published, [f.room])
        f.state.dismissCodexMentionReview(preview.id)
        XCTAssertNil(f.state.codexMentionReview)
    }

    @MainActor
    func testRoomSwitchWhileReplyPendingDropsLateReply() async throws {
        let f = try fixture()
        let dispatch = f.install()
        f.switchRoomDuringFixedReply = true
        f.state.draftMessage = "@codex 你好"
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        XCTAssertEqual(f.inputs.count, 1)
        XCTAssertNil(dispatch.preview)
        XCTAssertEqual(dispatch.preparation, .cancelled)
        XCTAssertEqual(f.state.codexMentionPreparation, .cancelled)
        XCTAssertEqual(f.state.roomDrafts["pack-main"], "@codex 你好")
        XCTAssertTrue(f.published.isEmpty)
    }

    @MainActor
    func testPreparationFailureIsObservableWithoutLosingDraft() async throws {
        let f = try fixture()
        let dispatch = f.install()
        f.failPreparation = true
        f.state.draftMessage = "@codex 保留失败草稿"
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        XCTAssertEqual(f.state.codexMentionPreparation, .notPrepared)
        XCTAssertEqual(f.state.lastActionNote, "本机 Codex 回复未准备完成。草稿已保留。")
        XCTAssertEqual(f.state.draftMessage, "@codex 保留失败草稿")
        XCTAssertNil(dispatch.preview)
        XCTAssertTrue(f.published.isEmpty)
    }

    @MainActor
    func testDisablingCancelsPreparedReplyAndPreservesDraft() async throws {
        let f = try fixture()
        let dispatch = f.install()
        f.state.draftMessage = "@codex 保留取消草稿"
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        let preview = try XCTUnwrap(dispatch.preview)
        f.state.codexMentionDispatch = nil
        XCTAssertEqual(f.state.codexMentionPreparation, .cancelled)
        XCTAssertEqual(f.state.draftMessage, "@codex 保留取消草稿")
        let rejected = await dispatch.confirm(previewID: preview.id)
        guard case .notSent = rejected else { return XCTFail("Disabled reply was accepted.") }
        XCTAssertTrue(f.published.isEmpty)
    }

    @MainActor
    func testPersistedArchiveFenceStopsMentionBeforeDispatch() async throws {
        let f = try fixture()
        let dispatch = f.install()
        let name = "pack-codex-archive-fixture-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let prefs = PackPreferences(launch: .trial(.init(workspace: directory, id: name)), store: defaults)
        prefs.set(["archived"], forKey: "chat.requestedArchiveRooms")
        prefs.set("archived", forKey: "workspace.currentRoom")
        prefs.set(["archived": "@codex 保留归档草稿"], forKey: "pack.roomDrafts")
        f.state.loadWorkspaceDrafts(from: prefs)
        f.room = AgentRoomReplyTarget(roomID: 8, room: "archived", hubURL: PackTrialLaunch.hubURL,
                                     clientGeneration: 1, roomGeneration: 2)
        XCTAssertTrue(f.state.composerArchiveFenced)
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        XCTAssertTrue(f.inputs.isEmpty)
        XCTAssertEqual(f.state.draftMessage, "@codex 保留归档草稿")
    }
    @MainActor
    func testSheetKeepsDifferentOutcomesAndNeverRetries() async throws {
        let f = try fixture()
        let dispatch = f.install()
        let outcomes: [AgentRoomReplyOutcome] = [.notSent("明确未发送"), .uncertain]
        for outcome in outcomes {
            f.publishResult = outcome
            f.state.draftMessage = "@codex 审阅合成结果"
            f.state.sendDraft()
            await dispatch.waitForPreparation()
            let item = try XCTUnwrap(f.state.codexMentionReview)
            let result = await f.state.confirmCodexMentionReview(item.id)
            XCTAssertEqual(result, outcome)
            XCTAssertEqual(f.state.codexMentionReview?.id, item.id)
            let attemptCount = f.published.count
            let repeated = await f.state.confirmCodexMentionReview(item.id)
            guard case .notSent = repeated else { return XCTFail("Review was reusable.") }
            XCTAssertEqual(f.published.count, attemptCount)
            f.state.dismissCodexMentionReview(item.id)
            XCTAssertNil(f.state.codexMentionReview)
        }
        XCTAssertEqual(f.published, [f.room, f.room])
    }

    @MainActor
    func testDismissalOfOlderSheetDoesNotCancelCurrentReview() async throws {
        let f = try fixture()
        let dispatch = f.install()
        f.state.draftMessage = "@codex 取消第一条"
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        let first = try XCTUnwrap(f.state.codexMentionReview)
        f.state.dismissCodexMentionReview(first.id)
        XCTAssertNil(f.state.codexMentionReview)
        f.state.draftMessage = "@codex 查看第二条"
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        let second = try XCTUnwrap(f.state.codexMentionReview)
        f.state.dismissCodexMentionReview(first.id)
        XCTAssertEqual(f.state.codexMentionReview?.id, second.id)
        let stale = await f.state.confirmCodexMentionReview(first.id)
        guard case .notSent = stale else { return XCTFail("Old review was accepted.") }
        XCTAssertTrue(f.published.isEmpty)
        f.state.dismissCodexMentionReview(second.id)
        XCTAssertEqual(f.state.draftMessage, "@codex 查看第二条")
    }

    @MainActor
    func testReadySheetCannotPublishAfterChangingRooms() async throws {
        let f = try fixture()
        let dispatch = f.install()
        f.state.draftMessage = "@codex 留在原群"
        f.state.sendDraft()
        await dispatch.waitForPreparation()
        let review = try XCTUnwrap(f.state.codexMentionReview)
        f.state.currentRoom = "other-fixture-room"
        XCTAssertNil(f.state.codexMentionReview)
        XCTAssertFalse(f.state.canConfirmCodexMentionReview(review.id))
        let result = await f.state.confirmCodexMentionReview(review.id)
        guard case .notSent = result else { return XCTFail("Previous room review was accepted.") }
        XCTAssertTrue(f.published.isEmpty)
        XCTAssertEqual(f.state.roomDrafts["pack-main"], "@codex 留在原群")
    }

    @MainActor
    func testLaunchFlagCannotEnableSimulationOutsideTrial() throws {
        let f = try fixture()
        f.state.enableCodexMentionSimulationIfRequested(arguments: ["--pack-debug-codex-fixture"])
        XCTAssertNil(f.state.codexMentionDispatch)
    }

    func testFixtureOptInRequiresLaunchedSessionLoopbackAndPrivateMarker() throws {
        let scope = AgentCodexMentionSimulationScope.self
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = parent.appendingPathComponent(scope.directoryName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        let session = PackTrialLaunch.Session(workspace: directory, id: "fixture-session")
        let other = PackTrialLaunch.Session(workspace: directory, id: "other-session")
        let marker = directory.appendingPathComponent(scope.markerName)
        let flags = [scope.flag]
        func allows(_ args: [String]? = nil, launch: PackTrialLaunch? = nil,
                    active: PackTrialLaunch.Session? = nil, url: String = PackTrialLaunch.hubURL) -> Bool {
            scope.permits(arguments: args ?? flags, launch: launch ?? .trial(session),
                          active: active ?? session, hubURL: url)
        }

        XCTAssertFalse(allows())
        XCTAssertTrue(FileManager.default.createFile(atPath: marker.path, contents: scope.markerBytes,
                                                     attributes: [.posixPermissions: 0o600]))
        XCTAssertTrue(allows())
        XCTAssertFalse(allows([]))
        XCTAssertFalse(allows(flags + flags))
        XCTAssertFalse(allows(launch: .regular))
        XCTAssertFalse(allows(launch: .blocked))
        XCTAssertFalse(allows(active: other))
        XCTAssertFalse(allows(url: "https://fixture.invalid/mcp"))
        XCTAssertFalse(scope.permits(arguments: flags, launch: .trial(session), active: session, hubURL: nil))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: marker.path)
        XCTAssertFalse(allows())
        try FileManager.default.removeItem(at: marker)
        let otherMarker = directory.appendingPathComponent("other-marker")
        XCTAssertTrue(FileManager.default.createFile(atPath: otherMarker.path, contents: scope.markerBytes,
                                                     attributes: [.posixPermissions: 0o600]))
        try FileManager.default.createSymbolicLink(at: marker, withDestinationURL: otherMarker)
        XCTAssertFalse(allows())
    }
}
#else
import Foundation
import XCTest
@testable import PackApp

final class AgentCodexMentionReleaseTests: XCTestCase {
    @MainActor
    func testLeadingCodexMentionReachesOrdinarySendGateInRelease() throws {
        let name = "pack-codex-release-fixture-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        let state = AppState()
        state.loadWorkspaceDrafts(from: PackPreferences(launch: .regular, store: defaults))
        state.draftMessage = "@codex 普通合成群消息"
        // No owner client, so a successful routing assertion makes no request.
        state.sendDraft()
        XCTAssertEqual(state.lastActionNote, "操作失败：缺少 owner 凭证")
        XCTAssertEqual(state.draftMessage, "@codex 普通合成群消息")
    }
}
#endif
