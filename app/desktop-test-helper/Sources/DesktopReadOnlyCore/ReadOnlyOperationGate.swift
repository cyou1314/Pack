import Foundation

package enum DesktopReadOnlyError: Error, Equatable {
    case denied, targetChanged, permissionMissing, limitExceeded, unavailable
}

package enum ReadOnlyAction: String, CaseIterable, Sendable {
    case readAX, captureWindow
}

/// Metadata supplied by the trusted local owner/supervisor, not by a model.
/// AX identifiers are unique synthetic window nonces, never window titles.
package struct FixtureTarget: Equatable, Sendable {
    package static let allowedBundle = "com.cyou.pack.desktop-test-window"
    package let bundleID: String
    package let pid: Int32
    package let launchDate: Date
    package let bundleURL: URL
    package let windowNonce: UUID

    package init(bundleID: String, pid: Int32, launchDate: Date, bundleURL: URL,
                 windowNonce: UUID) throws {
        guard bundleID == Self.allowedBundle, pid > 0, bundleURL.isFileURL,
              bundleURL.pathExtension == "app", launchDate.timeIntervalSince1970.isFinite else {
            throw DesktopReadOnlyError.denied
        }
        self.bundleID = bundleID
        self.pid = pid
        self.launchDate = launchDate
        self.bundleURL = bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        self.windowNonce = windowNonce
    }

    package var axIdentifier: String { Self.accessibilityIdentifier(for: windowNonce) }

    package static func accessibilityIdentifier(for nonce: UUID) -> String {
        "pack-fixture-" + nonce.uuidString.lowercased()
    }
}

package struct OperationBinding: Equatable, Sendable {
    package let sessionID: UUID
    package let executionID: UUID
    package let generation: String
    package let target: FixtureTarget
    package let action: ReadOnlyAction

    package init(sessionID: UUID, executionID: UUID, generation: String,
                 target: FixtureTarget, action: ReadOnlyAction) {
        self.sessionID = sessionID
        self.executionID = executionID
        self.generation = generation
        self.target = target
        self.action = action
    }
}

/// One-shot local guard. A fresh authenticated Hub proof is the responsibility
/// of the trusted supervisor, not a string supplied by an Agent. This library
/// is not yet connected to the supervisor. No real operations are on the CLI.
package final class ReadOnlyOperationGate {
    private let binding: OperationBinding
    private let deadline: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private var consumed = false
    private var stopped = false

    package init(binding: OperationBinding, timeout: Duration,
                 now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }) throws {
        guard binding.generation.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil,
              timeout > .zero, timeout <= .seconds(5) else { throw DesktopReadOnlyError.denied }
        self.binding = binding
        self.now = now
        self.deadline = now() + timeout
    }

    package func begin(_ actual: OperationBinding) throws {
        try assertCurrent(actual)
        guard !consumed else { throw DesktopReadOnlyError.denied }
        consumed = true
    }

    package func assertCurrent(_ actual: OperationBinding) throws {
        guard !stopped, actual == binding, now() < deadline else {
            throw DesktopReadOnlyError.denied
        }
    }

    package func messagingTimeout(for actual: OperationBinding) throws -> Float {
        let remaining = deadline - now()
        guard consumed, !stopped, actual == binding, remaining > .zero else {
            throw DesktopReadOnlyError.denied
        }
        let (seconds, attoseconds) = remaining.components
        return min(0.25, Float(Double(seconds) + Double(attoseconds) / 1e18))
    }

    package func stop() { stopped = true }
}
