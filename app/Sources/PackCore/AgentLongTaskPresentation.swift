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
