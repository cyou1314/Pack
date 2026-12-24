import Foundation
import XCTest
@testable import DesktopReadOnlyCore

final class ReadOnlyGateTests: XCTestCase {
    private func target(nonce: UUID = UUID()) throws -> FixtureTarget {
        try FixtureTarget(bundleID: FixtureTarget.allowedBundle, pid: 42,
            launchDate: Date(timeIntervalSince1970: 100), bundleURL: URL(fileURLWithPath: "/tmp/Fixture.app"),
            windowNonce: nonce)
    }

    private func binding(target: FixtureTarget, generation: String = String(repeating: "a", count: 32),
                         action: ReadOnlyAction = .readAX) -> OperationBinding {
        OperationBinding(sessionID: UUID(), executionID: UUID(), generation: generation,
                         target: target, action: action)
    }

    func testArbitraryAppAndInvalidPIDAreDenied() throws {
        for (app, pid): (String, Int32) in [("com.apple.Safari", 42), (FixtureTarget.allowedBundle, 0)] {
            XCTAssertThrowsError(try FixtureTarget(bundleID: app, pid: pid,
                launchDate: Date(), bundleURL: URL(fileURLWithPath: "/tmp/Fixture.app"),
                windowNonce: UUID()))
        }
        XCTAssertFalse(ReadOnlyAction.allCases.map(\.rawValue).contains("click"))
    }

    func testOperationBindsAllFieldsAndRejectsReplay() throws {
        let b = binding(target: try target())
        let gate = try ReadOnlyOperationGate(binding: b, timeout: .seconds(1))
        let wrongWindow = OperationBinding(sessionID: b.sessionID, executionID: b.executionID,
            generation: b.generation, target: try target(), action: b.action)
        let wrongGeneration = OperationBinding(sessionID: b.sessionID, executionID: b.executionID,
            generation: String(repeating: "b", count: 32), target: b.target, action: b.action)
        let wrongOperation = OperationBinding(sessionID: b.sessionID, executionID: UUID(),
            generation: b.generation, target: b.target, action: b.action)
        let wrongSession = OperationBinding(sessionID: UUID(), executionID: b.executionID,
            generation: b.generation, target: b.target, action: b.action)
        let wrongAction = OperationBinding(sessionID: b.sessionID, executionID: b.executionID,
            generation: b.generation, target: b.target, action: .captureWindow)
        for other in [wrongWindow, wrongGeneration, wrongOperation, wrongSession, wrongAction] {
            XCTAssertThrowsError(try gate.begin(other))
        }
        try gate.begin(b)
        try gate.assertCurrent(b)
        XCTAssertThrowsError(try gate.begin(b))
        gate.stop()
        XCTAssertThrowsError(try gate.assertCurrent(b))
    }

    func testDeadlineIsMonotonicAndBounded() throws {
        let b = binding(target: try target())
        let invalid = binding(target: b.target, generation: "invalid")
        XCTAssertThrowsError(try ReadOnlyOperationGate(binding: invalid, timeout: .seconds(1)))
        XCTAssertThrowsError(try ReadOnlyOperationGate(binding: b, timeout: .seconds(6)))
        var now = ContinuousClock.now
        let gate = try ReadOnlyOperationGate(binding: b, timeout: .seconds(1), now: { now })
        try gate.begin(b)
        now += .seconds(1)
        XCTAssertThrowsError(try gate.assertCurrent(b))
    }

    func testAXMessagingBudgetRequiresAnAdmittedOperationAndShrinksAtDeadline() throws {
        let b = binding(target: try target())
        var now = ContinuousClock.now
        let gate = try ReadOnlyOperationGate(binding: b, timeout: .seconds(1), now: { now })
        XCTAssertThrowsError(try gate.messagingTimeout(for: b))
        try gate.begin(b)
        XCTAssertEqual(try gate.messagingTimeout(for: b), 0.25)
        now += .milliseconds(950)
        XCTAssertEqual(try gate.messagingTimeout(for: b), 0.05, accuracy: 0.0001)
        now += .milliseconds(50)
        XCTAssertThrowsError(try gate.messagingTimeout(for: b))
    }
}
