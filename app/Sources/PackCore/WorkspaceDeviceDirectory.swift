import CryptoKit
import Foundation

/// Serialized by the owning coordinator. This is neither device authentication
/// nor a lease. Only pass events from a verified, partition-bound transport.
/// The checkpoint (including aliases) belongs to this installation ONLY; never
/// put it in a workspace export. Only Event is suitable for the transport.
package final class WorkspaceDeviceDirectory {
    package enum Problem: Error, Equatable { case invalid, scope, inactive, registrationRequired, limit, storage }

    package struct Scope: Equatable {
        fileprivate let digest: Data

        package init(vault: UUID, account: String, workspace: String) throws {
            var material = Data("pack-device-v1".utf8)
            for part in [vault.uuidString, account, workspace] {
                guard !part.isEmpty, part.utf8.count <= 512,
                      part.trimmingCharacters(in: .whitespacesAndNewlines) == part,
                      part.rangeOfCharacter(from: .controlCharacters) == nil else { throw Problem.invalid }
                material.append(Data("|\(part.utf8.count):".utf8))
                material.append(Data(part.utf8))
            }
            digest = Data(SHA256.hash(data: material))
        }
    }

    package struct Event: Codable, Equatable {
        package enum Kind: String, Codable { case register, heartbeat, remove }
        package let partition: Data
        package let id: UUID
        package let kind: Kind
        package let sequence: UInt64
    }

    /// Both dates must come from the same trusted service (not a device file
    /// timestamp). Include the full local monotonic round trip in the age bound.
    /// No server clock? Omit timing: registration still works, presence does not.
    package struct Timing {
        let serverAccepted: Date
        let serverNow: Date
        let requestedAt: TimeInterval
        let receivedAt: TimeInterval

        package init(serverAccepted: Date, serverNow: Date, requestedAt: TimeInterval, receivedAt: TimeInterval) {
            self.serverAccepted = serverAccepted
            self.serverNow = serverNow
            self.requestedAt = requestedAt
            self.receivedAt = receivedAt
        }

        func fresh(at now: TimeInterval) -> Bool {
            let age = serverNow.timeIntervalSince(serverAccepted)
            guard requestedAt.isFinite, requestedAt >= 0, receivedAt >= requestedAt,
                  now.isFinite, now >= receivedAt, age.isFinite, age >= 0 else { return false }
            return age + (now - requestedAt) < 120
        }
    }

    package enum Membership: String, Codable { case pending, registered, removed }
    package enum Presence: Equatable { case online, unknown }
    package struct Device: Equatable {
        package let id: UUID
        package let alias: String?
        package let membership: Membership
        package let presence: Presence
        package let isLocal: Bool
    }

    private struct Row: Codable {
        var membership: Membership
        var alias: String?
        var seen: UInt64 = 0
    }

    private struct State: Codable {
        let schema: Int
        let partition: Data
        var rows: [UUID: Row] = [:]
        var local: UUID?
        var issued: UInt64 = 0
    }

    private static let capacity = 256 // includes tombstones: never evict to accept a late replay
    private var state: State
    private let save: (Data) throws -> Void
    private var samples = [UUID: Timing]()
    private var lastRead: TimeInterval = 0
    package private(set) var session: UUID?

    /// Supply an atomic local writer. Failure never releases an outbound event.
    /// A restart restores IDs and high-water marks, not consent or liveness.
    package init(scope: Scope, checkpoint: Data? = nil, save: @escaping (Data) throws -> Void) throws {
        self.save = save
        guard let checkpoint else {
            state = State(schema: 1, partition: scope.digest)
            return
        }
        guard checkpoint.count <= 128 * 1024,
              let stored = try? JSONDecoder().decode(State.self, from: checkpoint),
              stored.schema == 1, stored.rows.count <= Self.capacity else { throw Problem.invalid }
        guard stored.partition == scope.digest else { throw Problem.scope }
        for (id, row) in stored.rows {
            if let alias = row.alias, !Self.valid(alias) { throw Problem.invalid }
            switch row.membership {
            case .pending:
                guard id == stored.local, row.seen == 0 else { throw Problem.invalid }
            case .registered:
                guard row.seen > 0 else { throw Problem.invalid }
            case .removed:
                guard id != stored.local, row.alias == nil, row.seen == 0 else { throw Problem.invalid }
            }
        }
        if let local = stored.local {
            guard let row = stored.rows[local], row.alias != nil, stored.issued > 0,
                  row.seen <= stored.issued else { throw Problem.invalid }
        } else if stored.issued != 0 { throw Problem.invalid }
        state = stored
    }

    private static func valid(_ alias: String) -> Bool {
        let chars = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        return !alias.isEmpty && alias.utf8.count <= 96 && alias.count <= 32
            && alias.trimmingCharacters(in: .whitespaces) == alias
            && alias.unicodeScalars.allSatisfy { chars.contains($0) }
    }

    private func commit(_ next: State) throws {
        guard next.rows.count <= Self.capacity else { throw Problem.limit }
        do { try save(JSONEncoder().encode(next)) }
        catch {
            stop()
            throw Problem.storage
        }
        state = next
    }

    package func devices(at now: TimeInterval) -> [Device] {
        // A regressing local timer cannot bring an expired peer back online.
        if !now.isFinite || now < lastRead { samples.removeAll() }
        if now.isFinite && now >= 0 { lastRead = now }
        return state.rows.map { id, row in
            let online = session != nil && row.membership == .registered && samples[id]?.fresh(at: now) == true
            return Device(id: id, alias: row.alias, membership: row.membership,
                          presence: online ? .online : .unknown, isLocal: id == state.local)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Re-registration after response loss repeats the exact same registration.
    /// A removed ID is never recycled, even if the alias is reused.
    package func optIn(alias: String) throws -> Event {
        guard Self.valid(alias) else { throw Problem.invalid }
        var next = state
        let id = next.local ?? UUID()
        if next.local == nil {
            next.local = id
            next.issued = 1
            next.rows[id] = Row(membership: .pending, alias: alias)
        } else { next.rows[id]?.alias = alias }
        try commit(next)
        samples.removeAll()
        lastRead = 0
        session = UUID()
        return Event(partition: next.partition, id: id, kind: .register, sequence: 1)
    }

    package func stop() {
        session = nil
        samples.removeAll()
    }

    package func rename(_ id: UUID, alias: String) throws {
        guard let row = state.rows[id], row.membership != .removed, Self.valid(alias) else { throw Problem.invalid }
        var next = state
        next.rows[id]?.alias = alias
        try commit(next)
    }

    package func heartbeat() throws -> Event {
        guard session != nil, let id = state.local else { throw Problem.inactive }
        guard state.rows[id]?.membership == .registered else { throw Problem.registrationRequired }
        guard state.issued < UInt64.max else { throw Problem.limit }
        var next = state
        next.issued += 1
        try commit(next)
        return Event(partition: next.partition, id: id, kind: .heartbeat, sequence: next.issued)
    }

    /// Remove one opaque listing only, not a credential, a remote device's
    /// workspace or the account. Repeating the tombstone is safe after loss.
    package func remove(_ id: UUID) throws -> Event {
        guard session != nil else { throw Problem.inactive }
        guard state.rows[id] != nil else { throw Problem.invalid }
        let event = Event(partition: state.partition, id: id, kind: .remove, sequence: 0)
        try tombstone(id)
        return event
    }

    private func tombstone(_ id: UUID) throws {
        guard state.rows[id]?.membership != .removed else { return }
        var next = state
        next.rows[id] = Row(membership: .removed, alias: nil)
        if state.local == id {
            next.local = nil
            next.issued = 0
        }
        try commit(next)
        samples[id] = nil
        if state.local == nil { stop() }
    }

    /// Capture session before awaiting I/O. A stale reply must not mutate a
    /// reopened directory, nor refresh the lifetime of an old observation.
    package func receive(_ event: Event, session epoch: UUID, timing: Timing? = nil) throws {
        guard session == epoch else { throw Problem.inactive }
        guard event.partition == state.partition else { throw Problem.scope }
        let id = event.id
        if state.rows[id]?.membership == .removed { return }
        var next = state
        switch event.kind {
        case .remove:
            guard event.sequence == 0 else { throw Problem.invalid }
            try tombstone(id)
            return
        case .register:
            guard event.sequence == 1 else { throw Problem.invalid }
            if state.rows[id]?.membership == .registered { return }
            next.rows[id] = Row(membership: .registered, alias: state.rows[id]?.alias, seen: 1)
        case .heartbeat:
            guard event.sequence > 1 else { throw Problem.invalid }
            guard let row = state.rows[id], row.membership == .registered else { throw Problem.registrationRequired }
            guard event.sequence > row.seen else { return }
            guard id != state.local || event.sequence <= state.issued else { throw Problem.invalid }
            next.rows[id]?.seen = event.sequence
        }
        try commit(next)
        if event.kind == .heartbeat, let timing, timing.receivedAt >= lastRead, timing.fresh(at: timing.receivedAt) {
            samples[id] = timing
        } else { samples[id] = nil }
    }
}
