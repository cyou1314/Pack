import CryptoKit
import Foundation

/// Adapter boundary, not a production service. A future authenticated transport
/// must independently authorize writers and provision a pinned verification key
/// for this scope. Never use a key supplied in the reply or trust a Drive timestamp.
/// Directory metadata cannot authorize a job, a handoff or credential access.
@MainActor
package final class WorkspaceDeviceTransport {
    package typealias Directory = WorkspaceDeviceDirectory
    package typealias Event = Directory.Event
    package enum Problem: Error, Equatable { case busy, inactive, invalid }

    package struct Request: Codable, Equatable {
        package let challenge: UUID
        package let partition: Data
        package let mutation: Event? // nil is a read
    }

    package struct Observation: Codable {
        package let event: Event
        package let accepted: Date

        package init(event: Event, accepted: Date) {
            self.event = event
            self.accepted = accepted
        }
    }

    package struct Receipt: Codable {
        package let request: Request
        package let serverNow: Date
        package let observations: [Observation]

        package init(request: Request, serverNow: Date, observations: [Observation]) {
            self.request = request
            self.serverNow = serverNow
            self.observations = observations
        }

        // Verify the received bytes directly; do not round-trip JSON to sign.
        package static func signatureInput(_ bytes: Data) -> Data {
            Data("PackWorkspaceDeviceReceipt/v1\0".utf8) + bytes
        }
    }

    package struct Signed {
        package let payload: Data
        package let signature: Data

        package init(payload: Data, signature: Data) {
            self.payload = payload
            self.signature = signature
        }
    }

    private let directory: Directory
    private let pinned: Curve25519.Signing.PublicKey
    private let now: () -> TimeInterval
    private let exchange: @MainActor (Request) async throws -> Signed
    private var pending: UUID?
    private var registration: Event?

    /// now must be a continuous monotonic time in seconds, including sleep.
    /// Supply locally protected atomic storage; checkpoint is never transmitted.
    package init(scope: Directory.Scope, checkpoint: Data? = nil, save: @escaping (Data) throws -> Void,
                 pinned: Curve25519.Signing.PublicKey, now: @escaping () -> TimeInterval,
                 exchange: @escaping @MainActor (Request) async throws -> Signed) throws {
        directory = try Directory(scope: scope, checkpoint: checkpoint, save: save)
        self.pinned = pinned
        self.now = now
        self.exchange = exchange
    }

    package var devices: [Directory.Device] { directory.devices(at: now()) }

    package func stop() {
        pending = nil
        registration = nil
        directory.stop()
    }

    package func optIn(alias: String) async throws {
        guard pending == nil else { throw Problem.busy }
        let event = try directory.optIn(alias: alias)
        registration = event
        try await send(event)
    }

    package func refresh() async throws { try await send(nil) }

    package func heartbeat() async throws {
        guard pending == nil else { throw Problem.busy }
        try await send(directory.heartbeat())
    }

    /// Local removal takes effect even on loss. Repeating an explicit removal
    /// can resend that single idempotent tombstone, never a global revocation.
    package func removePeer(_ id: UUID) async throws {
        guard pending == nil else { throw Problem.busy }
        guard let registration, id != registration.id else { throw Problem.invalid }
        try await send(directory.remove(id))
    }

    private func send(_ event: Event?) async throws {
        guard pending == nil else { throw Problem.busy }
        guard let epoch = directory.session, let registration else { throw Problem.inactive }
        try Task.checkCancellation()
        let request = Request(challenge: UUID(), partition: registration.partition, mutation: event)
        pending = request.challenge
        defer { if pending == request.challenge { pending = nil } }
        let start = now()
        let signed = try await exchange(request)
        let end = now()
        try Task.checkCancellation()
        guard pending == request.challenge, directory.session == epoch else { throw Problem.inactive }
        guard signed.payload.count <= 256 * 1024, signed.signature.count == 64,
              pinned.isValidSignature(signed.signature, for: Receipt.signatureInput(signed.payload)),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: signed.payload),
              receipt.request == request, receipt.observations.count <= 512 else { throw Problem.invalid }

        // Require self-contained per-device observations: registration + optional
        // heartbeat OR one terminal removal. Validate before applying any row.
        var listed = Set<UUID>(), beats = Set<UUID>(), removed = Set<UUID>()
        for sample in receipt.observations {
            let row = sample.event
            guard row.partition == request.partition else { throw Problem.invalid }
            switch row.kind {
            case .register:
                guard row.sequence == 1, listed.insert(row.id).inserted else { throw Problem.invalid }
            case .heartbeat:
                guard row.sequence > 1, beats.insert(row.id).inserted else { throw Problem.invalid }
            case .remove:
                guard row.sequence == 0, removed.insert(row.id).inserted else { throw Problem.invalid }
            }
        }
        guard beats.isSubset(of: listed), removed.isDisjoint(with: listed),
              listed.count + removed.count <= 256 else { throw Problem.invalid }
        if let ownRemoval = receipt.observations.first(where: {
            $0.event.id == registration.id && $0.event.kind == .remove
        }) {
            try directory.receive(ownRemoval.event, session: epoch)
            self.registration = nil
            return
        }
        if let event, !receipt.observations.contains(where: { $0.event == event }) { throw Problem.invalid }
        for kind in [Event.Kind.remove, .register, .heartbeat] {
            for sample in receipt.observations where sample.event.kind == kind {
                let timing = Directory.Timing(serverAccepted: sample.accepted, serverNow: receipt.serverNow,
                                              requestedAt: start, receivedAt: end)
                try directory.receive(sample.event, session: epoch, timing: timing)
            }
        }
    }
}
