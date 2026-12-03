import Foundation
import XCTest
@testable import PackCore

private actor LocalDispatchProbe {
    private var active = 0
    private var peak = 0
    private var finished: Set<UUID> = []
    private var requests: [UUID: AgentChatRequest] = [:]
    private var overlapViolation = false
    private var activeProfiles: Set<UUID> = []
    private let required: [UUID: Set<UUID>]

    init(required: [UUID: Set<UUID>] = [:]) { self.required = required }

    func execute(_ request: AgentChatRequest, profile: UUID, id: UUID) async throws -> AgentChatResponse {
        requests[id] = request
        if !(required[id] ?? []).isSubset(of: finished) ||
            !activeProfiles.insert(profile).inserted {
            overlapViolation = true
        }
        active += 1
        peak = max(peak, active)
        defer {
            active -= 1
            activeProfiles.remove(profile)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        finished.insert(id)
        return AgentChatResponse(providerID: "fixture", modelID: "fixture",
                                 text: "private-" + id.uuidString,
                                 usage: .init(inputTokens: nil, outputTokens: nil),
                                 requestID: nil)
    }

    func stats() -> (Int, Bool, [UUID: AgentChatRequest]) {
        (peak, overlapViolation, requests)
    }
}

final class AgentLocalDispatcherTests: XCTestCase {
    private func step(_ id: UUID, profile: UUID = UUID(),
                      dependencies: Set<UUID> = [], grants: Set<UUID> = []) -> AgentLocalDispatchStep {
        AgentLocalDispatchStep(
            executionID: id, profileID: profile,
            request: AgentChatRequest(messages: [.init(role: .user, text: "work")]),
            dependencies: dependencies, allowedDependencyOutputs: grants)
    }

    private func plan(_ steps: [AgentLocalDispatchStep], width: Int = 2,
                      deadline: Date = Date().addingTimeInterval(10)) -> AgentLocalDispatchPlan {
        .init(scopeID: UUID(), maxRunMicrosUSD: 10_000,
              maxParallel: width, deadline: deadline, steps: steps)
    }

    func testParallelDependenciesAndExplicitOutputGrants() async throws {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let probe = LocalDispatchProbe(required: [c: [a, b], d: [a]])
        let dispatcher = AgentLocalDispatcher { request, profile, id, _, _ in
            try await probe.execute(request, profile: profile, id: id)
        }
        let result = try await dispatcher.run(plan([
            step(a), step(b),
            step(c, dependencies: [a, b], grants: [a]),
            step(d, dependencies: [a])
        ]))
        XCTAssertEqual(result.count, 4)
        let (peak, violation, requests) = await probe.stats()
        XCTAssertEqual(peak, 2)
        XCTAssertFalse(violation)
        let cText = requests[c]?.messages.map(\.text).joined() ?? ""
        XCTAssertTrue(cText.contains("private-" + a.uuidString))
        XCTAssertFalse(cText.contains("private-" + b.uuidString))
        XCTAssertEqual(requests[d]?.messages.count, 1)
    }

    func testSameProfileNeverRunsConcurrentlyWithinPlan() async throws {
        let profile = UUID()
        let probe = LocalDispatchProbe()
        let dispatcher = AgentLocalDispatcher { request, profile, id, _, _ in
            try await probe.execute(request, profile: profile, id: id)
        }
        _ = try await dispatcher.run(plan([
            step(UUID(), profile: profile), step(UUID(), profile: profile)
        ]))
        let (peak, violation, _) = await probe.stats()
        XCTAssertEqual(peak, 1)
        XCTAssertFalse(violation)
    }

    func testInvalidCycleAndUnauthorizedGrantNeverDispatch() async throws {
        let a = UUID(), b = UUID(), c = UUID()
        let probe = LocalDispatchProbe()
        let dispatcher = AgentLocalDispatcher { request, profile, id, _, _ in
            try await probe.execute(request, profile: profile, id: id)
        }
        for steps in [[step(c), step(a, dependencies: [b]), step(b, dependencies: [a])],
                      [step(a), step(b, grants: [a])]] {
            do {
                _ = try await dispatcher.run(plan(steps))
                XCTFail("invalid plan must not dispatch")
            } catch {
                XCTAssertEqual(error as? AgentLocalDispatchError, .invalidPlan)
            }
        }
        let (_, _, requests) = await probe.stats()
        XCTAssertTrue(requests.isEmpty)
    }

    func testDeadlineCancelsRunningChildAndBlocksDependent() async throws {
        let a = UUID(), b = UUID()
        let probe = LocalDispatchProbe()
        let dispatcher = AgentLocalDispatcher { request, profile, id, _, _ in
            try await probe.execute(request, profile: profile, id: id)
        }
        do {
            _ = try await dispatcher.run(plan(
                [step(a), step(b, dependencies: [a])],
                deadline: Date().addingTimeInterval(0.02)))
            XCTFail("deadline must stop dependent dispatch")
        } catch {
            XCTAssertEqual(error as? AgentLocalDispatchError, .deadlineExceeded)
        }
        let (_, _, requests) = await probe.stats()
        XCTAssertNil(requests[b])
    }
}
