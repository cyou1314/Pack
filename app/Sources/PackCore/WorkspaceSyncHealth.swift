import Foundation

/// A per-session status model for synchronization. No network, scheduler, job
/// dispatch or implicit restart. The coordinator owns one per scope, calls stop
/// on sign-out/switch, and supplies monotonic seconds (not device wall time).
package struct WorkspaceSyncHealth {
    package enum Failure: Equatable {
        case network, rateLimited, serviceUnavailable
        case authentication, permission, conflict, invalidData, localStorage, clock, user
    }
    package enum Phase: Equatable {
        case disabled, ready, syncing
        case waiting(reason: Failure, failures: Int, retryAt: TimeInterval)
        case paused(reason: Failure)
    }

    package private(set) var phase: Phase = .disabled
    private var ticket: UUID?
    private var failures = 0
    private var lastTick: TimeInterval?

    package init() {}

    /// Explicit action; re-entering start while backing off cannot bypass a delay.
    package mutating func start() {
        switch phase {
        case .disabled, .paused:
            self = Self()
            phase = .ready
        case .ready, .syncing, .waiting: return
        }
    }

    package mutating func stop() { self = Self() }

    package mutating func pause() {
        guard phase != .disabled else { return }
        ticket = nil
        phase = .paused(reason: .user)
    }

    private mutating func accept(_ now: TimeInterval) -> Bool {
        guard now.isFinite, now >= 0, now >= (lastTick ?? 0) else {
            ticket = nil
            phase = .paused(reason: .clock)
            return false
        }
        lastTick = now
        return true
    }

    /// This is only a synchronization observation ticket, never permission to
    /// execute any task. At most one such observation can be pending.
    package mutating func begin(at now: TimeInterval) -> UUID? {
        switch phase {
        case .ready:
            guard accept(now) else { return nil }
        case .waiting(_, _, let next):
            guard accept(now), now >= next else { return nil }
        default: return nil
        }
        let id = UUID()
        ticket = id
        phase = .syncing
        return id
    }

    package mutating func finish(_ id: UUID, failure: Failure? = nil, at now: TimeInterval,
                                 retryAfter: TimeInterval? = nil) {
        guard ticket == id, accept(now) else { return }
        ticket = nil
        guard let failure else {
            failures = 0
            phase = .ready
            return
        }
        switch failure {
        case .network, .rateLimited, .serviceUnavailable:
            let delays: [TimeInterval] = [15, 30, 60, 120, 240, 300]
            let hint = retryAfter ?? 0
            // Never shorten a server delay. An unusable hint or exhausted
            // allowance requires intervention rather than a tight retry loop.
            guard delays.indices.contains(failures), hint.isFinite, (0...3600).contains(hint) else {
                phase = .paused(reason: failure)
                return
            }
            let next = now + max(delays[failures], hint)
            guard next.isFinite, next > now else {
                phase = .paused(reason: .clock)
                return
            }
            failures += 1
            phase = .waiting(reason: failure, failures: failures, retryAt: next)
        default:
            phase = .paused(reason: failure)
        }
    }
}
