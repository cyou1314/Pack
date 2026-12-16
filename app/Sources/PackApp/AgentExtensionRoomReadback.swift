import PackCore

/// A cached room pin must not become a statement about the current room
/// after disconnect or an unacknowledged write. Pure readback UI state only.
struct AgentExtensionRoomReadback {
    enum Summary: Equatable {
        case unread
        case awaitingWriteReceipt
        case verified(AgentRoomExtension?)

        var canManage: Bool {
            if case .verified = self { return true }
            return false
        }

        var label: String {
            switch self {
            case .unread: return "房间状态：未核对"
            case .awaitingWriteReceipt: return "房间状态：变更回执待核对"
            case .verified(let release):
                guard let reference = release?.activeReference else { return "房间状态：已核对，未启用" }
                let head = reference.split(separator: "@", maxSplits: 1).first
                let version = head?.split(separator: ":").last.map { String($0) } ?? "?"
                return "房间状态：已核对，使用 v\(version)"
            }
        }
    }

    private var mayHaveCommitted = false
    private var verifiedScope: AgentExtensionSubmissionScope?
    private var observed: [AgentRoomExtension] = []

    mutating func beginWrite() {
        mayHaveCommitted = true
        forgetObservation()
    }

    mutating func forgetObservation() {
        verifiedScope = nil
        observed = []
    }

    // A failed/stale refresh does not resolve an uncertain write. An
    // observation belongs to the specific Hub/owner/room it came from.
    @discardableResult
    mutating func acceptMatchedObservation(_ observed: AgentExtensionSubmissionScope,
                                           current: AgentExtensionSubmissionScope?,
                                           releases: [AgentRoomExtension]) -> Bool {
        guard observed.isValid, observed == current else { return false }
        mayHaveCommitted = false
        verifiedScope = observed
        self.observed = releases
        return true
    }

    func records(current: AgentExtensionSubmissionScope?) -> [AgentRoomExtension] {
        guard !mayHaveCommitted, let current, current == verifiedScope else { return [] }
        return observed
    }

    func summary(current: AgentExtensionSubmissionScope?, family: String? = nil) -> Summary {
        if mayHaveCommitted { return .awaitingWriteReceipt }
        guard let current, current == verifiedScope else { return .unread }
        return .verified(observed.first { $0.familyKey == family })
    }
}
