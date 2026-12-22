import CoreFoundation
import Foundation

/// A transport-free state machine. Callers must serialize events and route effects
/// only to their named connection. This type does not own or open a transport.
package final class AgentCodexTaskProtocol<Room: Equatable> {
    package struct Binding: Equatable {
        package let connectionID: UUID
        package let room: Room
        package let runID: UUID
        package let step: AgentCollaborationPreview.Step
        let workspaceLeaseID: UUID
        let workspacePath: String
        let model: String
        let deadline: Date

        package init?(connectionID: UUID, workspaceLeaseID: UUID, workspacePath: String,
                      model: String, room: Room, roomID: Int, hubURL: String,
                      run: AgentCollaborationPreview, stepKey: String) {
            guard roomID == run.roomID, run.status == "active",
                  (try? AgentHubMemberBindingStore.canonicalHubURL(hubURL)) == run.hubURL,
                  let step = run.steps.first(where: { $0.key == stepKey && $0.status == "running" }),
                  workspacePath.hasPrefix("/"), workspacePath != "/",
                  URL(fileURLWithPath: workspacePath, isDirectory: true).standardizedFileURL.path == workspacePath,
                  !workspacePath.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !model.isEmpty, model.utf8.count <= 128,
                  !model.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains)
            else { return nil }
            self.connectionID = connectionID
            self.workspaceLeaseID = workspaceLeaseID
            self.workspacePath = workspacePath
            self.model = model
            self.room = room
            runID = run.runID
            self.step = step
            deadline = run.deadline
        }
    }

    package struct Review: Equatable {
        package let id: UUID
        package let binding: Binding
        package let text: String
    }

    package enum End: Equatable {
        case stopped
        case providerFailed
        case uncertain
    }

    package enum Effect: Equatable {
        case send(UUID, Data)
        case close(UUID)
        case preview(Review)
        case approvedReview(Review)
        case ended(End)
    }

    private enum Phase: Equatable {
        case awaitingApproval, startingThread, startingTurn, running, reviewing, closed
    }

    private let binding: Binding
    private let text: String
    private var phase = Phase.awaitingApproval
    private var threadID: String?
    private var turnID: String?
    private var finalText: String?
    private var review: Review?

    package init?(binding: Binding, text: String) {
        guard Self.validText(text) else { return nil }
        self.binding = binding
        self.text = text
    }

    package func authorize(current: Binding?, explicitlyApproved: Bool = false,
                                    now: Date) -> [Effect] {
        guard phase == .awaitingApproval, explicitlyApproved else { return [] }
        guard isCurrent(current, now: now) else { return revoke() }
        let frame = request(1, "thread/start", [
            "cwd": binding.workspacePath, "model": binding.model, "modelProvider": "openai",
            "serviceTier": "default", "ephemeral": true, "approvalPolicy": "never", "sandbox": "read-only"
        ])
        guard let frame else { return revoke() }
        phase = .startingThread
        return [frame]
    }

    package func contextChanged(current: Binding?, now: Date) -> [Effect] {
        isCurrent(current, now: now) ? [] : revoke()
    }

    package func cancel() -> [Effect] { revoke() }

    /// A disconnect cannot send an interrupt and a replacement connection never replays a turn.
    package func disconnected(_ connectionID: UUID) -> [Effect] {
        guard connectionID == binding.connectionID, phase != .closed else { return [] }
        let end: End = turnMayHaveRun ? .uncertain : .stopped
        clear()
        return [.ended(end)]
    }

    package func confirm(reviewID: UUID, current: Binding?, now: Date) -> [Effect] {
        guard phase == .reviewing, let review, review.id == reviewID else { return [] }
        guard isCurrent(current, now: now) else { return revoke() }
        clear()
        return [.close(binding.connectionID), .approvedReview(review)]
    }

    /// A frame is one already delimited JSON object from the authorized stdio connection.
    package func receive(_ frame: Data, from connectionID: UUID,
                                  current: Binding?, now: Date) -> [Effect] {
        guard phase != .closed, phase != .awaitingApproval else { return [] }
        guard isCurrent(current, now: now) else { return revoke() }
        guard connectionID == binding.connectionID else { return [] }
        guard frame.count <= 65_536,
              let message = (try? JSONSerialization.jsonObject(with: frame)) as? [String: Any]
        else { return revoke() }

        if let id = message["id"] {
            if let method = message["method"] as? String {
                let idString = id as? String
                guard Self.integer(id) != nil || idString?.isEmpty == false else { return revoke() }
                let denial = Self.denial(for: method, id: id)
                return [send(denial)].compactMap { $0 } + revoke()
            }
            guard message["error"] == nil, message["method"] == nil,
                  let id = Self.integer(id), let result = message["result"] as? [String: Any]
            else { return revoke() }
            return acceptResponse(id: id, result: result)
        }

        guard let method = message["method"] as? String else { return revoke() }
        if method == "account/updated" || method == "error" { return revoke() }
        if let body = message["params"] as? [String: Any], let threadID,
           body["threadId"] as? String == threadID {
            return acceptEvent(method, body)
        }
        return []
    }

    private func acceptResponse(id: Int, result: [String: Any]) -> [Effect] {
        if id == 1, phase == .startingThread {
            guard let thread = result["thread"] as? [String: Any],
                  let id = thread["id"] as? String, !id.isEmpty,
                  Self.boolean(thread["ephemeral"]) == true,
                  result["cwd"] as? String == binding.workspacePath,
                  result["model"] as? String == binding.model,
                  result["modelProvider"] as? String == "openai",
                  result["approvalPolicy"] as? String == "never",
                  let sandbox = result["sandbox"] as? [String: Any],
                  sandbox["type"] as? String == "readOnly",
                  Self.boolean(sandbox["networkAccess"]) == false,
                  let instructionSources = result["instructionSources"] as? [String],
                  instructionSources.isEmpty,
                  let frame = request(2, "turn/start", [
                      "threadId": id, "cwd": binding.workspacePath, "model": binding.model,
                      "approvalPolicy": "never", "sandboxPolicy": ["type": "readOnly", "networkAccess": false],
                      "serviceTierForTurn": "default",
                      "input": [["type": "text", "text": text, "text_elements": [String]()]]
                  ])
            else { return revoke() }
            threadID = id
            phase = .startingTurn
            return [frame]
        }
        if id == 2, phase == .startingTurn,
           let turn = result["turn"] as? [String: Any],
           let id = turn["id"] as? String, !id.isEmpty, turn["status"] as? String == "inProgress" {
            turnID = id
            phase = .running
            return []
        }
        return revoke()
    }

    private func acceptEvent(_ method: String, _ body: [String: Any]) -> [Effect] {
        switch method {
        case "item/started", "item/completed":
            guard let item = body["item"] as? [String: Any], let type = item["type"] as? String,
                  ["userMessage", "agentMessage", "reasoning"].contains(type) else { return revoke() }
            if method == "item/completed", type == "agentMessage", item["phase"] as? String == "final_answer" {
                guard phase == .running, body["turnId"] as? String == turnID, finalText == nil,
                      let text = item["text"] as? String, Self.validText(text) else { return revoke() }
                finalText = text
            }
            return []
        case "turn/completed":
            guard phase == .running, let turn = body["turn"] as? [String: Any],
                  turn["id"] as? String == turnID else { return revoke() }
            switch turn["status"] as? String {
            case "failed", "interrupted":
                clear()
                return [.close(binding.connectionID), .ended(.providerFailed)]
            case "completed":
                guard let finalText else { return revoke() }
                let review = Review(id: UUID(), binding: binding, text: finalText)
                self.review = review
                turnID = nil
                phase = .reviewing
                return [.preview(review)]
            default:
                return revoke()
            }
        default:
            return []
        }
    }

    private static func denial(for method: String, id: Any) -> [String: Any] {
        let result: [String: Any]
        switch method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            result = ["decision": "decline"]
        case "item/permissions/requestApproval":
            result = ["permissions": [String: Any](), "scope": "turn"]
        case "mcpServer/elicitation/request":
            result = ["action": "decline", "content": NSNull(), "_meta": NSNull()]
        default:
            return ["id": id, "error": ["code": -32601, "message": "Request denied"]]
        }
        return ["id": id, "result": result]
    }

    private var turnMayHaveRun: Bool { phase == .startingTurn || phase == .running }

    private func revoke() -> [Effect] {
        guard phase != .closed else { return [] }
        let end: End = turnMayHaveRun ? .uncertain : .stopped
        let interrupt = turnID.flatMap { turn in
            threadID.flatMap { thread in request(3, "turn/interrupt", ["threadId": thread, "turnId": turn]) }
        }
        clear()
        return [interrupt].compactMap { $0 } + [.close(binding.connectionID), .ended(end)]
    }

    private func clear() {
        phase = .closed
        threadID = nil
        turnID = nil
        finalText = nil
        review = nil
    }

    private func isCurrent(_ current: Binding?, now: Date) -> Bool {
        current == binding && now < binding.deadline
    }

    private func request(_ id: Int, _ method: String, _ params: [String: Any]) -> Effect? {
        send(["id": id, "method": method, "params": params])
    }

    private func send(_ message: [String: Any]) -> Effect? {
        guard var bytes = try? JSONSerialization.data(withJSONObject: message, options: .sortedKeys)
        else { return nil }
        bytes.append(0x0A)
        return .send(binding.connectionID, bytes)
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        return number as? Int
    }

    private static func validText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            text.utf8.count <= 4096 && !text.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) && $0.value != 9 && $0.value != 10
            }
    }
}
