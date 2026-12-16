import Foundation
import os

/// Permission to read exactly one frame from an explicitly chosen source.
/// This value type knows nothing about the OS, images, providers or controls.
/// The trusted adapter must associate each delivery with its actual registered
/// source; it must not reconstruct the identity from the requested window.
struct SingleWindowReadScope<Window: Hashable & Sendable> {
    struct Selection: Equatable, Sendable {
        let window: Window
        let sourceID: UUID
        fileprivate let generation = UUID()
    }

    struct Ticket: Equatable, Sendable {
        let selection: Selection
        let requestID: UUID
        let deadline: ContinuousClock.Instant
        fileprivate let id = UUID()
    }

    struct FramePass: Equatable, Sendable {
        fileprivate let ticket: Ticket
        let frameID: UUID
        var deadline: ContinuousClock.Instant { ticket.deadline }

        private enum State: Sendable { case ready, claimed, revoked }
        private let use = OSAllocatedUnfairLock(initialState: State.ready)

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.ticket == rhs.ticket && lhs.frameID == rhs.frameID
        }

        fileprivate init(ticket: Ticket, frameID: UUID) {
            self.ticket = ticket
            self.frameID = frameID
        }

        func claim(window: Window, sourceID: UUID, frameID: UUID, requestID: UUID,
                   now: ContinuousClock.Instant) -> Bool {
            guard now < deadline, admits(window: window, sourceID: sourceID,
                                          frameID: frameID, requestID: requestID) else { return false }
            return use.withLock {
                guard $0 == .ready else { return false }
                $0 = .claimed
                return true
            }
        }

        func canDeliver(at now: ContinuousClock.Instant) -> Bool {
            now < deadline && use.withLock { $0 == .claimed }
        }

        fileprivate func revoke() { use.withLock { $0 = .revoked } }

        func admits(window: Window, sourceID: UUID, frameID: UUID, requestID: UUID) -> Bool {
            ticket.selection.window == window && ticket.selection.sourceID == sourceID
                && self.frameID == frameID && ticket.requestID == requestID
        }
    }

    enum Finish: Equatable { case publish, expired, ignored }

    private enum Active {
        case waiting(Ticket)
        case recognizing(FramePass)

        var ticket: Ticket {
            switch self {
            case .waiting(let ticket): return ticket
            case .recognizing(let pass): return pass.ticket
            }
        }
    }

    private(set) var selected: Selection?
    private var active: Active?

    mutating func choose(_ window: Window, sourceID: UUID) {
        clear()
        selected = Selection(window: window, sourceID: sourceID)
    }

    mutating func clear() {
        selected = nil
        cancelRequest()
    }

    /// User changed their question without changing source.
    mutating func cancelRequest() {
        if case .some(.recognizing(let pass)) = active { pass.revoke() }
        active = nil
    }

    mutating func start(requestID: UUID, now: ContinuousClock.Instant) -> Ticket? {
        guard active == nil, let selected else { return nil }
        let ticket = Ticket(selection: selected, requestID: requestID, deadline: now.advanced(by: .seconds(8)))
        active = .waiting(ticket)
        return ticket
    }

    /// An old callback cannot invalidate a newer attempt. A delivery bearing the
    /// current ticket but from the wrong source invalidates this selection.
    mutating func accept(_ ticket: Ticket, actualWindow: Window, sourceID: UUID,
                         frameID: UUID, now: ContinuousClock.Instant) -> FramePass? {
        guard case .some(.waiting(let expected)) = active, ticket == expected else { return nil }
        guard now < ticket.deadline, ticket.selection == selected,
              ticket.selection.window == actualWindow, ticket.selection.sourceID == sourceID else {
            clear()
            return nil
        }
        let pass = FramePass(ticket: ticket, frameID: frameID)
        active = .recognizing(pass)
        return pass
    }

    /// Separately check the active pass before showing even a positive result.
    /// The pass is consumed regardless of whether the local engine found text.
    mutating func finish(_ pass: FramePass, now: ContinuousClock.Instant) -> Finish {
        guard case .some(.recognizing(let expected)) = active, pass == expected else { return .ignored }
        guard now < pass.ticket.deadline else {
            clear()
            return .expired
        }
        guard pass.canDeliver(at: now) else { return .ignored }
        cancelRequest()
        return .publish
    }

    @discardableResult
    mutating func expire(_ ticket: Ticket, now: ContinuousClock.Instant) -> Bool {
        guard now >= ticket.deadline else { return false }
        return deny(ticket)
    }

    @discardableResult
    mutating func deny(_ ticket: Ticket) -> Bool {
        guard active?.ticket == ticket else { return false }
        clear()
        return true
    }
}
