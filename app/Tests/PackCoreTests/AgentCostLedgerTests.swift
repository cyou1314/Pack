import Foundation
import XCTest
@testable import PackCore

final class AgentCostLedgerTests: XCTestCase {
    private func privateDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PackCostLedger-" + UUID().uuidString,
                                   isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        return directory
    }

    private func estimate(_ amount: Int64, version: String = "pricing-v1") -> AgentCostEstimate {
        AgentCostEstimate(inputTokenUpperBound: 100, maxOutputTokens: 100,
                          estimatedMicrosUSD: amount, reservedMicrosUSD: amount,
                          pricingVersion: version)
    }

    func testFailedLedgerWriteBlocksFurtherSpendUntilReopen() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = UUID(), execution = UUID(), profile = UUID()
        let policy = AgentBudgetPolicy.conservativeDefault
        let ledger = try AgentCostLedger(directory: directory)
        try await ledger.reserve(executionID: execution, scopeID: scope, profileID: profile,
                                 estimate: estimate(50_000), policy: policy)
        let file = directory.appendingPathComponent("agent-cost-ledger.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        do {
            try await ledger.settle(executionID: execution, actualMicrosUSD: 10_000)
            XCTFail("unsafe write must fail")
        } catch { XCTAssertEqual(error as? AgentCostLedgerError, .unsafeStorage) }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        do {
            try await ledger.reserve(executionID: UUID(), scopeID: scope, profileID: profile,
                                     estimate: estimate(10_000), policy: policy)
            XCTFail("no new spending after ambiguous persistence failure")
        } catch { XCTAssertEqual(error as? AgentCostLedgerError, .unsafeStorage) }
        let reopened = try AgentCostLedger(directory: directory)
        let rows = await reopened.snapshot(scopeID: scope)
        XCTAssertEqual(rows.first?.state, .reserved)
        XCTAssertEqual(rows.first?.reservedMicrosUSD, 50_000)
    }

    func testReservationSurvivesRestartAndCountsAgainstRunBudget() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = UUID()
        let policy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 100_000, maxRunMicrosUSD: 150_000)
        let first = try AgentCostLedger(directory: directory)
        try await first.reserve(executionID: UUID(), scopeID: scope, profileID: UUID(),
                                estimate: estimate(100_000), policy: policy)

        let reopened = try AgentCostLedger(directory: directory)
        do {
            try await reopened.reserve(executionID: UUID(), scopeID: scope, profileID: UUID(),
                                       estimate: estimate(60_000), policy: policy)
            XCTFail("persisted reservation must count against the run ceiling")
        } catch {
            XCTAssertEqual(error as? AgentCostLedgerError,
                           .runBudgetExceeded(reservedMicrosUSD: 100_000,
                                              requestedMicrosUSD: 60_000,
                                              limitMicrosUSD: 150_000))
        }
    }

    func testUnknownOutcomeRetainsReservationUntilSettled() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try AgentCostLedger(directory: directory)
        let scope = UUID()
        let policy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 100_000, maxRunMicrosUSD: 150_000)
        let execution = UUID()
        try await ledger.reserve(executionID: execution, scopeID: scope, profileID: UUID(),
                                 estimate: estimate(100_000), policy: policy)
        try await ledger.markUnknown(executionID: execution)

        do {
            try await ledger.reserve(executionID: UUID(), scopeID: scope, profileID: UUID(),
                                     estimate: estimate(60_000), policy: policy)
            XCTFail("unknown outcome must retain its reservation")
        } catch {
            XCTAssertEqual(error as? AgentCostLedgerError,
                           .runBudgetExceeded(reservedMicrosUSD: 100_000,
                                              requestedMicrosUSD: 60_000,
                                              limitMicrosUSD: 150_000))
        }

        try await ledger.settle(executionID: execution, actualMicrosUSD: 40_000)
        let rows = await ledger.snapshot(scopeID: scope)
        XCTAssertEqual(rows.first?.state, .settled)
        XCTAssertEqual(rows.first?.actualMicrosUSD, 40_000)
    }

    func testAnotherProfileCannotIncreasePersistedScopeCeiling() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = UUID()
        let strict = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 100_000, maxRunMicrosUSD: 120_000)
        let generous = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 200_000, maxRunMicrosUSD: 500_000)
        let first = try AgentCostLedger(directory: directory)
        let execution = UUID()
        try await first.reserve(executionID: execution, scopeID: scope, profileID: UUID(),
                                estimate: estimate(100_000), policy: strict)
        try await first.markUnknown(executionID: execution)
        let reopened = try AgentCostLedger(directory: directory)
        do {
            try await reopened.reserve(executionID: UUID(), scopeID: scope, profileID: UUID(),
                                       estimate: estimate(30_000), policy: generous)
            XCTFail("another profile must not increase the run ceiling")
        } catch {
            XCTAssertEqual(error as? AgentCostLedgerError,
                           .runBudgetExceeded(reservedMicrosUSD: 100_000,
                                              requestedMicrosUSD: 30_000,
                                              limitMicrosUSD: 120_000))
        }
    }

    func testKnownPreDispatchFailureCanReleaseReservation() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try AgentCostLedger(directory: directory)
        let scope = UUID()
        let policy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 100_000, maxRunMicrosUSD: 100_000)
        let execution = UUID()
        try await ledger.reserve(executionID: execution, scopeID: scope, profileID: UUID(),
                                 estimate: estimate(100_000), policy: policy)
        try await ledger.releaseBeforeDispatch(executionID: execution)
        let rows = await ledger.snapshot(scopeID: scope)
        XCTAssertTrue(rows.isEmpty)
    }

    func testSameExecutionReservationIsIdempotentButConflictsOnChangedEstimate() async throws {
        let directory = try privateDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try AgentCostLedger(directory: directory)
        let execution = UUID()
        let scope = UUID()
        let profile = UUID()
        let policy = try AgentBudgetPolicy(
            maxRequestMicrosUSD: 100_000, maxRunMicrosUSD: 100_000)
        try await ledger.reserve(executionID: execution, scopeID: scope, profileID: profile,
                                 estimate: estimate(50_000), policy: policy)
        try await ledger.reserve(executionID: execution, scopeID: scope, profileID: profile,
                                 estimate: estimate(50_000), policy: policy)
        do {
            try await ledger.reserve(executionID: execution, scopeID: scope, profileID: profile,
                                     estimate: estimate(40_000), policy: policy)
            XCTFail("changed estimate must not reuse an execution reservation")
        } catch {
            XCTAssertEqual(error as? AgentCostLedgerError, .reservationConflict)
        }
    }
}
