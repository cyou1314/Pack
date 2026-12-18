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
}
