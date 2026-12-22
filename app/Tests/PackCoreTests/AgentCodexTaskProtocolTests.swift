import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

final class AgentCodexTaskProtocolTests: XCTestCase {
    private typealias Machine = AgentCodexTaskProtocol<AgentRoomReplyTarget>
    private let now = Date(timeIntervalSince1970: 100)
    private let connection = UUID()
    private let lease = UUID()
    private let hub = "http://127.0.0.1:8794/mcp"

    private func binding(roomGeneration: Int = 3, connectionID: UUID? = nil,
                         workspaceLeaseID: UUID? = nil, roomID: Int = 7,
                         stepKey: String = "answer") throws -> Machine.Binding? {
        let target = AgentRoomReplyTarget(roomID: roomID, room: "fixture", hubURL: hub,
                                         clientGeneration: 2, roomGeneration: roomGeneration)
        let json = """
        {"id":"00000000000000000000000000000001","room_id":7,"source_message_id":19,
         "owner_id":1,"max_calls":1,"calls_used":1,"deadline":200,"status":"active","mode":"focus",
         "steps":[{"key":"answer","task_id":11,"member_id":2,"role":"answer","after":[],"status":"running"}]}
        """
        let run = try AgentCollaborationPreview(hubURL: hub, data: Data(json.utf8))
        return target.codexTaskBinding(connectionID: connectionID ?? connection,
                                       workspaceLeaseID: workspaceLeaseID ?? lease,
                                       workspacePath: "/fixture/work", model: "fixture-model",
                                       run: run, stepKey: stepKey)
    }

    private func fixture() throws -> (Machine, Machine.Binding) {
        let actual = try XCTUnwrap(binding())
        return (try XCTUnwrap(Machine(binding: actual, text: "fixture task")), actual)
    }

    private func json(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private var threadResult: [String: Any] {
        ["thread": ["id": "thread-1", "ephemeral": true], "cwd": "/fixture/work",
         "model": "fixture-model", "modelProvider": "openai", "approvalPolicy": "never",
         "sandbox": ["type": "readOnly", "networkAccess": false], "instructionSources": [String]()]
    }

    private func threadReply(_ result: [String: Any]? = nil) throws -> Data {
        try json(["id": 1, "result": result ?? threadResult])
    }

    private func turnReply() throws -> Data {
        try json(["id": 2, "result": ["turn": ["id": "turn-1", "status": "inProgress"]]])
    }

    private func answer(turn: String = "turn-1") throws -> Data {
        try json(["method": "item/completed", "params": [
            "threadId": "thread-1", "turnId": turn,
            "item": ["type": "agentMessage", "phase": "final_answer", "text": "fixture reply"]
        ]])
    }

    private func completed(status: String = "completed") throws -> Data {
        try json(["method": "turn/completed", "params": [
            "threadId": "thread-1", "turn": ["id": "turn-1", "status": status]
        ]])
    }

    private func outgoing(_ effects: [Machine.Effect]) throws -> [[String: Any]] {
        try effects.compactMap { effect in
            guard case let .send(target, bytes) = effect else { return nil }
            XCTAssertEqual(target, connection)
            XCTAssertEqual(bytes.last, 0x0A)
            let value = try JSONSerialization.jsonObject(with: bytes)
            return try XCTUnwrap(value as? [String: Any])
        }
    }

    private func readyToRun() throws -> (Machine, Machine.Binding) {
        let (machine, binding) = try fixture()
        _ = machine.authorize(current: binding, explicitlyApproved: true, now: now)
        _ = machine.receive(try threadReply(), from: connection, current: binding, now: now)
        _ = machine.receive(try turnReply(), from: connection, current: binding, now: now)
        return (machine, binding)
    }

    func testVerifiedRoomAndRunningStepAreRequired() throws {
        XCTAssertNil(try binding(roomID: 8))
        XCTAssertNil(try binding(stepKey: "other"))
        XCTAssertEqual(try binding()?.step.taskID, 11)
    }

    func testExplicitAuthorizationAndConfirmedReviewAreSingleUse() throws {
        let (machine, binding) = try fixture()
        XCTAssertTrue(machine.authorize(current: binding, now: now).isEmpty)
        let start = machine.authorize(current: binding, explicitlyApproved: true, now: now)
        XCTAssertEqual(try outgoing(start).first?["method"] as? String, "thread/start")
        XCTAssertTrue(machine.authorize(current: binding, explicitlyApproved: true, now: now).isEmpty)
        let turn = machine.receive(try threadReply(), from: connection, current: binding, now: now)
        let request = try XCTUnwrap(outgoing(turn).first)
        XCTAssertEqual(request["method"] as? String, "turn/start")
        let params = try XCTUnwrap(request["params"] as? [String: Any])
        XCTAssertEqual(params["approvalPolicy"] as? String, "never")
        XCTAssertEqual(params["serviceTierForTurn"] as? String, "default")
        let input = try XCTUnwrap(params["input"] as? [[String: Any]])
        XCTAssertEqual(input.count, 1)
        let item = try XCTUnwrap(input.first)
        XCTAssertEqual(Set(item.keys), ["type", "text", "text_elements"])
        XCTAssertEqual(item["type"] as? String, "text")
        XCTAssertEqual(item["text"] as? String, "fixture task")
        XCTAssertEqual((item["text_elements"] as? [Any])?.count, 0)
        let sandbox = try XCTUnwrap(params["sandboxPolicy"] as? [String: Any])
        XCTAssertEqual(sandbox["type"] as? String, "readOnly")
        XCTAssertEqual(sandbox["networkAccess"] as? Bool, false)
        XCTAssertTrue(machine.receive(try turnReply(), from: connection, current: binding, now: now).isEmpty)
        XCTAssertTrue(machine.receive(try answer(), from: connection, current: binding, now: now).isEmpty)
        let effects = machine.receive(try completed(), from: connection, current: binding, now: now)
        guard case let .preview(review)? = effects.first else { return XCTFail("Missing preview") }
        XCTAssertEqual(review.binding, binding)
        XCTAssertEqual(review.text, "fixture reply")
        XCTAssertTrue(machine.confirm(reviewID: UUID(), current: binding, now: now).isEmpty)
        XCTAssertEqual(machine.confirm(reviewID: review.id, current: binding, now: now),
                       [.close(connection), .approvedReview(review)])
        XCTAssertTrue(machine.confirm(reviewID: review.id, current: binding, now: now).isEmpty)
    }

    func testChangedThreadConfigurationAndBooleanRequestIDPreventTurnStart() throws {
        let changes: [[String: Any]] = [
            ["model": "other"], ["modelProvider": "other"], ["cwd": "/other"],
            ["instructionSources": ["/fixture/AGENTS.md"]],
            ["sandbox": ["type": "readOnly", "networkAccess": 0]]
        ]
        let mismatches = try changes.map { patch in try threadReply(threadResult.merging(patch) { _, new in new }) }
        let wrongID = try json(["id": true, "result": threadResult])
        for response in mismatches + [wrongID] {
            let (machine, binding) = try fixture()
            _ = machine.authorize(current: binding, explicitlyApproved: true, now: now)
            let effects = machine.receive(response, from: connection, current: binding, now: now)
            XCTAssertEqual(effects, [.close(connection), .ended(.stopped)])
        }
    }

    func testApprovalAndUnknownRequestsCannotGrantPermissions() throws {
        let decisions = ["item/commandExecution/requestApproval": "decline",
                         "item/fileChange/requestApproval": "decline",
                         "mcpServer/elicitation/request": "decline"]
        for method in Array(decisions.keys) + ["item/permissions/requestApproval", "item/tool/call",
                        "account/chatgptAuthTokens/refresh", "fixture/unknown"] {
            let (machine, binding) = try readyToRun()
            let effects = machine.receive(try json(["id": "server-1", "method": method]),
                                          from: connection, current: binding, now: now)
            let output = try outgoing(effects)
            XCTAssertEqual(output.count, 2)
            let refusal = try XCTUnwrap(output.first)
            XCTAssertEqual(refusal["id"] as? String, "server-1")
            if let expected = decisions[method] {
                let result = try XCTUnwrap(refusal["result"] as? [String: Any])
                XCTAssertEqual((result["decision"] ?? result["action"]) as? String, expected)
            } else if method == "item/permissions/requestApproval" {
                let result = try XCTUnwrap(refusal["result"] as? [String: Any])
                XCTAssertEqual(result["scope"] as? String, "turn")
                XCTAssertEqual((result["permissions"] as? [String: Any])?.count, 0)
            } else {
                XCTAssertEqual((refusal["error"] as? [String: Any])?["code"] as? Int, -32601)
            }
            XCTAssertEqual(output.last?["method"] as? String, "turn/interrupt")
            XCTAssertEqual(effects.last, .ended(.uncertain))
        }
    }

    func testRoomWorkspaceAndConnectionChangeRevoke() throws {
        let changes = [try binding(roomGeneration: 4), try binding(connectionID: UUID()),
                       try binding(workspaceLeaseID: UUID())]
        for change in changes {
            let (machine, binding) = try readyToRun()
            XCTAssertEqual(machine.contextChanged(current: change, now: now).last, .ended(.uncertain))
            XCTAssertTrue(machine.receive(try completed(), from: connection, current: binding, now: now).isEmpty)
        }
    }

    func testConnectionAndTurnOwnershipAndDeadline() throws {
        var (machine, binding) = try readyToRun()
        XCTAssertTrue(machine.receive(try answer(), from: UUID(), current: binding, now: now).isEmpty)
        let wrong = machine.receive(try answer(turn: "other"), from: connection, current: binding, now: now)
        XCTAssertEqual(wrong.last, .ended(.uncertain))
        (machine, binding) = try fixture()
        XCTAssertEqual(machine.authorize(current: binding, explicitlyApproved: true,
                                         now: Date(timeIntervalSince1970: 200)).last, .ended(.stopped))
    }

    func testDisconnectBeforeTurnAcknowledgmentIsUnknownAndDoesNotRetry() throws {
        let (machine, binding) = try fixture()
        _ = machine.authorize(current: binding, explicitlyApproved: true, now: now)
        _ = machine.receive(try threadReply(), from: connection, current: binding, now: now)
        XCTAssertEqual(machine.disconnected(connection), [.ended(.uncertain)])
        XCTAssertTrue(machine.receive(try turnReply(), from: connection, current: binding, now: now).isEmpty)
        XCTAssertTrue(machine.authorize(current: binding, explicitlyApproved: true, now: now).isEmpty)
    }

    func testCancelAndAccountUpdateDiscardLateReplyAndRevokePreview() throws {
        var (machine, binding) = try readyToRun()
        XCTAssertEqual(try outgoing(machine.cancel()).first?["method"] as? String, "turn/interrupt")
        XCTAssertTrue(machine.receive(try answer(), from: connection, current: binding, now: now).isEmpty)
        (machine, binding) = try readyToRun()
        _ = machine.receive(try answer(), from: connection, current: binding, now: now)
        let effects = machine.receive(try completed(), from: connection, current: binding, now: now)
        guard case let .preview(review)? = effects.first else { return XCTFail("Missing preview") }
        let changed = try json(["method": "account/updated", "params": ["authMode": "chatgpt"]])
        XCTAssertEqual(machine.receive(changed, from: connection, current: binding, now: now).last, .ended(.stopped))
        XCTAssertTrue(machine.confirm(reviewID: review.id, current: binding, now: now).isEmpty)
    }

    func testProviderFailureAndUnexpectedToolNeverProducePreview() throws {
        var (machine, binding) = try readyToRun()
        _ = machine.receive(try answer(), from: connection, current: binding, now: now)
        XCTAssertEqual(machine.receive(try completed(status: "failed"), from: connection,
                                       current: binding, now: now), [.close(connection), .ended(.providerFailed)])
        (machine, binding) = try readyToRun()
        let tool = try json(["method": "item/started", "params": [
            "threadId": "thread-1", "turnId": "turn-1", "item": ["type": "commandExecution"]
        ]])
        XCTAssertEqual(machine.receive(tool, from: connection, current: binding, now: now).last, .ended(.uncertain))
    }
}
