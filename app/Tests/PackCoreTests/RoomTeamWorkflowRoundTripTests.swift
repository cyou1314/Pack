import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

/// Real Swift MCP transport and real SQLite-backed Hub; all actors are fixture
/// tokens. No runner, browser, model credentials, endpoint or billable work.
final class RoomTeamWorkflowRoundTripTests: XCTestCase {
    private static let hubFixture = """
    import os
    import socket
    import sys
    from pathlib import Path
    import uvicorn

    sys.path.insert(0, sys.argv[1])
    import hub
    if sys.argv[2] == "legacy":
        # Simulate an older Hub across the read/write boundary. Leave the old
        # writer and the read endpoint present; omit only the versioned writer.
        import fastmcp
        original_tool = fastmcp.FastMCP.tool
        def legacy_tool(self, fn, *args, **kwargs):
            if getattr(fn, "__name__", None) == "room_team_launch_v1":
                return fn
            return original_tool(self, fn, *args, **kwargs)
        fastmcp.FastMCP.tool = legacy_tool
    hub.BASE = os.getcwd()
    hub.DB_PATH = os.path.join(hub.BASE, "pack.db")
    hub.ATTACH_DIR = os.path.join(hub.BASE, "attachments")
    hub.init()

    class FixtureServer(uvicorn.Server):
        async def startup(self, sockets=None):
            await super().startup(sockets=sockets)
            if self.started:
                ready = Path("ready.tmp")
                ready.write_text(str(sockets[0].getsockname()[1]), encoding="utf-8")
                ready.replace("ready")

    with socket.socket() as listener:
        # Match the production loopback allowlist. Never connect if our own
        # fixture cannot bind it first. REUSEADDR handles TIME_WAIT on restart.
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 8794))
        listener.listen(socket.SOMAXCONN)
        app = hub.build_server().http_app(path="/mcp", transport="streamable-http")
        FixtureServer(uvicorn.Config(app, log_level="warning",
                      timeout_graceful_shutdown=2)).run(sockets=[listener])
    """

    private func start(_ directory: URL, legacy: Bool = false) throws -> Process {
        let hubSource = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("hub")
        let ready = directory.appendingPathComponent("ready")
        if FileManager.default.fileExists(atPath: ready.path) { try FileManager.default.removeItem(at: ready) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-c", Self.hubFixture, hubSource.path, legacy ? "legacy" : "v1"]
        process.currentDirectoryURL = directory
        process.environment = [
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
            "HOME": directory.path,
            "PYTHONDONTWRITEBYTECODE": "1"
        ]
        try process.run()
        return process
    }

    private func stop(_ process: Process) {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }

    private func endpoint(_ directory: URL, process: Process) async throws -> String {
        let ready = directory.appendingPathComponent("ready")
        for _ in 0..<150 {
            if let text = try? String(contentsOf: ready, encoding: .utf8),
               let port = Int(text), port == 8794 {
                return "http://127.0.0.1:\(port)/mcp"
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw HubError.badResponse("Temporary team Hub did not start; verify Python Hub dependencies")
    }

    private func rejected(_ reason: String, _ action: () async throws -> [String: Any],
                          file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            _ = try await action()
            XCTFail("MCP unexpectedly accepted \(reason)", file: file, line: line)
        } catch HubError.toolError(let detail) {
            XCTAssertTrue(detail.contains(reason), detail, file: file, line: line)
        }
    }

    private func claim(_ client: HubClient, _ taskID: Int) async throws -> String {
        let response = try await client.roomWorkerCall("task_claim", ["task_id": taskID])
        return try XCTUnwrap(response["claim_token"] as? String)
    }

    private func context(_ client: HubClient, _ taskID: Int, _ token: String) async throws -> [String: Any] {
        try await client.roomWorkerCall("task_team_context", ["task_id": taskID, "claim_token": token])
    }

    private func complete(_ client: HubClient, _ taskID: Int, _ token: String,
                          _ result: String) async throws -> [String: Any] {
        try await client.roomWorkerCall("task_complete",
            ["task_id": taskID, "claim_token": token, "result": result])
    }

    func testFrozenReviewWarnsOnExcerptsAndMissingLegacyComparison() throws {
        let item: [String: Any] = ["status": "review", "handoff_awaiting": false, "dispatch": "result_recorded",
                                  "review_total": 0, "review_ready": 0, "child": "none"]
        var review = item
        review["review_total"] = 2
        review["review_ready"] = 2
        let rows: [[String: Any]] = [
            ["task_id": 11, "progress": item, "frozen_text": "excerpt_only"],
            ["task_id": 12, "progress": item], // A legacy Hub did not compare text.
            ["task_id": 13, "progress": review]
        ]
        let json = try JSONSerialization.data(withJSONObject: [
            "version": 1, "room_id": 8, "task_id": 13, "progress": review, "batch": rows
        ] as [String: Any])
        let observed = try JSONDecoder().decode(RoomTeamProgress.self, from: json)
        let warning = try XCTUnwrap(observed.reviewWarning)
        XCTAssertTrue(warning.contains("#11 复核材料仅有节选，全文未比对"))
        XCTAssertTrue(warning.contains("#12 无法比对复核时的文字"))
        XCTAssertTrue(observed.deliveryText?.contains(warning) == true)
        var partial = rows
        review["review_ready"] = 1
        partial[2]["progress"] = review
        let incomplete = try JSONSerialization.data(withJSONObject: [
            "version": 1, "room_id": 8, "task_id": 13, "progress": review, "batch": partial
        ] as [String: Any])
        XCTAssertEqual(try JSONDecoder().decode(RoomTeamProgress.self, from: incomplete).reviewWarning,
                       "复核材料记录不完整，无法比对本批交稿。")
    }

    func testLiveHubDraftCheckpointsHandoffAndImmutableReview() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GITHUB_ACTIONS"] == "true" || environment["PACK_TEST_COLLABORATION_E2E"] == "1" else {
            throw XCTSkip("Requires isolated Hub dependencies; set PACK_TEST_COLLABORATION_E2E=1")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "PackRoomTeamWorkflow-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try start(root)
        defer { stop(first) }
        var url = try await endpoint(root, process: first)
        let dispatcherToken = try String(contentsOf: root.appendingPathComponent(".dispatcher_token"),
                                         encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var tokens = ["dispatcher": dispatcherToken]
        func client(_ name: String) throws -> HubClient {
            let token = try XCTUnwrap(tokens[name])
            return HubClient(cfg: .init(hubUrl: url, token: token,
                                         ownerToken: name == "owner" ? token : nil))
        }
        let names = ["script", "continuity", "format", "checker", "standby", "child", "review-spare"]
        let dispatcher = try client("dispatcher")
        for name in ["owner", "outsider"] + names {
            let registered = try await dispatcher.roomWorkerCall("member_register",
                ["name": name, "provider": name == "owner" ? "" : "fixture"])
            tokens[name] = try XCTUnwrap(registered["token"] as? String)
        }
        let owner = try client("owner")
        let roomName = "dialogue-verify"
        let room = try await owner.roomWorkerCall("room_team_create",
            ["name": roomName, "member_names": names, "operation_id": UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")])
        let roomID = try XCTUnwrap(room["room_id"] as? Int)
        let roster = try await owner.roomTeamRoster(room: roomName)
        XCTAssertTrue(roster.scoped)
        XCTAssertEqual(Set(roster.members.map(\.name)), Set(names))
        XCTAssertFalse(roster.members.contains(where: \.localAPI))

        let goal = "检查台词原文、镜头连续性与交付格式"
        let plan = try XCTUnwrap(RoomTeamPlan(goal: goal, memberCount: roster.members.count))
        let drafts = plan.tasks.map { PackRoomWorkItem(work: $0) }
        XCTAssertFalse(plan.reviewChosen(brief: goal, lanes: drafts, reviewer: "checker"))
        let assigned = zip(Array(names.prefix(3)), drafts).map { name, item in
            PackRoomWorkItem(member: name, work: item.work, backups: name == "script" ? ["standby"] : [])
        }
        XCTAssertTrue(plan.reviewChosen(brief: goal, lanes: assigned, reviewer: "checker"))
        let dispatch = RoomTeamDispatch(roomID: roomID, title: "台词工作验收", brief: goal,
            work: assigned, reviewer: .init(member: "checker", work: "核对交稿，列出待本人确认事项。", backups: ["review-spare"]),
            delegate: true, operation: UUID())
        let args = dispatch.arguments
        XCTAssertNil(args["api_members"])
        XCTAssertNil(args["resume"])
        let outsider = try client("outsider")
        try await rejected("room owner or dispatcher") {
            try await outsider.roomWorkerCall("room_team_launch", args)
        }
        let localDir = root.appendingPathComponent("Trial", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let localSession = PackTrialLaunch.Session(workspace: localDir, id: "test-only-room-team")
        let local = RoomTeamDispatchRecovery(session: localSession)
        let launchHold = try await local.reserve(client: owner, roomID: roomID, operationID: dispatch.operation) { true }
        let launchMarker = try local.markAttempt(launchHold)
        let launched = try await RoomTeamDispatchRecovery.dispatch(client: owner, pending: launchMarker, arguments: args)
        let ids = try dispatch.taskIDs(launched)
        let unproven = try await RoomTeamProgress.read(owner, room: roomID, task: ids[0])
        XCTAssertNil(unproven.deliveryText, "No local proof means one-task view, not undelivered")
        try local.finish(launchMarker, taskIDs: ids)
        let batchProof = try XCTUnwrap(local.proof(roomID: roomID, taskID: ids[0]))
        XCTAssertEqual(batchProof.taskIDs, ids)
        let unclaimed = try await RoomTeamProgress.read(owner, room: roomID, task: ids[0], proof: batchProof)
        XCTAssertEqual(unclaimed.progress?.dispatch, .notClaimed)
        XCTAssertEqual(unclaimed.progress?.assignee, "script")
        XCTAssertEqual(unclaimed.batch?.map(\.taskID), ids, "Original launch membership and order")
        XCTAssertTrue(unclaimed.deliveryText?.contains("分工 3 项 · 0 项已验收 · 0 项已交稿") == true)
        XCTAssertTrue(unclaimed.deliveryText?.contains("另设复核 #\(ids[3])：等待另设复核所需材料") == true)
        XCTAssertNil(unclaimed.progress?.checkpointRevision)
        let unopened = try await RoomTeamProgress.read(owner, room: roomID, task: ids[3], proof: batchProof)
        XCTAssertEqual(unopened.progress?.reviewTotal, 3)
        XCTAssertEqual(unopened.progress?.reviewReady, 0)
        XCTAssertNil(unopened.reviewWarning)
        try await rejected("room owner or dispatcher") {
            try await outsider.roomWorkerCall("room_team_progress", ["room_id": roomID, "task_id": ids[0]])
        }
        let replay = try await owner.call(name: "room_team_launch", args: args)
        XCTAssertEqual(try dispatch.taskIDs(replay), ids)
        XCTAssertEqual(replay["replayed"] as? Bool, true)
        XCTAssertThrowsError(try dispatch.taskIDs(["room_id": roomID, "task_ids": [1, 1, 1, 1]]))
        XCTAssertThrowsError(try dispatch.taskIDs(["room_id": roomID + 1, "task_ids": ids]))
        var changedArgs = args
        changedArgs["brief"] = goal + "；改变已授权的目标"
        try await rejected("different request") { try await owner.call(name: "room_team_launch", args: changedArgs) }
        let reviewID = ids[3]
        let checker = try client("checker")
        try await rejected("review awaits") {
            try await checker.roomWorkerCall("task_claim", ["task_id": reviewID])
        }
        let board = try await owner.roomWorkerCall("task_list", ["room": roomName])
        let rows = try XCTUnwrap(board["tasks"] as? [[String: Any]])
        XCTAssertEqual(Set(rows.compactMap { $0["id"] as? Int }), Set(ids))

        let script = try client("script")
        let scriptID = ids[0]
        let lease = try await claim(script, scriptID)
        let initial = try await context(script, scriptID, lease)
        XCTAssertEqual(initial["may_delegate"] as? Bool, true)
        let childCandidates = try XCTUnwrap(initial["allowed_team"] as? [String])
        XCTAssertTrue(childCandidates.contains("child"))
        XCTAssertFalse(childCandidates.contains("checker"))
        XCTAssertFalse(childCandidates.contains("review-spare"))
        // Normal assignment validation also applies to operator-initiated handoffs.
        try await rejected("work and review assignments must remain separate") {
            try await dispatcher.roomWorkerCall("task_transfer", [
                "task_id": scriptID, "claim_token": "", "to_member": "checker", "reason": "fixture assignment"
            ])
        }
        let text = "第 1 镜原文已核对；等待第二位只核对第 2 镜。"
        let save: [String: Any] = ["task_id": scriptID, "claim_token": lease, "expected_revision": 0, "body": text]
        let saved = try await script.roomWorkerCall("task_team_checkpoint", save)
        let repeated = try await script.roomWorkerCall("task_team_checkpoint", save)
        XCTAssertEqual(saved["revision"] as? Int, 1)
        XCTAssertEqual(repeated["revision"] as? Int, 1)
        let pendingProgress = try await RoomTeamProgress.read(owner, room: roomID, task: scriptID, proof: batchProof)
        XCTAssertEqual(pendingProgress.progress?.dispatch, .uncertain)
        XCTAssertEqual(pendingProgress.progress?.checkpointRevision, 1)
        XCTAssertTrue(pendingProgress.progress?.dispatchNote.contains("不要重新派发") == true)
        let progressPayload = try await owner.roomWorkerCall("room_team_progress", ["room_id": roomID, "task_id": scriptID,
            "expected_hub_id": batchProof.scope.hubID, "expected_actor_id": batchProof.scope.actorID,
            "expected_operation_id": batchProof.operationKey])
        let visible = try XCTUnwrap(progressPayload["progress"] as? [String: Any])
        XCTAssertEqual(Set(visible.keys), ["status", "assignee", "handoff_awaiting", "checkpoint_revision",
                                         "dispatch", "review_total", "review_ready", "child"])
        XCTAssertFalse(visible.values.contains { ($0 as? String)?.contains(text) == true })
        let batchRows = try XCTUnwrap(progressPayload["batch"] as? [[String: Any]])
        XCTAssertEqual(batchRows.compactMap { $0["task_id"] as? Int }, ids)
        for row in batchRows {
            XCTAssertEqual(Set(row.keys), ["task_id", "progress"])
            let state = try XCTUnwrap(row["progress"] as? [String: Any])
            XCTAssertEqual(Set(state.keys), Set(visible.keys).subtracting(["assignee"]))
        }
        XCTAssertTrue(pendingProgress.deliveryText?.contains("不要重新派发") == true)
        var stale = save
        stale["body"] = "不得覆盖已经确认的检查点"
        try await rejected("revision changed") { try await script.roomWorkerCall("task_team_checkpoint", stale) }

        let childName = "dialogue-evidence"
        let childArgs: [String: Any] = ["task_id": scriptID, "claim_token": lease, "name": childName,
            "title": "核对第二镜", "brief": "仅比较给定两句台词", "operation_id": String(repeating: "b", count: 32),
            "lanes": [PackRoomWorkItem(member: "child", work: "核对标点并返回逐字差异").arguments]]
        var conflictingAssignment = childArgs
        conflictingAssignment["lanes"] = [PackRoomWorkItem(member: "review-spare", work: "Fixture review seat").arguments]
        try await rejected("work and review assignments must remain separate") {
            try await script.roomWorkerCall("task_team_child_create", conflictingAssignment)
        }
        let childReceipt = try await script.roomWorkerCall("task_team_child_create", childArgs)
        let childRoomID = try XCTUnwrap(childReceipt["room_id"] as? Int)
        let childTaskID = try XCTUnwrap((childReceipt["task_ids"] as? [Int])?.first)
        let awaitingChild = try await RoomTeamProgress.read(owner, room: roomID, task: scriptID, proof: batchProof)
        XCTAssertEqual(awaitingChild.progress?.child, .waiting)
        try await rejected("not in the selected room") {
            try await owner.roomWorkerCall("room_team_progress", ["room_id": childRoomID, "task_id": scriptID])
        }
        let duplicateChild = try await script.roomWorkerCall("task_team_child_create", childArgs)
        XCTAssertEqual(duplicateChild["room_id"] as? Int, childRoomID)
        XCTAssertEqual(duplicateChild["task_ids"] as? [Int], [childTaskID])
        var extra = childArgs
        extra["operation_id"] = String(repeating: "c", count: 32)
        extra["name"] = "other-child"
        try await rejected("no remaining child-room") {
            try await script.roomWorkerCall("task_team_child_create", extra)
        }

        for (name, id) in zip(["continuity", "format"], ids.dropFirst().prefix(2)) {
            let worker = try client(name)
            let token = try await claim(worker, id)
            _ = try await worker.roomWorkerCall("run_start", ["task_id": id, "claim_token": token])
            let observed = try await RoomTeamProgress.read(owner, room: roomID, task: id, proof: batchProof)
            XCTAssertEqual(observed.progress?.dispatch, .executionRecorded)
            XCTAssertTrue(observed.progress?.dispatchNote.contains("不要重新派发") == true)
            _ = try await complete(worker, id, token, name + " v1 evidence")
        }
        try await rejected("wait for the child") {
            try await self.complete(script, scriptID, lease, "EARLY RESULT MUST NOT OPEN REVIEW")
        }
        try await rejected("review awaits") {
            try await checker.roomWorkerCall("task_claim", ["task_id": reviewID])
        }

        // Explicitly verified pre-send only. Neither fixture queues nor Hub
        // can call a real model; no execution run was started by this test.
        let standby = try client("standby")
        _ = try await standby.roomWorkerCall("heartbeat", [:])
        _ = try await dispatcher.roomWorkerCall("member_quota_set", ["member_name": "standby", "week_used_pct": 5])
        try await rejected("fresh, exhausted") {
            try await script.roomWorkerCall("task_block", ["task_id": scriptID, "claim_token": lease,
                "reason": "fake quota", "fail_class": "quota", "verified_not_sent": true])
        }
        _ = try await dispatcher.roomWorkerCall("member_quota_set", ["member_name": "script", "week_used_pct": 100])
        let blocked = try await script.roomWorkerCall("task_block", ["task_id": scriptID, "claim_token": lease,
            "reason": "fake quota", "fail_class": "quota", "verified_not_sent": true])
        XCTAssertEqual(blocked["relayed_to"] as? String, "standby")
        let handoff = try await RoomTeamProgress.read(owner, room: roomID, task: scriptID, proof: batchProof)
        XCTAssertEqual(handoff.progress?.handoffAwaiting, true)
        XCTAssertEqual(handoff.progress?.stage, "等待领取接力；子群尚未回传")
        XCTAssertEqual(handoff.progress?.assignee, "standby")
        XCTAssertEqual(handoff.progress?.dispatch, .uncertain)
        XCTAssertEqual(handoff.batch?.map { $0.progress.dispatch }, [.uncertain, .resultRecorded, .resultRecorded, .uncertain])
        XCTAssertTrue(handoff.deliveryText?.contains("分工 #\(scriptID)：等待领取接力；子群尚未回传") == true)
        // Model a lost launch receipt using the same reservation helper and
        // pinned request form as AppState. No result from this send clears it.
        let lost = RoomTeamDispatch(roomID: roomID, title: "Lost-receipt fixture", brief: "Local fixture only",
            work: [.init(member: "checker", work: "Unrelated batch, fixture only")], reviewer: nil,
            delegate: false, operation: UUID())
        let notCalled = try await local.reserve(client: owner, roomID: roomID, operationID: UUID()) { true }
        XCTAssertEqual(notCalled.stage, .prepared)
        XCTAssertThrowsError(try notCalled.dispatchArguments(lost.arguments))
        try local.cancelPrepared(notCalled)
        XCTAssertThrowsError(try local.markAttempt(notCalled))
        XCTAssertNil(try local.pending())

        let held = try await local.reserve(client: owner, roomID: roomID, operationID: lost.operation) { true }
        XCTAssertThrowsError(try local.hold(held))
        let attempted = try local.markAttempt(held)
        XCTAssertThrowsError(try local.cancelPrepared(held))
        XCTAssertThrowsError(try local.cancelPrepared(attempted))
        _ = try await RoomTeamDispatchRecovery.dispatch(client: owner, pending: attempted, arguments: lost.arguments)
        XCTAssertEqual(try local.pending(), attempted)
        let markerData = try Data(contentsOf: localDir.appendingPathComponent("Agents/.room-team-pending-v1"))
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: markerData) as? [String: Any])
        XCTAssertEqual(Set(file.keys), ["version", "operationID", "scope", "stage"])
        let fileScope = try XCTUnwrap(file["scope"] as? [String: Any])
        XCTAssertEqual(Set(fileScope.keys), ["hubID", "actorID", "roomID"])
        try await rejected("not the current holder") {
            try await script.roomWorkerCall("task_team_checkpoint", save)
        }
        stop(first)
        // Offline, the opaque pending marker is readable even with no Hub.
        let relaunchedLocal = RoomTeamDispatchRecovery(session: localSession)
        XCTAssertEqual(try relaunchedLocal.pending(), attempted)
        do {
            _ = try await relaunchedLocal.reserve(client: owner, roomID: roomID, operationID: UUID()) { true }
            XCTFail("A pending original dispatch must block even an offline attempt")
        } catch RoomTeamDispatchRecovery.Problem.unresolved { }
        let restarted = try start(root)
        defer { stop(restarted) }
        url = try await endpoint(root, process: restarted)
        let replacement = try client("standby")
        let currentOwner = try client("owner")
        let originalReceipt = try await RoomTeamDispatchRecovery.lookup(client: currentOwner, roomID: roomID,
            operationID: lost.operation, pin: attempted)
        XCTAssertEqual(originalReceipt.taskIDs.count, 1)
        let again = try await RoomTeamDispatchRecovery.lookup(client: currentOwner, roomID: roomID,
            operationID: lost.operation, pin: attempted)
        XCTAssertEqual(again.taskIDs, originalReceipt.taskIDs)
        let recoveredBoard = try await currentOwner.roomWorkerCall("task_list", ["room": roomName])
        let recoveredRows = try XCTUnwrap(recoveredBoard["tasks"] as? [[String: Any]])
        let onlyOriginal = recoveredRows.filter { ($0["title"] as? String)?.hasPrefix("Lost-receipt fixture") == true }
        XCTAssertEqual(onlyOriginal.compactMap { $0["id"] as? Int }, originalReceipt.taskIDs)
        XCTAssertEqual(try relaunchedLocal.pending(), attempted, "Lookup is not permission to unlock")
        try relaunchedLocal.finish(attempted, taskIDs: originalReceipt.taskIDs) // Verified acknowledgment.
        XCTAssertNil(try relaunchedLocal.pending())
        XCTAssertEqual(try relaunchedLocal.proof(roomID: roomID, taskID: ids[0]), batchProof)
        let reopened = try await RoomTeamProgress.read(currentOwner, room: roomID, task: scriptID, proof: batchProof)
        XCTAssertEqual(reopened, handoff)
        let accepted = try await replacement.roomWorkerCall("task_accept_transfer", ["task_id": scriptID])
        let resumedToken = try XCTUnwrap(accepted["claim_token"] as? String)
        let restored = try await context(replacement, scriptID, resumedToken)
        let checkpoint = try XCTUnwrap(restored["checkpoint"] as? [String: Any])
        XCTAssertEqual(checkpoint["body"] as? String, text)
        XCTAssertEqual(checkpoint["revision"] as? Int, 1)
        XCTAssertEqual(restored["child_room_id"] as? Int, childRoomID)
        XCTAssertEqual(restored["may_delegate"] as? Bool, false)
        XCTAssertNil(restored["child_return_message_id"] as? Int)
        try await rejected("wait for the child") {
            try await self.complete(replacement, scriptID, resumedToken, "EARLY STANDBY")
        }

        let child = try client("child")
        let childToken = try await claim(child, childTaskID)
        _ = try await complete(child, childTaskID, childToken, "Child evidence: ¡No! differs from No.")
        try await rejected("not actively held") {
            try await self.complete(child, childTaskID, childToken, "Duplicate child result")
        }
        let resumedContext = try await context(replacement, scriptID, resumedToken)
        let returnID = try XCTUnwrap(resumedContext["child_return_message_id"] as? Int)
        let reports = try await replacement.roomWorkerCall("room_read_new", ["room": roomName])
        let messages = try XCTUnwrap(reports["messages"] as? [[String: Any]])
        let returns = messages.filter { ($0["body"] as? String)?.contains("Child evidence") == true }
        XCTAssertEqual(returns.compactMap { $0["id"] as? Int }, [returnID])
        let returned = try await RoomTeamProgress.read(currentOwner, room: roomID, task: scriptID, proof: batchProof)
        XCTAssertEqual(returned.progress?.child, .returned)
        XCTAssertEqual(returned.progress?.handoffAwaiting, false)

        let finalEvidence = "原文第 2 镜：¡No!；待核 No.；证据消息 #\(returnID)"
        _ = try await complete(replacement, scriptID, resumedToken, finalEvidence)
        let reviewer = try client("checker")
        let reviewerToken = try await claim(reviewer, reviewID)
        let scopeDispatcher = try client("dispatcher")
        try await rejected("work and review assignments must remain separate") {
            try await scopeDispatcher.roomWorkerCall("task_transfer", [
                "task_id": reviewID, "claim_token": "", "to_member": "child", "reason": "fixture assignment"
            ])
        }
        let reading = try await context(reviewer, reviewID, reviewerToken)
        let inputs = try XCTUnwrap(reading["review_inputs"] as? [[String: Any]])
        XCTAssertEqual(inputs.compactMap { $0["task_id"] as? Int }, Array(ids.prefix(3)))
        let expectedExcerpts = [finalEvidence, "continuity v1 evidence", "format v1 evidence"]
        XCTAssertEqual(inputs.compactMap { $0["excerpt"] as? String }, expectedExcerpts)
        let frozen = try await RoomTeamProgress.read(currentOwner, room: roomID, task: reviewID, proof: batchProof)
        XCTAssertEqual(frozen.progress?.reviewReady, 3)
        XCTAssertEqual(frozen.progress?.reviewTotal, 3)
        XCTAssertNil(frozen.reviewWarning)
        XCTAssertEqual(frozen.batch?.map(\.frozenText), [.sameText, .sameText, .sameText, nil])

        // The existing restart covers a pending handoff, before any child
        // returned. Restart again now, after the reviewer froze their input
        // but before any revision or final review. Use fresh client objects.
        let beforeFrozenRestart = try await currentOwner.roomWorkerCall("task_list", ["room": roomName])
        let beforeTaskIDs = try XCTUnwrap(beforeFrozenRestart["tasks"] as? [[String: Any]])
            .compactMap { $0["id"] as? Int }.sorted()
        stop(restarted)
        let frozenHub = try start(root)
        defer { stop(frozenHub) }
        url = try await endpoint(root, process: frozenHub)
        print("PASS second Hub restart: owned replacement reached readiness")
        let reopenedOwner = try client("owner")
        let reopenedReviewer = try client("checker")
        let reopenedReplacement = try client("standby")
        let frozenAfterRestart = try await RoomTeamProgress.read(reopenedOwner, room: roomID,
                                                                  task: reviewID, proof: batchProof)
        XCTAssertEqual(frozenAfterRestart, frozen)
        let childAfterRestart = try await RoomTeamProgress.read(reopenedOwner, room: roomID,
                                                                 task: scriptID, proof: batchProof)
        XCTAssertEqual(childAfterRestart.progress?.child, .returned)
        let frozenContext = try await context(reopenedReviewer, reviewID, reviewerToken)
        let exactInputs = try XCTUnwrap(frozenContext["review_inputs"] as? [[String: Any]])
        XCTAssertEqual(exactInputs.compactMap { $0["task_id"] as? Int }, Array(ids.prefix(3)))
        XCTAssertEqual(exactInputs.compactMap { $0["excerpt"] as? String }, expectedExcerpts)
        let restartProof = try XCTUnwrap(RoomTeamDispatchRecovery(session: localSession)
            .proof(roomID: roomID, taskID: scriptID))
        XCTAssertEqual(restartProof, batchProof)
        let originalBatch = try await RoomTeamDispatchRecovery.lookup(client: reopenedOwner, roomID: roomID,
            operationID: dispatch.operation, pin: launchMarker)
        XCTAssertEqual(originalBatch.taskIDs, ids)
        let afterFrozenRestart = try await reopenedOwner.roomWorkerCall("task_list", ["room": roomName])
        let afterTaskIDs = try XCTUnwrap(afterFrozenRestart["tasks"] as? [[String: Any]])
            .compactMap { $0["id"] as? Int }.sorted()
        XCTAssertEqual(afterTaskIDs, beforeTaskIDs, "Restart and lookup must not allocate or duplicate a dispatch")

        print("PASS frozen review checkpoint readback before later revision")
        // Do not rewrite the earlier review evidence if an earlier task is
        // sent back and delivers a newer result after this review has started.
        let newDispatcher = try client("dispatcher")
        _ = try await newDispatcher.roomWorkerCall("task_review", ["task_id": scriptID, "approve": false])
        let withdrawn = try await RoomTeamProgress.read(reopenedOwner, room: roomID, task: reviewID, proof: batchProof)
        XCTAssertEqual(withdrawn.reviewWarning, "分工 #\(scriptID) 当前未交稿，不能沿用旧复核。")
        _ = try await newDispatcher.roomWorkerCall("task_clear_backoff", ["task_id": scriptID])
        let revisionToken = try await claim(reopenedReplacement, scriptID)
        _ = try await complete(reopenedReplacement, scriptID, revisionToken, "Later revision (not current review input)")
        let stillFrozen = try await context(reopenedReviewer, reviewID, reviewerToken)
        let preserved = try XCTUnwrap(stillFrozen["review_inputs"] as? [[String: Any]])
        XCTAssertEqual(preserved.compactMap { $0["excerpt"] as? String }, expectedExcerpts)
        let delivery = try await complete(reopenedReviewer, reviewID, reviewerToken, "独立复核：三份证据已核，等待本人验收。")
        XCTAssertEqual(delivery["status"] as? String, "review")
        try await rejected("requires role dispatcher") {
            try await reopenedReviewer.roomWorkerCall("task_review", ["task_id": reviewID, "approve": true])
        }
        let confirmed = try await newDispatcher.roomWorkerCall("task_review", ["task_id": reviewID, "approve": true])
        XCTAssertEqual(confirmed["status"] as? String, "done")
        let delivered = try await RoomTeamProgress.read(reopenedOwner, room: roomID, task: reviewID, proof: batchProof)
        XCTAssertEqual(delivered.progress?.dispatch, .resultRecorded)
        XCTAssertEqual(delivered.progress?.stage, "已验收")
        XCTAssertEqual(delivered.batch?.map(\.taskID), ids, "A different launch must not contaminate this delivery")
        XCTAssertTrue(delivered.deliveryText?.contains("另设复核 #\(reviewID)：Hub 标记已验收") == true)
        XCTAssertTrue(delivered.deliveryText?.contains("分工 3 项 · 0 项已验收 · 3 项已交稿，待验收") == true)
        XCTAssertTrue(delivered.deliveryText?.contains("后续改稿不能视为已复核") == true)
        let expectedWarning = "分工 #\(scriptID) 与复核时的文字不同，请核对新版。"
        XCTAssertEqual(delivered.reviewWarning, expectedWarning)
        let copy = try XCTUnwrap(delivered.deliveryText)
        XCTAssertTrue(copy.contains(expectedWarning))
        XCTAssertFalse(copy.contains("Later revision"))
        XCTAssertFalse(copy.contains(finalEvidence))
        let raw = try await reopenedOwner.roomWorkerCall("room_team_progress", ["room_id": roomID, "task_id": reviewID,
            "expected_hub_id": batchProof.scope.hubID, "expected_actor_id": batchProof.scope.actorID,
            "expected_operation_id": batchProof.operationKey])
        let compared = try XCTUnwrap(raw["batch"] as? [[String: Any]])
        XCTAssertEqual(compared.compactMap { $0["frozen_text"] as? String }, ["changed", "same_text", "same_text"])
        for row in compared {
            let keys = (row["task_id"] as? Int) == reviewID ? ["task_id", "progress"] : ["task_id", "progress", "frozen_text"]
            XCTAssertEqual(Set(row.keys), Set(keys))
            let detail = try XCTUnwrap(row["progress"] as? [String: Any])
            XCTAssertEqual(Set(detail.keys), Set(visible.keys).subtracting(["assignee"]))
        }
        print("PASS frozen review restart: child return and frozen inputs retained; lookup preserved exact dispatch IDs")
        print("PASS frozen review: prior reviewer accepted, revised item flagged without result text or new dispatch")
        let beforePossible = try await relaunchedLocal.reserve(client: reopenedOwner, roomID: roomID, operationID: UUID()) { true }
        let unresolved = try relaunchedLocal.markAttempt(beforePossible)
        let absent = try await RoomTeamDispatchRecovery.lookup(client: reopenedOwner, roomID: roomID,
            operationID: unresolved.operationID, pin: unresolved)
        XCTAssertTrue(absent.taskIDs.isEmpty)
        XCTAssertEqual(try relaunchedLocal.pending(), unresolved, "Missing receipt must stay blocked")
        _ = try await newDispatcher.roomWorkerCall("room_archive", ["room": roomName, "archived": true])
        let archived = try await RoomTeamDispatchRecovery.lookup(client: reopenedOwner, roomID: roomID,
            operationID: attempted.operationID, pin: attempted)
        XCTAssertEqual(archived.taskIDs, originalReceipt.taskIDs)
        _ = try await newDispatcher.roomWorkerCall("member_token_rotate", ["name": "owner"])
        try await rejected("unauthorized") {
            try await reopenedOwner.roomWorkerCall("room_team_progress", ["room_id": roomID, "task_id": reviewID])
        }
        try await rejected("not in review") {
            try await newDispatcher.roomWorkerCall("task_review", ["task_id": reviewID, "approve": true])
        }

        // Same 127.0.0.1 URL and recycled account/room IDs; different Hub DB.
        stop(frozenHub)
        let otherRoot = root.appendingPathComponent("OtherHub", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let other = try start(otherRoot)
        defer { stop(other) }
        let sameURL = try await endpoint(otherRoot, process: other)
        XCTAssertEqual(sameURL, url)
        let otherDispatcherToken = try String(contentsOf: otherRoot.appendingPathComponent(".dispatcher_token"),
            encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let otherDispatcher = HubClient(cfg: .init(hubUrl: sameURL, token: otherDispatcherToken, ownerToken: nil))
        let otherOwnerRegistration = try await otherDispatcher.roomWorkerCall("member_register", ["name": "owner"])
        let otherOwnerToken = try XCTUnwrap(otherOwnerRegistration["token"] as? String)
        _ = try await otherDispatcher.roomWorkerCall("member_register", ["name": "script"])
        let otherOwner = HubClient(cfg: .init(hubUrl: sameURL, token: otherOwnerToken, ownerToken: otherOwnerToken))
        let otherRoom = try await otherOwner.roomWorkerCall("room_team_create", ["name": roomName, "member_names": ["script"],
            "operation_id": String(repeating: "e", count: 32)])
        XCTAssertEqual(otherRoom["room_id"] as? Int, roomID)
        XCTAssertEqual(otherOwnerRegistration["member_id"] as? Int, unresolved.scope.actorID)
        try await rejected("dispatch context changed") {
            try await otherOwner.roomWorkerCall("room_team_launch_status", unresolved.pin([
                "room_id": roomID, "operation_id": unresolved.operationKey]))
        }
        let unsafeReissue = RoomTeamDispatch(roomID: roomID, title: "Must not be sent to the replacement Hub",
            brief: "Duplicate fixture", work: [.init(member: "script", work: "No work should be created")],
            reviewer: nil, delegate: false, operation: unresolved.operationID)
        try await rejected("dispatch context changed") {
            try await RoomTeamDispatchRecovery.dispatch(client: otherOwner, pending: unresolved, arguments: unsafeReissue.arguments)
        }
        let emptyBoard = try await otherOwner.roomWorkerCall("task_list", ["room": roomName])
        XCTAssertEqual((emptyBoard["tasks"] as? [[String: Any]])?.count, 0)
        let replacementPlan = RoomTeamDispatch(roomID: roomID, title: "Different batch, reused numbers",
            brief: "Only fixture text", work: [.init(member: "script", work: "Fixture")], reviewer: nil,
            delegate: false, operation: UUID())
        let replacementReceipt = try await otherOwner.roomWorkerCall("room_team_launch", replacementPlan.arguments)
        let reusedTaskID = try XCTUnwrap(replacementPlan.taskIDs(replacementReceipt).first)
        XCTAssertEqual(reusedTaskID, ids[0])
        let newUnproven = try await RoomTeamProgress.read(otherOwner, room: roomID, task: reusedTaskID)
        XCTAssertNil(newUnproven.deliveryText)
        XCTAssertNotNil(newUnproven.progress, "Ordinary single-task status is still available")
        try await rejected("dispatch context changed") {
            _ = try await RoomTeamProgress.read(otherOwner, room: roomID, task: reusedTaskID, proof: batchProof)
            return [:]
        }
        XCTAssertEqual(try relaunchedLocal.pending(), unresolved)

        // An old writer must not be selected even when it would accept the
        // room, credentials, assignment and UUID. Reopen that same DB/URL
        // with only its v1 writer absent, after taking a valid local marker.
        let legacyTrial = root.appendingPathComponent("CompatibilityTrial", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyTrial, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let compatibility = RoomTeamDispatchRecovery(session: .init(workspace: legacyTrial, id: "fixture"))
        let legacyOp = UUID()
        let legacyPlan = RoomTeamDispatch(roomID: roomID, title: "Compatibility-only", brief: "No live action",
            work: [.init(member: "script", work: "Fixture")], reviewer: nil, delegate: false, operation: legacyOp)
        let readyForSwap = try await compatibility.reserve(client: otherOwner, roomID: roomID, operationID: legacyOp) { true }
        let swapTicket = try compatibility.markAttempt(readyForSwap)
        stop(other)
        let legacyHub = try start(otherRoot, legacy: true)
        defer { stop(legacyHub) }
        let oldURL = try await endpoint(otherRoot, process: legacyHub)
        let oldClient = HubClient(cfg: .init(hubUrl: oldURL, token: otherOwnerToken, ownerToken: otherOwnerToken))
        try await rejected("room_team_launch_v1") {
            try await RoomTeamDispatchRecovery.dispatch(client: oldClient, pending: swapTicket, arguments: legacyPlan.arguments)
        }
        let oldBoard = try await oldClient.roomWorkerCall("task_list", ["room": roomName])
        XCTAssertEqual((oldBoard["tasks"] as? [[String: Any]])?.compactMap { $0["id"] as? Int }, [reusedTaskID], "No fallback to legacy writer")
        XCTAssertEqual(try compatibility.pending(), swapTicket)
        let oldToolStillExists = try await oldClient.roomWorkerCall("room_team_launch", legacyPlan.arguments)
        XCTAssertEqual(try legacyPlan.taskIDs(oldToolStillExists).count, 1)
        print("PASS legacy floor: v1 absent never falls back to existing legacy write tool")
        print("PASS unresolved team launch: prepared cancel, offline no retry, archived receipt, same-URL replacement denied; zero provider calls")
        print("PASS room-team role separation: review primary/backup withheld from child assignment, conflicting operator handoffs rejected, unrelated batch unaffected")
        print("PASS room-team delivery: original batch only, metadata redaction, held task status, independent review separate from work acceptance; replacement with reused task IDs rejected")
        print("PASS room-team progress: safe same-room metadata and revoked credentials; wait for child, handoff, and independent review; zero provider calls")
    }

    func testVerifiedBatchNotesRotateWithoutInventingDelivery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RoomTeamDispatchRecovery(session: .init(workspace: root, id: "note-fixture"))
        for taskID in 1...65 {
            let initial = RoomTeamPendingDispatch(version: 1, operationID: UUID(),
                scope: .init(hubID: String(repeating: "a", count: 32), actorID: 1, roomID: 2), stage: .prepared)
            try store.hold(initial)
            try store.finish(store.markAttempt(initial), taskIDs: [taskID])
        }
        XCTAssertNil(try store.proof(roomID: 2, taskID: 1), "Expired local proof, not proof of no delivery")
        XCTAssertEqual(try store.proof(roomID: 2, taskID: 2)?.taskIDs, [2])
        XCTAssertEqual(try store.proof(roomID: 2, taskID: 65)?.taskIDs, [65])
        XCTAssertNil(try store.proof(roomID: 3, taskID: 65))
    }

}
