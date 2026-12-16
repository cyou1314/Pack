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
}

enum FreefallDeploymentService {
    static func afterExplicitClick(cancellation: FreefallDeploymentCancellation) -> FreefallDeploymentOutcome {
        guard FreefallDeploymentPin.ReleaseGate.isEnabled else { return .waitingForNativeAcceptance }
        let pin = FreefallDeploymentPin.auditedRelease
        let io = FreefallNativeDeployment(cancelled: { cancellation.isCancelled })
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
            default: return .notInstalled
            }
        }
    }
}
