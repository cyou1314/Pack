import Foundation

final class FreefallDeploymentCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

enum FreefallDeploymentOutcome: Equatable, Sendable {
    case waitingForNativeAcceptance, installed, installedCleanupPending
    case existingInstall, cancelled, notInstalled, cleanupPending, unableToConfirmInstall
    case anotherWindowActive, previousStageNeedsAttention

    // Busy is a snapshot, not evidence of failed cleanup. Require a fresh
    // detection in this pane, but do not turn it into a process-wide hold.
    var requiresRecheckOrReview: Bool {
        self == .anotherWindowActive || blocksRetry
    }

    var blocksRetry: Bool {
        switch self {
        case .cleanupPending, .unableToConfirmInstall, .installedCleanupPending, .previousStageNeedsAttention: true
        default: false
        }
    }
}

final class FreefallDeploymentInterlock: @unchecked Sendable {
    private let lock = NSLock()
    // nil means idle. The active marker can only be installed by the
    // successful claimant, never by a losing window or a status refresh.
    private var blocker: FreefallDeploymentOutcome?

    private func claimOrObserveBlocker() -> FreefallDeploymentOutcome? {
        lock.lock()
        defer { lock.unlock() }
        if let blocker { return blocker }
        blocker = .anotherWindowActive
        return nil
    }

    func performIfAvailable(_ action: () -> FreefallDeploymentOutcome) -> FreefallDeploymentOutcome {
        if let observed = claimOrObserveBlocker() { return observed }
        // No lock held during work. Only the winner can finish this claim.
        let outcome = action()
        lock.lock()
        blocker = outcome.blocksRetry ? outcome : nil
        lock.unlock()
        return outcome
    }

    /// Called only after a fresh detection. A refresh never claims a slot,
    /// releases a hold, starts work or changes the on-disk stage.
    func afterDetection(previous: FreefallDeploymentOutcome?) -> FreefallDeploymentOutcome? {
        lock.lock()
        defer { lock.unlock() }
        if let blocker { return blocker }
        return previous == .anotherWindowActive ? nil : previous
    }
}

enum FreefallDeploymentService {
    private static let interlock = FreefallDeploymentInterlock()

    static func afterDetection(previous: FreefallDeploymentOutcome?) -> FreefallDeploymentOutcome? {
        interlock.afterDetection(previous: previous)
    }

    static func afterExplicitClick(cancellation: FreefallDeploymentCancellation) -> FreefallDeploymentOutcome {
        guard FreefallDeploymentPin.ReleaseGate.isEnabled, FreefallDeploymentPin.ReleaseGate.supportsThisHost
        else { return .waitingForNativeAcceptance }
        return interlock.performIfAvailable { perform(cancellation: cancellation) }
    }

    private static func perform(cancellation: FreefallDeploymentCancellation) -> FreefallDeploymentOutcome {
        let pin = FreefallDeploymentPin.auditedRelease
        guard let io = try? FreefallNativeDeployment(cancelled: { cancellation.isCancelled }) else {
            return .waitingForNativeAcceptance
        }
        do {
            try FreefallDeploymentTransaction.run(
                confirmed: .init(version: pin.version, destination: FreefallDeploymentPin.destinationLabel, appWillNotOpen: true),
                pin: pin, io: io, isCancelled: { cancellation.isCancelled }
            )
            return io.cleanupNeedsAttention ? .installedCleanupPending : .installed
        } catch FreefallDeploymentError.committedButUnverified {
            return .unableToConfirmInstall
        } catch {
            io.tidyAfterEarlyFailure()
            if io.cleanupNeedsAttention { return .cleanupPending }
            switch error {
            case FreefallDeploymentError.targetExists: return .existingInstall
            case FreefallDeploymentError.cancelled: return .cancelled
            case FreefallDeploymentError.previousStageNeedsAttention: return .previousStageNeedsAttention
            default: return .notInstalled
            }
        }
    }
}
