import Foundation

// A display-only status derived from the existing queue. Do not use this
// projection to authorize execution, retries, spending or delivery.
package enum AgentLongTaskPresentationStatus: Equatable, Sendable {
    case queued, waitingForNetwork, waitingToRetry, paused, running
    case needsReview, needsBudget, unknown, expired
    case delivered, partiallyDelivered, closedWithoutResults
}

extension AgentLongTaskSnapshot {
    package var presentationStatus: AgentLongTaskPresentationStatus {
        switch phase {
        case .blocked:
            // A blocked queue may have lost storage or a dispatch outcome.
            // It cannot attest to failure or permission to send again.
            return .unknown
        case .needsReview: return .needsReview
        case .budget: return .needsBudget
        case .paused: return restoredReadOnly ? .needsReview : .paused
        case .expired: return .expired
        case .queued:
            if restoredReadOnly { return .needsReview }
            if inFlight != nil { return .running }
            if waitingForNetwork { return .waitingForNetwork }
            if retryAfter != nil { return .waitingToRetry }
            return .queued
        case .finished:
            guard !items.contains(where: { $0.state == .pending }) else { return .unknown }
            if completed == 0 { return .closedWithoutResults }
            return omitted == 0 ? .delivered : .partiallyDelivered
        }
    }
}

// MARK: - Finished-task wording

/// What the interface may claim about a finished long task. The queue record
/// alone never proves a result: only a delivery sheet that was loaded for
/// that exact snapshot, and in which every item is a verified saved result,
/// may be shown as verified.
package enum AgentLongTaskFinishedStatus: Equatable, Sendable {
    /// The task ended without every item completed.
    case hasGaps
    /// Execution ended, but the results have not been checked, or a check
    /// found a record that does not match, or a result that cannot be read.
    case resultsNeedCheck
    /// A current check confirmed that every item is a verified saved result.
    case verified

    package var text: String {
        switch self {
        case .hasGaps: return "已结束 · 有缺项"
        case .resultsNeedCheck: return "执行已结束 · 成果待核对"
        case .verified: return "已完成 · 成果已核对"
        }
    }
}

extension AgentLongTaskSnapshot {
    /// `nil` while the task has not finished. A sheet that was not loaded, or
    /// that belongs to another snapshot, counts as unchecked, so an unchecked
    /// task is never presented as completed. This projection reads nothing
    /// and authorizes nothing.
    package func finishedStatus(sheet: AgentLongTaskDelivery?) -> AgentLongTaskFinishedStatus? {
        guard phase == .finished else { return nil }
        guard completed == items.count else { return .hasGaps }
        guard let sheet, sheet.snapshot == self, !sheet.items.isEmpty,
              sheet.items.allSatisfy({ $0.evidence == .saved }) else { return .resultsNeedCheck }
        return .verified
    }
}

// MARK: - Selection generation for asynchronous operations

/// The task and the selection generation an asynchronous operation started
/// in. Its outcome may only enter the interface while both still match.
package struct AgentLongTaskOperationContext: Equatable, Sendable {
    package let jobID: UUID
    package let generation: UInt64

    package init(jobID: UUID, generation: UInt64) {
        self.jobID = jobID
        self.generation = generation
    }
}

/// Tracks which task the interface shows and how often the selection changed.
/// The generation advances on every change, including A → B → A, so an
/// operation started before a switch can never be mistaken for one that
/// belongs to the task the user is looking at now.
package struct AgentLongTaskSelectionGate: Equatable, Sendable {
    package private(set) var jobID: UUID?
    package private(set) var generation: UInt64

    package init(jobID: UUID? = nil, generation: UInt64 = 0) {
        self.jobID = jobID
        self.generation = generation
    }

    package mutating func select(_ id: UUID?) {
        jobID = id
        generation &+= 1
    }

    /// The context an operation on `id` must capture when it starts.
    package func context(for id: UUID) -> AgentLongTaskOperationContext {
        .init(jobID: id, generation: generation)
    }

    /// Whether an outcome captured in `context` still belongs to the
    /// interface as it is now.
    package func accepts(_ context: AgentLongTaskOperationContext) -> Bool {
        jobID == context.jobID && generation == context.generation
    }
}

extension AgentLongTaskError {
    /// A stored result could not be read or verified, so the delivery state
    /// on screen is out of date and has to be read again before it is shown.
    /// Display-only: nothing is retried, dispatched, released or changed.
    package var requiresDeliveryRecheck: Bool { self == .checkpointUnavailable }
}
