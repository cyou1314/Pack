import Foundation
import XCTest
@testable import PackApp

private typealias Inventory = WorkspaceRetentionInventory

/// Test target only. All UUIDs, bytes, catalog observations, identities and
/// ticks are synthetic. The authority serializes the final read and state
/// transition without an await; this is not a cross-process or Drive lock.
@MainActor
private final class RetentionSandbox {
    enum Gate { case unlockedOwner, locked, unavailable, signedOut, uploading, restoring, outcomeUnknown }
    enum Decision { case cancel, confirmQuarantine }
    enum Refusal: Error { case blocked, changed, collision }

    struct Review: Equatable {
        let id: UUID
        let scope: Inventory.Scope
        let spaces: Set<UUID>
        let devices: Set<UUID>
        let fingerprints: [UUID: String]
        let bytes: Int
    }

    struct Receipt: Equatable {
        let id: UUID
        let review: Review
    }

    // Fixture controls stand in for authoritative events; an approval request
    // cannot supply its own gate, source inventory, current account or time.
    var gate: Gate = .locked { didSet { pending = nil } }
    var authority: Inventory.Anchor { didSet { pending = nil } }
    var journals: [Inventory.Source: [Inventory.Event]]
    var live: [UUID: Data]
    private let catalog: [UUID: String]
    private(set) var isolated: [UUID: Data] = [:]
    private(set) var receipt: Receipt?
    private var pending: (review: Review, plan: Inventory.Preview)?
    private var tick: UInt64 = 0

    init(authority: Inventory.Anchor, journals: [Inventory.Source: [Inventory.Event]], live: [UUID: Data]) {
        self.authority = authority
        self.journals = journals
        self.live = live
        self.catalog = live.mapValues(WorkspaceHistory.hexDigest)
    }

    func expire() { tick += 31 }

    private func observe() throws -> Inventory.Observation {
        guard gate == .unlockedOwner else { throw Refusal.blocked }
        tick += 1
        return Inventory.Observation(scope: authority.scope, tick: tick, journals: journals)
    }

    private func describe(_ plan: Inventory.Preview, id: UUID) throws -> Review {
        let read = try observe()
        let candidates = try plan.review(read, against: authority, now: read.tick)
        guard !candidates.isEmpty, isolated.isEmpty, receipt == nil else { throw Refusal.blocked }
        guard live.mapValues(WorkspaceHistory.hexDigest) == catalog else { throw Refusal.changed }
        var hashes: [UUID: String] = [:]
        var bytes = 0
        for object in candidates {
            guard let data = live[object], !data.isEmpty else { throw Refusal.changed }
            hashes[object] = WorkspaceHistory.hexDigest(data)
            bytes += data.count
        }
        return Review(id: id, scope: authority.scope, spaces: authority.spaces, devices: authority.devices,
                      fingerprints: hashes, bytes: bytes)
    }

    func preview() throws -> Review {
        pending = nil
        let first = try observe()
        let second = try observe()
        let plan = try Inventory.preview(first: first, second: second, against: authority, now: second.tick)
        let review = try describe(plan, id: UUID())
        pending = (review, plan)
        return review
    }

    func decide(_ submitted: Review, _ decision: Decision) throws -> Receipt? {
        guard let current = pending, submitted == current.review else { throw Refusal.changed }
        pending = nil
        guard decision == .confirmQuarantine else { return nil }
        guard try describe(current.plan, id: submitted.id) == submitted else { throw Refusal.changed }

        // Partition only after the complete set and byte fingerprints agree.
        // No permanent removal. A receipt is required for a non-overwriting undo.
        let approved = submitted.fingerprints
        let moved = live.filter { approved[$0.key] != nil }
        let retained = live.filter { approved[$0.key] == nil }
        let accepted = Receipt(id: UUID(), review: submitted)
        (live, isolated, receipt) = (retained, moved, accepted)
        return accepted
    }

    func undo(_ submitted: Receipt) throws {
        guard gate == .unlockedOwner, receipt == submitted,
              authority.scope.account == submitted.review.scope.account,
              authority.scope.client == submitted.review.scope.client,
              isolated.mapValues(WorkspaceHistory.hexDigest) == submitted.review.fingerprints
        else { throw Refusal.blocked }
        guard Set(live.keys).isDisjoint(with: isolated.keys) else { throw Refusal.collision }
        let restored = live.merging(isolated) { existing, _ in existing }
        (live, isolated, receipt) = (restored, [:], nil)
    }
}

final class WorkspaceRetentionQuarantineTests: XCTestCase {
    private typealias Source = Inventory.Source
    private typealias Event = Inventory.Event

    private struct Fixture {
        let scope = Inventory.Scope(account: UUID(), client: UUID(), generation: UUID())
        let a = UUID(), b = UUID(), local = UUID(), remote = UUID()
        let abandoned = UUID(), another = UUID()
        var journals: [Source: [Event]] = [:]
        var originals: [UUID: Data] = [:]

        init() {
            let references: [(Source, Event.Kind)] = [
                (.space(a), .referenced), (.space(b), .released), (.manualBackups, .referenced),
                (.media, .activeChunk), (.device(local), .draft), (.device(remote), .unsynced),
                (.device(remote), .pendingRestore), (.uploads, .lostAcknowledgement), (.uploads, .unknown)
            ]
            var blocks = [abandoned, another]
            for (source, kind) in references {
                let id = UUID()
                blocks.append(id)
                journals[source, default: []].append(Event(object: id, kind: kind))
            }
            for (offset, id) in blocks.enumerated() {
                originals[id] = Data([UInt8(offset), 7])
                journals[.uploads, default: []] += [
                    Event(object: id, kind: .stagedV2Block),
                    Event(object: id, kind: .confirmedAbortBeforePublication)
                ]
            }
        }

        var anchor: Inventory.Anchor {
            let sealed = Inventory.Observation(scope: scope, tick: 0, journals: journals)
            var digests: [Source: String] = [:]
            for source in journals.keys { digests[source] = sealed.digest(for: source) }
            return Inventory.Anchor(scope: scope, spaces: [a, b], devices: [local, remote], digests: digests)
        }

        @MainActor func open() -> RetentionSandbox {
            let sandbox = RetentionSandbox(authority: anchor, journals: journals, live: originals)
            sandbox.gate = .unlockedOwner
            return sandbox
        }
    }

    @MainActor
    func testOnlyExactConfirmationQuarantinesUnreferencedBytesAndUndoIsLossless() throws {
        let f = Fixture()
        let box = f.open()
        let cancelled = try box.preview()
        XCTAssertNil(try box.decide(cancelled, .cancel))
        XCTAssertThrowsError(try box.decide(cancelled, .confirmQuarantine))
        XCTAssertEqual(box.live, f.originals)
        let review = try box.preview()
        XCTAssertEqual(review.scope, f.scope)
        XCTAssertEqual(review.bytes, 4)
        XCTAssertEqual(Set(review.fingerprints.keys), [f.abandoned, f.another])
        XCTAssertThrowsError(try box.decide(cancelled, .confirmQuarantine))
        let forged = RetentionSandbox.Review(id: review.id, scope: review.scope, spaces: review.spaces,
                                            devices: review.devices, fingerprints: [:], bytes: 0)
        XCTAssertThrowsError(try box.decide(forged, .confirmQuarantine))
        let receipt = try XCTUnwrap(box.decide(review, .confirmQuarantine))
        XCTAssertEqual(box.live, f.originals.filter { review.fingerprints[$0.key] == nil })
        XCTAssertEqual(box.isolated, f.originals.filter { review.fingerprints[$0.key] != nil })
        XCTAssertThrowsError(try box.decide(review, .confirmQuarantine))
        try box.undo(receipt)
        XCTAssertTrue(box.isolated.isEmpty)
        XCTAssertEqual(box.live, f.originals)
        XCTAssertThrowsError(try box.undo(receipt))
    }

    @MainActor
    func testLockPendingWorkAndOwnerChangesInvalidatePendingConsent() throws {
        let f = Fixture()
        let box = f.open()
        let gates: [RetentionSandbox.Gate] = [.locked, .unavailable, .signedOut, .uploading, .restoring, .outcomeUnknown]
        for gate in gates {
            let review = try box.preview()
            box.gate = gate
            XCTAssertThrowsError(try box.decide(review, .confirmQuarantine))
            XCTAssertThrowsError(try box.preview())
            box.gate = .unlockedOwner
            XCTAssertThrowsError(try box.decide(review, .confirmQuarantine))
        }
        let reviewed = try box.preview()
        box.authority = Fixture().anchor
        box.authority = f.anchor
        XCTAssertThrowsError(try box.decide(reviewed, .confirmQuarantine))
        XCTAssertTrue(box.isolated.isEmpty)
        XCTAssertEqual(box.live, f.originals)
    }

    @MainActor
    func testChangedReferenceTruncatedJournalExpiredOrReplacedBlockCannotPartiallyStage() throws {
        let f = Fixture()
        for failure in 0..<7 {
            let box = f.open()
            let review = try box.preview()
            switch failure {
            case 0: box.journals[.device(f.remote), default: []].append(Event(object: f.another, kind: .unsynced))
            case 1: box.journals[.space(f.b)] = nil
            case 2: box.expire()
            case 3: box.live[f.another] = Data([99, 7])
            case 4: box.live[f.another] = nil
            case 5: box.live[UUID()] = Data([1])
            default:
                let scope = Inventory.Scope(account: f.scope.account, client: f.scope.client, generation: UUID())
                box.authority = Inventory.Anchor(scope: scope, spaces: f.anchor.spaces,
                                                 devices: f.anchor.devices, digests: f.anchor.digests)
            }
            let before = box.live
            XCTAssertThrowsError(try box.decide(review, .confirmQuarantine))
            XCTAssertEqual(box.live, before)
            XCTAssertTrue(box.isolated.isEmpty)
            XCTAssertNil(box.receipt)
        }
    }

    @MainActor
    func testUndoCannotCrossOwnersOrOverwriteNewObjects() throws {
        let f = Fixture()
        let box = f.open()
        let review = try box.preview()
        let receipt = try XCTUnwrap(box.decide(review, .confirmQuarantine))
        let held = box.isolated
        box.authority = Fixture().anchor
        XCTAssertThrowsError(try box.undo(receipt))
        box.authority = f.anchor
        box.gate = .uploading
        XCTAssertThrowsError(try box.undo(receipt))
        box.gate = .unlockedOwner
        box.live[f.another] = Data([90])
        XCTAssertThrowsError(try box.undo(receipt))
        XCTAssertEqual(box.live[f.another], Data([90]))
        XCTAssertEqual(box.isolated, held)
        XCTAssertEqual(box.receipt, receipt)
    }
}
