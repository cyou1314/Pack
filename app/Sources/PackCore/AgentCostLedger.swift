import Foundation

public enum AgentCostReservationState: String, Codable, Sendable {
    case reserved
    case settled
    case unknown
}

public struct AgentCostReservation: Codable, Equatable, Sendable {
    public let executionID: UUID
    public let scopeID: UUID
    public let profileID: UUID
    public let reservedMicrosUSD: Int64
    public let pricingVersion: String
    /// Optional for backward compatibility with existing version-1 ledgers.
    public let scopeLimitMicrosUSD: Int64?
    public var state: AgentCostReservationState
    public var actualMicrosUSD: Int64?
    public var updatedAt: Date
    /// Optional metadata preserves existing saved ledgers.
    var isExtensionLab: Bool? = nil
    var extensionLabReviewedAt: Date? = nil
    var isLongTask: Bool? = nil
}

public enum AgentCostLedgerError: Error, Equatable, Sendable {
    case unsafeStorage
    case corruptLedger
    case unsupportedSchema
    case invalidReservation
    case reservationConflict
    case runBudgetExceeded(reservedMicrosUSD: Int64,
                           requestedMicrosUSD: Int64,
                           limitMicrosUSD: Int64)
    case reservationNotFound
    case invalidTransition
    case extensionReviewRequired
}

/// Local-only cost reservation ledger. One Pack process owns this file.
/// Unknown outcomes retain their full reservation until reconciled.
public actor AgentCostLedger {
    private struct Snapshot: Codable {
        let schemaVersion: Int
        let reservations: [AgentCostReservation]
    }

    private static let maximumBytes = 16 * 1024 * 1024
    private let file: URL
    private var reservations: [UUID: AgentCostReservation] = [:]
    private var storageFailed = false

    private static func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    public init(directory: URL) throws {
        guard directory.isFileURL else { throw AgentCostLedgerError.unsafeStorage }
        let directoryValues = try directory.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard directoryValues.isDirectory == true,
              directoryValues.isSymbolicLink != true,
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = attributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else {
            throw AgentCostLedgerError.unsafeStorage
        }

        let file = directory.appendingPathComponent("agent-cost-ledger.json")
        self.file = file
        guard let fileAttributes = try Self.attributesIfPresent(file) else { return }
        let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true,
              fileAttributes[.type] as? FileAttributeType == .typeRegular,
              let filePermissions = fileAttributes[.posixPermissions] as? NSNumber,
              filePermissions.intValue & 0o077 == 0,
              let size = fileAttributes[.size] as? NSNumber,
              size.intValue <= Self.maximumBytes else {
            throw AgentCostLedgerError.unsafeStorage
        }

        let snapshot: Snapshot
        do {
            snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        } catch {
            throw AgentCostLedgerError.corruptLedger
        }
        guard snapshot.schemaVersion == 1 else {
            throw AgentCostLedgerError.unsupportedSchema
        }
        for item in snapshot.reservations {
            guard item.reservedMicrosUSD > 0,
                  item.actualMicrosUSD.map({ $0 >= 0 }) ?? true,
                  item.scopeLimitMicrosUSD.map({ $0 > 0 }) ?? true,
                  reservations[item.executionID] == nil,
                  (item.state == .settled) == (item.actualMicrosUSD != nil) else {
                throw AgentCostLedgerError.corruptLedger
            }
            reservations[item.executionID] = item
        }
    }

    /// Atomically reserves against all settled actual cost plus active/unknown
    /// reservations in this logical run. A retry must use a new execution ID.
    public func reserve(executionID: UUID, scopeID: UUID, profileID: UUID,
                        estimate: AgentCostEstimate, policy: AgentBudgetPolicy,
                        now: Date = Date(), isExtensionLab: Bool = false, isLongTask: Bool = false) throws {
        guard !storageFailed else { throw AgentCostLedgerError.unsafeStorage }
        try policy.validate()
        guard estimate.reservedMicrosUSD > 0,
              estimate.reservedMicrosUSD <= policy.maxRequestMicrosUSD,
              !estimate.pricingVersion.isEmpty else {
            throw AgentCostLedgerError.invalidReservation
        }
        let scopeRows = reservations.values.filter { $0.scopeID == scopeID }
        guard !isLongTask || !isExtensionLab,
              scopeRows.allSatisfy({ ($0.isLongTask == true) == isLongTask }) else {
            throw AgentCostLedgerError.reservationConflict
        }
        if let existing = reservations[executionID] {
            guard existing.scopeID == scopeID,
                  existing.profileID == profileID,
                  existing.reservedMicrosUSD == estimate.reservedMicrosUSD,
                  existing.pricingVersion == estimate.pricingVersion,
                  (existing.isExtensionLab == true) == isExtensionLab,
                  existing.state == .reserved else {
                throw AgentCostLedgerError.reservationConflict
            }
            // Recheck the approved ceiling when recovering an existing hold.
            if isLongTask {
                try Self.checkScope(scopeRows, adding: 0, limit: policy.maxRunMicrosUSD)
            }
            return
        }

        if isExtensionLab, !pendingExtensionLabCharges().isEmpty {
            throw AgentCostLedgerError.extensionReviewRequired
        }
        // Long tasks use the latest explicit approval from their durable queue.
        // Earlier settled and unresolved charges still count.
        let scopeLimit = isLongTask ? policy.maxRunMicrosUSD
            : scopeRows.compactMap { $0.scopeLimitMicrosUSD }.reduce(policy.maxRunMicrosUSD, min)
        try Self.checkScope(scopeRows, adding: estimate.reservedMicrosUSD, limit: scopeLimit)

        let item = AgentCostReservation(
            executionID: executionID, scopeID: scopeID, profileID: profileID,
            reservedMicrosUSD: estimate.reservedMicrosUSD,
            pricingVersion: estimate.pricingVersion, scopeLimitMicrosUSD: scopeLimit,
            state: .reserved,
            actualMicrosUSD: nil, updatedAt: now, isExtensionLab: isExtensionLab ? true : nil,
            isLongTask: isLongTask ? true : nil)
        reservations[executionID] = item
        do {
            try persist()
        } catch {
            reservations.removeValue(forKey: executionID)
            throw error
        }
    }

    private static func checkScope(_ rows: [AgentCostReservation], adding amount: Int64,
                                   limit: Int64) throws {
        let committed = rows.reduce(Int64(0)) { total, item in
            let reserved = item.actualMicrosUSD ?? (item.state == .settled ? 0 : item.reservedMicrosUSD)
            let sum = total.addingReportingOverflow(reserved)
            return sum.overflow ? Int64.max : sum.partialValue
        }
        let next = committed.addingReportingOverflow(amount)
        guard !next.overflow, next.partialValue <= limit else {
            throw AgentCostLedgerError.runBudgetExceeded(reservedMicrosUSD: committed,
                requestedMicrosUSD: amount, limitMicrosUSD: limit)
        }
    }

    public func settle(executionID: UUID, actualMicrosUSD: Int64,
                       now: Date = Date()) throws {
        guard !storageFailed else { throw AgentCostLedgerError.unsafeStorage }
        guard actualMicrosUSD >= 0,
              var item = reservations[executionID],
              item.state == .reserved || item.state == .unknown else {
            throw AgentCostLedgerError.invalidTransition
        }
        let previous = item
        item.state = .settled
        item.actualMicrosUSD = actualMicrosUSD
        item.updatedAt = now
        reservations[executionID] = item
        do { try persist() } catch {
            reservations[executionID] = previous
            throw error
        }
    }

    public func markUnknown(executionID: UUID, now: Date = Date()) throws {
        guard !storageFailed else { throw AgentCostLedgerError.unsafeStorage }
        guard var item = reservations[executionID], item.state == .reserved else {
            throw AgentCostLedgerError.invalidTransition
        }
        let previous = item
        item.state = .unknown
        item.updatedAt = now
        reservations[executionID] = item
        do { try persist() } catch {
            reservations[executionID] = previous
            throw error
        }
    }

    /// Only safe when the caller knows no provider request was dispatched.
    public func releaseBeforeDispatch(executionID: UUID) throws {
        guard !storageFailed else { throw AgentCostLedgerError.unsafeStorage }
        guard let item = reservations[executionID], item.state == .reserved else {
            throw AgentCostLedgerError.invalidTransition
        }
        reservations.removeValue(forKey: executionID)
        do {
            try persist()
        } catch {
            reservations[executionID] = item
            throw error
        }
    }

    public func snapshot(scopeID: UUID) -> [AgentCostReservation] {
        reservations.values.filter { $0.scopeID == scopeID }
            .sorted { $0.updatedAt < $1.updatedAt }
    }

    func pendingExtensionLabCharges() -> [AgentCostReservation] {
        reservations.values.filter {
            $0.isExtensionLab == true && $0.state != .settled && $0.extensionLabReviewedAt == nil
        }.sorted { $0.updatedAt < $1.updatedAt }
    }

    /// Releases the admission pause while keeping the original hold and run
    /// budget intact. This does not record a settlement or revise a cost.
    func acknowledgeExtensionLabCharges(_ ids: Set<UUID>, now: Date = Date()) throws {
        guard !storageFailed else { throw AgentCostLedgerError.unsafeStorage }
        let pending = pendingExtensionLabCharges()
        guard !ids.isEmpty, Set(pending.map(\.executionID)) == ids else {
            throw AgentCostLedgerError.extensionReviewRequired
        }
        for var entry in pending {
            entry.extensionLabReviewedAt = now
            reservations[entry.executionID] = entry
        }
        do {
            try persist()
        } catch {
            for entry in pending { reservations[entry.executionID] = entry }
            throw error
        }
    }

    private func persist() throws {
        guard !storageFailed else { throw AgentCostLedgerError.unsafeStorage }
        do { try writeSnapshot() }
        catch {
            // Do not admit further spending after an ambiguous disk write.
            storageFailed = true
            throw error
        }
    }

    private func writeSnapshot() throws {
        if let attributes = try Self.attributesIfPresent(file) {
            let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values.isSymbolicLink != true,
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  let permissions = attributes[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o077 == 0 else {
                throw AgentCostLedgerError.unsafeStorage
            }
        }
        let snapshot = Snapshot(schemaVersion: 1, reservations: reservations.values.sorted {
            $0.executionID.uuidString < $1.executionID.uuidString
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maximumBytes else {
            throw AgentCostLedgerError.unsafeStorage
        }
        do {
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw AgentCostLedgerError.unsafeStorage
        }
    }
}
