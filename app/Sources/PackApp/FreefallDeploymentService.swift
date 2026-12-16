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

enum FreefallDeploymentOutcome: Sendable {
    case waitingForNativeAcceptance, installed, installedCleanupPending
    case existingInstall, cancelled, notInstalled, cleanupPending, unableToConfirmInstall

    var blocksRetry: Bool {
        switch self {
        case .cleanupPending, .unableToConfirmInstall, .installedCleanupPending: true
        default: false
        }
    }
}

final class FreefallDeploymentInterlock: @unchecked Sendable {
    private let lock = NSLock()
    private enum State: Equatable { case idle, active, hold }
    private var state: State = .idle

    func tryStart() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .idle else { return false }
        state = .active
        return true
    }

    func finish(as outcome: FreefallDeploymentOutcome) {
        lock.lock()
        defer { lock.unlock() }
        guard state == .active else { return }
        state = outcome.blocksRetry ? .hold : .idle
    }
}

enum FreefallDeploymentService {
    private static let interlock = FreefallDeploymentInterlock()

    static func afterExplicitClick(cancellation: FreefallDeploymentCancellation) -> FreefallDeploymentOutcome {
        guard FreefallDeploymentPin.ReleaseGate.isEnabled, FreefallDeploymentPin.ReleaseGate.supportsThisHost
        else { return .waitingForNativeAcceptance }
        guard interlock.tryStart() else { return .cleanupPending }
        let outcome = perform(cancellation: cancellation)
        interlock.finish(as: outcome)
        return outcome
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
            case FreefallDeploymentError.previousStageNeedsAttention: return .cleanupPending
            default: return .notInstalled
            }
        }
    }
}
