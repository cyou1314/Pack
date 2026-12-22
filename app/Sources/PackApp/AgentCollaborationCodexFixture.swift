#if DEBUG
import SwiftUI
import PackCore

@MainActor
final class AgentCollaborationCodexFixture: ObservableObject {
    static let flag = "--pack-debug-codex-task-fixture"
    static let taskID = 9001
    static let input = "Pack 合成任务：返回固定的本机试用结果。"
    static let workspacePath = "/pack-codex-task-fixture"
    static let modelID = "pack-codex-fixture"

    typealias Machine = AgentCodexTaskProtocol<AgentRoomReplyTarget>
    typealias Publisher = @MainActor (AgentReplyPublication, AgentRoomReplyTarget) async -> AgentRoomReplyOutcome

    struct Preview: Identifiable {
        let id: UUID
        let publication: AgentReplyPublication
        let room: AgentRoomReplyTarget
    }

    @MainActor
    struct Transport {
        private(set) var methods: [String] = []

        mutating func respond(to data: Data) throws -> [Data] {
            let message = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let method = message?["method"] as? String else { return [] }
            methods.append(method)
            switch method {
            case "thread/start":
                return [try frame(["id": 1, "result": [
                    "thread": ["id": "fixture-thread", "ephemeral": true],
                    "cwd": AgentCollaborationCodexFixture.workspacePath,
                    "model": AgentCollaborationCodexFixture.modelID, "modelProvider": "openai",
                    "approvalPolicy": "never", "sandbox": ["type": "readOnly", "networkAccess": false],
                    "instructionSources": [String]()
                ]])]
            case "turn/start":
                return try [
                    frame(["id": 2, "result": ["turn": ["id": "fixture-turn", "status": "inProgress"]]]),
                    frame(["method": "item/completed", "params": [
                        "threadId": "fixture-thread", "turnId": "fixture-turn",
                        "item": ["type": "agentMessage", "phase": "final_answer",
                                 "text": "这是 Pack 的协作任务合成回复。"]
                    ]]),
                    frame(["method": "turn/completed", "params": [
                        "threadId": "fixture-thread", "turn": ["id": "fixture-turn", "status": "completed"]
                    ]])
                ]
            default:
                return []
            }
        }

        private func frame(_ object: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: object)
        }
    }

    @Published private(set) var selected = false
    @Published private(set) var attempted = false
    @Published private(set) var preview: Preview?
    @Published private(set) var note = ""

    private let room: AgentRoomReplyTarget
    private let currentRoom: @MainActor () -> AgentRoomReplyTarget?
    private let publish: Publisher
    private let now: @MainActor () -> Date
    private var machine: Machine?
    private var binding: Machine.Binding?
    private(set) var transport = Transport()

    init(room: AgentRoomReplyTarget, currentRoom: @escaping @MainActor () -> AgentRoomReplyTarget?,
         now: @escaping @MainActor () -> Date = { Date() },
         publish: @escaping Publisher) {
        self.room = room
        self.currentRoom = currentRoom
        self.now = now
        self.publish = publish
    }

    static func permits(arguments: [String], state: AppState, room: AgentRoomReplyTarget) -> Bool {
        guard arguments.filter({ $0 == flag }).count == 1,
              !arguments.contains(AgentCodexMentionSimulationScope.flag),
              state.agentReplyTarget() == room else { return false }
        let markerCheck = [AgentCodexMentionSimulationScope.flag]
        return AgentCodexMentionSimulationScope.permits(arguments: markerCheck, launch: .current,
                                                        active: state.mediaTrialSession, hubURL: room.hubURL)
    }

    func select(taskID: Int) {
        guard taskID == Self.taskID, currentRoom() == room, !attempted else { return }
        selected = true
    }

    func executeSelectedTask() {
        guard selected, !attempted, currentRoom() == room else { return }
        attempted = true
        let instant = now()
        do {
            let fixture: [String: Any] = [
                "id": "00000000000000000000000000000001", "room_id": room.roomID,
                "source_message_id": 9000, "owner_id": 1, "max_calls": 1, "calls_used": 1,
                "deadline": instant.addingTimeInterval(120).timeIntervalSince1970,
                "status": "active", "mode": "focus",
                "steps": [["key": "answer", "task_id": Self.taskID, "member_id": 2,
                           "role": "answer", "after": [String](), "status": "running"]]
            ]
            let run = try AgentCollaborationPreview(hubURL: room.hubURL,
                data: JSONSerialization.data(withJSONObject: fixture))
            guard let binding = room.codexTaskBinding(connectionID: UUID(), workspaceLeaseID: UUID(),
                workspacePath: Self.workspacePath, model: Self.modelID, run: run, stepKey: "answer"),
                let machine = Machine(binding: binding, text: Self.input) else {
                note = "无法准备合成任务。"
                return
            }
            self.binding = binding
            self.machine = machine
            try consume(machine.authorize(current: liveBinding, explicitlyApproved: true, now: instant),
                        machine: machine, connection: binding.connectionID)
        } catch {
            cancel()
            note = "合成任务未完成。"
        }
    }

    private func consume(_ effects: [Machine.Effect], machine: Machine, connection: UUID) throws {
        for effect in effects {
            switch effect {
            case let .send(destination, bytes) where destination == connection:
                let replies = try transport.respond(to: bytes)
                for reply in replies {
                    try consume(machine.receive(reply, from: connection, current: liveBinding, now: now()),
                                machine: machine, connection: connection)
                }
            case let .preview(review):
                preview = Preview(id: review.id, publication: try AgentReplyPublication(
                    codexFixtureReply: review.text, model: Self.modelID), room: review.binding.room)
            case .ended:
                note = "未生成可审阅的合成结果。"
            default:
                break
            }
        }
    }

    private var liveBinding: Machine.Binding? { currentRoom() == room ? binding : nil }

    func canConfirm(_ id: UUID) -> Bool { preview?.id == id && liveBinding != nil }

    func confirm(_ id: UUID) async -> AgentRoomReplyOutcome {
        guard let preview, preview.id == id, let machine else {
            return .notSent("合成审阅已失效。")
        }
        guard liveBinding != nil else {
            cancel()
            return .notSent("合成审阅已失效。")
        }
        let effects = machine.confirm(reviewID: id, current: liveBinding, now: now())
        self.preview = nil
        guard effects.contains(where: { effect in
            guard case let .approvedReview(review) = effect else { return false }
            return review.id == id && review.binding.room == preview.room
        }) else { return .notSent("合成审阅已失效。") }
        return await publish(preview.publication, preview.room)
    }

    func cancel() {
        _ = machine?.cancel()
        preview = nil
    }
}

@MainActor
struct AgentCollaborationCodexFixtureView: View {
    @ObservedObject var state: AppState
    @StateObject private var fixture: AgentCollaborationCodexFixture
    @State private var presented: AgentCollaborationCodexFixture.Preview?
    @Environment(\.dismiss) private var dismiss
    private let room: AgentRoomReplyTarget

    init(state: AppState, room: AgentRoomReplyTarget) {
        self.state = state
        self.room = room
        _fixture = StateObject(wrappedValue: AgentCollaborationCodexFixture(room: room, currentRoom: { [weak state] in
            guard let state, AgentCollaborationCodexFixture.permits(arguments: ProcessInfo.processInfo.arguments,
                                                                  state: state, room: room) else { return nil }
            return room
        }, publish: { _, _ in .published(1) }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Agent 协作 · 合成任务").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }
            }
            Text("目标群聊：\(room.room) · #\(room.roomID)")
            if permitted {
                GroupBox("执行方案") {
                    Button("选择合成任务 #\(AgentCollaborationCodexFixture.taskID)") {
                        fixture.select(taskID: AgentCollaborationCodexFixture.taskID)
                    }.disabled(fixture.selected || fixture.attempted)
                }
                if fixture.selected {
                    GroupBox("最终授权确认") {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(AgentCollaborationCodexFixture.input)
                            Text("只运行固定合成回复。确认发布也仅在本机模拟，不写入 Hub。").font(.caption)
                            Button("确认执行") {
                                fixture.executeSelectedTask()
                                presented = fixture.preview
                            }.buttonStyle(.borderedProminent).disabled(fixture.attempted)
                        }
                    }
                }
                if !fixture.note.isEmpty { Text(fixture.note).font(.caption) }
            } else {
                Text("仅在专用隔离试用工作区可使用合成协作。")
            }
        }
        .padding(16)
        .frame(minWidth: 580, idealWidth: 680, minHeight: 360)
        .sheet(item: $presented, onDismiss: { fixture.cancel() }) { review in
            AgentRoomReplyFixtureReview(state: state, publication: review.publication, target: review.room,
                mayPublish: { fixture.canConfirm(review.id) },
                publish: { await fixture.confirm(review.id) })
        }
        .onChange(of: permitted) { _, allowed in if !allowed { fixture.cancel() } }
        .onDisappear { fixture.cancel() }
    }

    private var permitted: Bool {
        AgentCollaborationCodexFixture.permits(arguments: ProcessInfo.processInfo.arguments, state: state, room: room)
    }
}
#endif
