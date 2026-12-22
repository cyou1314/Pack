import Foundation
import XCTest
@testable import PackCore

final class AgentLongTaskPresentationTests: XCTestCase {
    private func sample(_ phase: AgentLongTaskPhase, inFlight: Bool = false,
                        offline: Bool = false, retry: Bool = false, restored: Bool = false,
                        items: [AgentLongTaskItemState] = [.pending]) -> AgentLongTaskSnapshot {
        .init(id: UUID(), title: "Synthetic", profileName: "Synthetic", phase: phase,
              inFlight: inFlight ? UUID() : nil, waitingForNetwork: offline,
              retryAfter: retry ? Date(timeIntervalSince1970: 10) : nil,
              deadline: Date(timeIntervalSince1970: 20), budgetMicrosUSD: 1,
              items: items.map { .init(id: UUID(), source: "synthetic", state: $0) },
              restoredReadOnly: restored)
    }

    func testDistinguishesRunningWaitingAndApproval() {
        XCTAssertEqual(sample(.queued).presentationStatus, .queued)
        XCTAssertEqual(sample(.queued, inFlight: true).presentationStatus, .running)
        XCTAssertEqual(sample(.queued, offline: true).presentationStatus, .waitingForNetwork)
        XCTAssertEqual(sample(.queued, retry: true).presentationStatus, .waitingToRetry)
        XCTAssertEqual(sample(.queued, restored: true).presentationStatus, .needsReview)
        XCTAssertEqual(sample(.paused).presentationStatus, .paused)
        XCTAssertEqual(sample(.paused, restored: true).presentationStatus, .needsReview)
        XCTAssertEqual(sample(.needsReview).presentationStatus, .needsReview)
        XCTAssertEqual(sample(.budget).presentationStatus, .needsBudget)
    }

    func testDoesNotEquateUnknownOrOmittedWithDelivered() {
        XCTAssertEqual(sample(.blocked, inFlight: true).presentationStatus, .unknown)
        XCTAssertEqual(sample(.expired).presentationStatus, .expired)
        XCTAssertEqual(sample(.finished, items: [.completed]).presentationStatus, .delivered)
        XCTAssertEqual(sample(.finished, items: [.completed, .omitted]).presentationStatus, .partiallyDelivered)
        XCTAssertEqual(sample(.finished, items: [.omitted]).presentationStatus, .closedWithoutResults)
        XCTAssertEqual(sample(.finished, items: [.completed, .pending]).presentationStatus, .unknown)
    }

    private func step(_ id: UUID, state: AgentLongTaskItemState) throws -> AgentLongTaskStep {
        let request = AgentChatRequest(messages: [.init(role: .user, text: "synthetic")])
        let approval = try AgentCollaborationRequestApproval(profileID: UUID(), providerID: "openai",
                                                             modelID: "gpt-6.2-sol", request: request)
        return .init(id: id, source: "synthetic", request: request, approval: approval,
                     reservedMicrosUSD: 0, state: state)
    }

    private func record(_ id: UUID, state: AgentExecutionState) -> AgentExecutionRecord {
        .init(executionID: id, profileID: UUID(), budgetScopeID: nil, providerID: "openai",
              modelID: "gpt-6.2-sol", requestFingerprint: "synthetic",
              createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 0),
              state: state, response: nil, failureCode: nil)
    }

    /// A sheet loaded for `job` whose items carry exactly these evidences.
    private func sheet(_ job: AgentLongTaskSnapshot,
                       _ evidences: [AgentLongTaskDelivery.Evidence]) throws -> AgentLongTaskDelivery {
        let items = try zip(job.items, evidences).map { pair -> AgentLongTaskDelivery.Item in
            let (item, evidence) = pair
            return .init(number: 1, step: try step(item.id, state: item.state),
                         record: evidence == .unverified ? nil : record(item.id, state: .completed),
                         charge: nil, compatible: true, active: false, needsReview: false,
                         resultReadable: evidence == .saved)
        }
        return .init(snapshot: job, items: items, model: "gpt-6.2-sol", pricing: "synthetic")
    }

    func testFinishedStatusNeedsACurrentCheckOfEveryResult() throws {
        let job = sample(.finished, items: [.completed, .completed])
        // 未核对：no sheet has been loaded for this task.
        XCTAssertEqual(job.finishedStatus(sheet: nil), .resultsNeedCheck)
        // 未核对：the loaded sheet belongs to another task.
        let other = sample(.finished, items: [.completed, .completed])
        XCTAssertEqual(job.finishedStatus(sheet: try sheet(other, [.saved, .saved])), .resultsNeedCheck)
        // 正常：a current sheet in which every item is a verified saved result.
        XCTAssertEqual(job.finishedStatus(sheet: try sheet(job, [.saved, .saved])), .verified)
        // 记录不符：one item has no matching completed record.
        XCTAssertEqual(job.finishedStatus(sheet: try sheet(job, [.saved, .unverified])), .resultsNeedCheck)
        // 缺失：one result cannot be read or verified.
        XCTAssertEqual(job.finishedStatus(sheet: try sheet(job, [.resultUnavailable, .saved])),
                       .resultsNeedCheck)
        XCTAssertEqual(job.finishedStatus(sheet: try sheet(job, [.resultUnavailable, .resultUnavailable])),
                       .resultsNeedCheck)
        // A task that ended with gaps, and a task that has not finished.
        XCTAssertEqual(sample(.finished, items: [.completed, .omitted]).finishedStatus(sheet: nil), .hasGaps)
        XCTAssertNil(sample(.queued).finishedStatus(sheet: nil))
    }

    func testFinishedStatusWording() {
        XCTAssertEqual(AgentLongTaskFinishedStatus.hasGaps.text, "已结束 · 有缺项")
        XCTAssertEqual(AgentLongTaskFinishedStatus.resultsNeedCheck.text, "执行已结束 · 成果待核对")
        XCTAssertEqual(AgentLongTaskFinishedStatus.verified.text, "已完成 · 成果已核对")
    }

    func testSelectionGateKeepsOutcomesFromAnotherTaskOrGeneration() {
        let a = UUID(), b = UUID()
        var gate = AgentLongTaskSelectionGate()
        gate.select(a)
        let startedOnA = gate.context(for: a)
        // 正常：same task, same generation.
        XCTAssertTrue(gate.accepts(startedOnA))
        // 切换 A → B：an outcome that started on A must not enter B.
        gate.select(b)
        XCTAssertFalse(gate.accepts(startedOnA))
        XCTAssertTrue(gate.accepts(gate.context(for: b)))
        // 来回切换 A → B → A：the same task id is not enough.
        gate.select(a)
        XCTAssertFalse(gate.accepts(startedOnA))
        XCTAssertTrue(gate.accepts(gate.context(for: a)))
        // Selecting the same task again still advances the generation.
        let again = gate.context(for: a)
        gate.select(a)
        XCTAssertFalse(gate.accepts(again))
        // A context for a task that is not selected never matches.
        XCTAssertFalse(gate.accepts(.init(jobID: b, generation: gate.generation)))
        gate.select(nil)
        XCTAssertFalse(gate.accepts(gate.context(for: a)))
    }

    func testOnlyAnUnreadableResultAsksForADeliveryRecheck() {
        XCTAssertTrue(AgentLongTaskError.checkpointUnavailable.requiresDeliveryRecheck)
        let others: [AgentLongTaskError] = [.stateChanged, .storage, .capacity, .invalidInput,
                                            .unavailableProfile, .unavailablePricing,
                                            .budgetOutsideProfile, .dispatchDeferred]
        for error in others { XCTAssertFalse(error.requiresDeliveryRecheck) }
    }
}
