#if PACK_CODEX_BUTTON_OFFLINE_FIXTURE
import Foundation

// This fixture type and the only way to install it are compiled out of normal
// builds. It holds no credentials, transport handles, launchers or settings.
struct AgentWorkspaceOfflineCodexFixture: Sendable {
    enum Rejection: Error, Equatable { case unavailable, approvalChanged }

    struct Scope: Equatable, Sendable {
        let hubStoreID: UUID
        let hubURL: String
        let runID: UUID
        let roomID: Int
        let sourceMessageID: Int
        let ownerID: Int
        let taskID: Int
        let stepKey: String
        let memberID: Int
        let profileID: UUID
    }

    struct Source: Equatable, Sendable {
        let scope: Scope
        let snapshotV1: String
        let finalBytes: Data
        let checkedAt: Date

        var valid: Bool {
            snapshotV1.utf8.count == 64 && snapshotV1.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            } && !finalBytes.isEmpty && finalBytes.count <= 16_384 && !finalBytes.contains(0)
        }
    }

    struct OwnerReviewed: Sendable {
        let source: Source
        let maxOutputTokens: Int
        let timeoutSeconds: TimeInterval
        let confirmedAt: Date
    }

    // Only an in-process fixed-marker test ability can be supplied. Never
    // return a result to the real button's publication/UI pipeline.
    typealias Fake = @Sendable () async throws -> Void
    var enabled: Bool = false
    var approval: OwnerReviewed? = nil
    var current: Source? = nil
    var fake: Fake? = nil

    func checkAndRun(_ review: AgentCollaborationReview, now: Date = Date()) async throws {
        guard enabled, let fake, let approval, let current else { throw Rejection.unavailable }
        let p = review.preview
        let anchor = approval.source
        let s = anchor.scope
        guard anchor.valid, current.valid, current.scope == s,
              current.snapshotV1 == anchor.snapshotV1, current.finalBytes == anchor.finalBytes,
              s.roomID > 0, s.ownerID > 0, s.sourceMessageID > 0, s.taskID > 0, s.memberID > 0,
              !s.stepKey.isEmpty,
              (0..<60).contains(now.timeIntervalSince(approval.confirmedAt)),
              (0...5).contains(now.timeIntervalSince(current.checkedAt)),
              (0...5).contains(approval.confirmedAt.timeIntervalSince(anchor.checkedAt)),
              p.hubURL == s.hubURL, p.runID == s.runID, p.roomID == s.roomID,
              p.sourceMessageID == s.sourceMessageID, p.ownerID == s.ownerID,
              p.status == "active", p.mode == "focus", p.callsUsed == 0, p.maxCalls == 1,
              p.deadline > now, p.workflowRef == nil, p.revisionOf == nil,
              p.publicationMessageID == nil, !p.returnedForRevision,
              p.steps.count == 1, review.steps.count == 1,
              let task = p.steps.first, let displayed = review.steps.first,
              task.key == s.stepKey, task.taskID == s.taskID, task.memberID == s.memberID,
              task.role == "answer", task.status == "pending", task.after.isEmpty,
              displayed.key == s.stepKey, displayed.memberID == s.memberID,
              displayed.profileID == s.profileID,
              displayed.providerID == "pack-offline-fixture", displayed.modelID == "gpt-6.2-sol",
              displayed.allowedDependencyOutputs.isEmpty,
              displayed.request.collaborationSkillDigest == nil, displayed.request.approvedPricing == nil,
              displayed.request.messages.count == 1,
              displayed.request.maxOutputTokens == approval.maxOutputTokens,
              displayed.request.timeoutSeconds == approval.timeoutSeconds,
              let message = displayed.request.messages.first, message.role == .user,
              Data(message.text.utf8) == anchor.finalBytes
        else { throw Rejection.approvalChanged }
        try Task.checkCancellation()
        try await fake()
    }
}
#endif
