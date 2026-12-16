import Foundation

/// The old API may stop a source even if it ignores unknown arguments.
/// Looking at it is permitted; confirmation never sends any legacy write.
@MainActor
enum GoogleRoomHandoffRoute {
    static func call(room: Int, task: Int, recipient: String, confirm: String,
                     source: GoogleRoomReceipt.HandoffProof?,
                     invoke: @MainActor (String, [String: Any]) async throws -> [String: Any]) async throws -> [String: Any] {
        var args: [String: Any] = ["room_id": room, "task_id": task, "recipient": recipient, "confirm": confirm]
        if confirm.isEmpty { return try await invoke("room_team_move", args) }
        guard let source, source.matches(room: room, task: task, recipient: recipient), !source.freshStop
        else { throw GoogleConnectionError.unavailable }
        args["expected_instance"] = source.instance
        args["expected_actor"] = source.actor
        return try await invoke("room_team_move_v1", args)
    }
}

/// One presentation and one origin. This is not a Drive transaction or a
/// portable capability; a reopened receipt never reconstructs a POST permit.
struct GoogleRoomHandoffWitness {
    struct Binding: Equatable {
        let loginEpoch: UUID
        let senderPublicKey: Data
        let endpoint: String
        let scope: String
        let room: Int
        let task: Int
        let recipient: String
    }

    enum Phase: Equatable {
        case reviewed, unsupported, stopUnconfirmed, stoppedHere, stoppedElsewhere, uploadUnconfirmed, uploaded
    }

    let binding: Binding
    private(set) var receipt: GoogleRoomReceipt
    private(set) var phase: Phase

    init(binding: Binding, receipt: GoogleRoomReceipt) {
        self.binding = binding
        self.receipt = receipt
        if receipt.moved {
            phase = .stoppedElsewhere
        } else if let sender = receipt.handoff, !sender.freshStop,
                  sender.matches(room: binding.room, task: binding.task, recipient: binding.recipient) {
            phase = .reviewed
        } else {
            phase = .unsupported
        }
    }

    mutating func beginStop(current: Binding) throws -> GoogleRoomReceipt.HandoffProof {
        guard phase == .reviewed, binding == current, let sender = receipt.handoff
        else { throw GoogleConnectionError.unavailable }
        phase = .stopUnconfirmed
        return sender
    }

    mutating func confirmStop(_ confirmed: GoogleRoomReceipt, current: Binding) throws {
        guard phase == .stopUnconfirmed, binding == current, confirmed.moved, confirmed.digest == receipt.digest,
              confirmed.snapshot.id == receipt.snapshot.id, let before = receipt.handoff,
              let after = confirmed.handoff, after.sameOrigin(before)
        else { throw GoogleConnectionError.unavailable }
        receipt = confirmed
        phase = after.freshStop ? .stoppedHere : .stoppedElsewhere
    }

    /// Call before touching transport, not after an ACK. A cancellation or
    /// nonHTTP failure is still unknown; the witness cannot be spent again.
    mutating func beginUpload(current: Binding) throws -> RoomTransfer {
        guard phase == .stoppedHere, binding == current else { throw GoogleConnectionError.unavailable }
        phase = .uploadUnconfirmed
        return receipt.snapshot
    }

    mutating func acknowledgeUpload(current: Binding) throws {
        guard phase == .uploadUnconfirmed, binding == current else { throw GoogleConnectionError.unavailable }
        phase = .uploaded
    }

    var status: String {
        let marker = String(receipt.snapshot.id.prefix(8))
        switch phase {
        case .reviewed:
            return "确认后先停止原批次，再尝试向核对过的原设备上传一次。"
        case .unsupported:
            return "源 Hub 未提供可核对的一次性回执。本批未停止，无法从此版本发起交接。"
        case .stopUnconfirmed:
            return "本次未调用上传，但无法确认原批次是否已停止。请回原 Hub 核对任务卡，不会自动重发。"
        case .stoppedHere:
            return "源端确认本次已停止原批次；本次未启动上传。若账号、名录或连接已失效，请保留原任务卡人工核对。"
        case .stoppedElsewhere:
            return "原 Hub 已有停源回执，但无法判断之前是否上传。请让原接收 Mac 刷新待接手，核对交接编号 \(marker)。不会再次上传。"
        case .uploadUnconfirmed:
            return "本次已尝试上传，Drive 可能已接收。请让原接收 Mac 刷新待接手，核对交接编号 \(marker)。不会再次上传。"
        case .uploaded:
            return "Drive 已确认收到交接 \(marker)。请在原接收 Mac 刷新待接手任务。"
        }
    }
}
