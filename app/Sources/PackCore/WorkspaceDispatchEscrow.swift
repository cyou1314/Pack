import Foundation

/// Only requireLocal is wired into Pack. The remaining value transitions model
/// the trusted side of a *future* gateway. Not a client permission, not an
/// uploadable ledger. Drive, a local lock and a device heartbeat are not CAS.
struct WorkspaceDispatchEscrow: Codable {
    struct RestoredTaskBlocked: Error, CustomStringConvertible {
        var description: String { "备份不含续跑权限。请先核对原设备进度和服务商账单，以免重复计费。" }
    }

    static func requireLocal(_ job: AgentLongTaskJob) throws {
        guard job.requiresDispatchAuthority == nil else { throw RestoredTaskBlocked() }
    }

    enum Currency: String, Codable, Sendable { case usd, cny }
    enum Denied: Error { case unauthorized, budget, stale, consumed, invalid }

    /// Server-approved tuple, not a token or raw prompt. scope is the digest of
    /// the account subject, vault and workspace; binding covers the provider,
    /// billing principal, request, model and quoted tariff. Revisions, restored
    /// jobs and attempts all retain the original step.id, never a branch ID.
    struct Order: Codable, Equatable, Sendable {
        let scope: Data
        let origin: UUID
        let binding: Data
        let currency: Currency
        let micros: Int64
    }

    struct Lease: Codable, Equatable, Sendable {
        let origin: UUID
        let device: UUID
        let fence: UInt64
        let expiry: UInt64
    }

    enum Phase: Codable, Equatable {
        case reserved
        case unknown
        case reconciled(receipt: UUID, micros: Int64)
    }

    private struct Entry: Codable {
        let lease: Lease
        var phase: Phase
    }

    private let approved: [UUID: Order]
    private let caps: [Currency: Int64]
    private var devices: Set<UUID>
    private var entries: [UUID: Entry] = [:]
    private var tick: UInt64 = 0

    // Only a trusted authority can seed exact approvals, authenticated devices,
    // budget caps and monotonic time. Clients cannot provision any of these.
    init(scope: Data, approvals: [Order], devices: Set<UUID>, caps: [Currency: Int64]) throws {
        var index: [UUID: Order] = [:]
        guard scope.count == 32, caps.values.allSatisfy({ $0 >= 0 }) else { throw Denied.invalid }
        for order in approvals {
            guard order.scope == scope, order.binding.count == 32, order.micros > 0,
                  index[order.origin] == nil else { throw Denied.invalid }
            index[order.origin] = order
        }
        self.approved = index
        self.devices = devices
        self.caps = caps
    }

    mutating func advance(to time: UInt64) throws {
        guard time >= tick else { throw Denied.stale }
        tick = time
    }

    mutating func revoke(_ device: UUID) { devices.remove(device) }

    func phase(_ origin: UUID) -> Phase? { entries[origin]?.phase }

    /// Subtraction avoids overflowing the sum. Uncertain holds do not age out.
    func available(_ currency: Currency) throws -> Int64 {
        var left = caps[currency] ?? 0
        for (id, entry) in entries {
            guard let order = approved[id] else { throw Denied.invalid }
            guard order.currency == currency else { continue }
            let debit: Int64
            switch entry.phase {
            case .reserved, .unknown: debit = order.micros
            case .reconciled(_, let actual): debit = actual
            }
            guard debit >= 0, debit <= left else { return 0 }
            left -= debit
        }
        return left
    }

    /// All transitions run inside one authoritative read-modify-commit. A
    /// transfer replaces a *still reserved* owner, not the hold or approval.
    mutating func claim(_ order: Order, device: UUID) throws -> Lease {
        guard devices.contains(device), approved[order.origin] == order else { throw Denied.unauthorized }
        var fence: UInt64 = 1
        if let entry = entries[order.origin] {
            guard entry.phase == .reserved else { throw Denied.consumed }
            guard entry.lease.expiry <= tick, entry.lease.fence < UInt64.max else { throw Denied.stale }
            fence = entry.lease.fence + 1
        } else {
            guard try available(order.currency) >= order.micros else { throw Denied.budget }
        }
        guard tick <= UInt64.max - 30 else { throw Denied.invalid }
        let lease = Lease(origin: order.origin, device: device, fence: fence, expiry: tick + 30)
        entries[order.origin] = Entry(lease: lease, phase: .reserved)
        return lease
    }

    /// Gateway-only. Persist unknown BEFORE its one outbound attempt. No
    /// send-ready ticket may escape to a client. A crash in between also
    /// requires reconciliation: we prefer a missed send to a duplicate charge.
    mutating func consume(_ order: Order, device: UUID, lease: Lease) throws {
        guard devices.contains(device), device == lease.device, approved[order.origin] == order else {
            throw Denied.unauthorized
        }
        guard var entry = entries[order.origin], entry.lease == lease, tick < lease.expiry else {
            throw Denied.stale
        }
        guard entry.phase == .reserved else { throw Denied.consumed }
        entry.phase = .unknown
        entries[order.origin] = entry
    }

    /// A provider-verified amount may exceed the estimate. Only the trusted
    /// reconciler can supply it. Even a confirmed zero never reopens an origin.
    mutating func reconcile(_ order: Order, receipt: UUID, micros: Int64) throws {
        guard approved[order.origin] == order, micros >= 0, var entry = entries[order.origin] else {
            throw Denied.invalid
        }
        let final = Phase.reconciled(receipt: receipt, micros: micros)
        if entry.phase == final { return }
        guard entry.phase == .unknown else { throw Denied.invalid }
        for other in entries.values {
            if case .reconciled(let id, _) = other.phase, id == receipt { throw Denied.invalid }
        }
        entry.phase = final
        entries[order.origin] = entry
    }
}
