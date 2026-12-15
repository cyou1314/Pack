import Foundation
import XCTest
@testable import PackCore

private typealias Escrow = WorkspaceDispatchEscrow

/// Single-host test authority. Independent clients contend on serialized
/// transactions, not copies of a Drive file. Only this fake gateway counts
/// wire attempts; no network implementation or caller-supplied send closure.
private final class EscrowFixture: @unchecked Sendable {
    enum Fault: Error { case offline, beforeCommit, afterCommit, lostResponse }

    private let file: URL
    private static let writer = NSLock()
    private var attempts = 0
    var posts: Int { Self.writer.withLock { attempts } }

    init(file: URL, seed: Escrow? = nil) throws {
        self.file = file
        if let seed {
            try JSONEncoder().encode(seed).write(to: file, options: .withoutOverwriting)
        }
    }

    func transaction<T>(_ change: (inout Escrow) throws -> T) throws -> T {
        try Self.writer.withLock {
            var state = try JSONDecoder().decode(Escrow.self, from: Data(contentsOf: file))
            let result = try change(&state)
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            return result
        }
    }

    func dispatch(_ order: Escrow.Order, device: UUID, lease: Escrow.Lease, fault: Fault? = nil) throws {
        if fault == .offline { throw Fault.offline }
        try transaction { state in
            try state.consume(order, device: device, lease: lease)
            if fault == .beforeCommit { throw Fault.beforeCommit }
        }
        if fault == .afterCommit { throw Fault.afterCommit }
        Self.writer.withLock { attempts += 1 }
        if fault == .lostResponse { throw Fault.lostResponse }
    }
}

final class WorkspaceDispatchEscrowTests: XCTestCase {
    private let a = UUID(), b = UUID()
    private let scope = Data(repeating: 1, count: 32)

    private func order(_ id: UUID = UUID(), currency: Escrow.Currency = .usd,
                       micros: Int64 = 10, digest: UInt8 = 2) -> Escrow.Order {
        .init(scope: scope, origin: id, binding: Data(repeating: digest, count: 32),
              currency: currency, micros: micros)
    }

    private func database(_ approvals: [Escrow.Order]) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let seed = try Escrow(scope: scope, approvals: approvals, devices: [a, b], caps: [.usd: 10, .cny: 10])
        _ = try EscrowFixture(file: file, seed: seed)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file
    }

    private func race<T: Sendable>(_ attempt: @escaping @Sendable (Int) throws -> T) async -> [T] {
        await withTaskGroup(of: T?.self) { group in
            for n in 0..<32 { group.addTask { try? attempt(n) } }
            var winners: [T] = []
            for await result in group { if let result { winners.append(result) } }
            return winners
        }
    }

    func testTwoClientsRaceForOneOriginAndConsumeOnce() async throws {
        let item = order()
        let file = try database([item])
        let left = try EscrowFixture(file: file), right = try EscrowFixture(file: file)
        let devices = [a, b]
        let leases = await race { n in
            let index = n % 2
            return try (index == 0 ? left : right).transaction {
                try $0.claim(item, device: devices[index])
            }
        }
        XCTAssertEqual(leases.count, 1)
        let lease = try XCTUnwrap(leases.first)
        let outcomes = await race { n -> Bool in
            try (n % 2 == 0 ? left : right).dispatch(item, device: lease.device, lease: lease)
            return true
        }
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(left.posts + right.posts, 1)
        XCTAssertEqual(try right.transaction { $0.phase(item.origin) }, .unknown)
    }

    func testConcurrentBudgetEscrowIsCurrencyScopedAndReceiptCannotReopen() async throws {
        let usd = [order(), order()], cny = order(currency: .cny)
        let db = try EscrowFixture(file: database(usd + [cny]))
        let device = a
        let wins = await race { n in try db.transaction { try $0.claim(usd[n % 2], device: device) } }
        XCTAssertEqual(wins.count, 1)
        let lease = try XCTUnwrap(wins.first)
        let winner = try XCTUnwrap(usd.first { $0.origin == lease.origin })
        let loser = try XCTUnwrap(usd.first { $0.origin != lease.origin })
        let second = try db.transaction { try $0.claim(cny, device: b) }
        try db.dispatch(winner, device: a, lease: lease)
        try db.dispatch(cny, device: b, lease: second)
        let receipt = UUID()
        try db.transaction { try $0.reconcile(winner, receipt: receipt, micros: 0) }
        try db.transaction { try $0.reconcile(winner, receipt: receipt, micros: 0) }
        XCTAssertThrowsError(try db.transaction { try $0.reconcile(winner, receipt: receipt, micros: 1) })
        XCTAssertThrowsError(try db.transaction { try $0.reconcile(cny, receipt: receipt, micros: 0) })
        XCTAssertThrowsError(try db.transaction { try $0.claim(winner, device: b) })
        XCTAssertEqual(try db.transaction { try $0.available(.usd) }, 10)
        XCTAssertEqual(try db.transaction { try $0.available(.cny) }, 0)
        _ = try db.transaction { try $0.claim(loser, device: b) }
        try db.transaction { try $0.reconcile(cny, receipt: UUID(), micros: .max) }
        XCTAssertEqual(try db.transaction { try $0.available(.cny) }, 0)
        XCTAssertEqual(db.posts, 2)
    }

    func testOnlyUnconsumedLeaseTransfersAndStaleFenceFailsEvenOnSameDevice() throws {
        let item = order()
        let db = try EscrowFixture(file: database([item]))
        let first = try db.transaction { try $0.claim(item, device: a) }
        XCTAssertThrowsError(try db.dispatch(item, device: a, lease: first, fault: .beforeCommit))
        XCTAssertThrowsError(try db.transaction { try $0.claim(item, device: b) })
        try db.transaction { try $0.advance(to: first.expiry) }
        XCTAssertThrowsError(try db.dispatch(item, device: a, lease: first))
        let second = try db.transaction { try $0.claim(item, device: b) }
        XCTAssertGreaterThan(second.fence, first.fence)
        try db.transaction { try $0.advance(to: second.expiry) }
        XCTAssertThrowsError(try db.transaction { try $0.advance(to: 0) })
        let third = try db.transaction { try $0.claim(item, device: a) }
        XCTAssertThrowsError(try db.dispatch(item, device: a, lease: first))
        XCTAssertThrowsError(try db.dispatch(item, device: b, lease: second))
        XCTAssertEqual(try db.transaction { try $0.available(.usd) }, 0)
        try db.dispatch(item, device: a, lease: third)
        XCTAssertEqual(db.posts, 1)
    }

    func testNoAuthorityOrMismatchedOrderOrRevokedDeviceCannotSend() throws {
        let item = order()
        let file = try database([item])
        let db = try EscrowFixture(file: file)
        let lease = try db.transaction { try $0.claim(item, device: a) }
        let other = Escrow.Order(scope: Data(repeating: 9, count: 32), origin: item.origin,
                                 binding: item.binding, currency: .usd, micros: 10)
        for bad in [other, order(), order(item.origin, currency: .cny),
                    order(item.origin, micros: 1), order(item.origin, digest: 9)] {
            XCTAssertThrowsError(try db.dispatch(bad, device: a, lease: lease))
        }
        XCTAssertThrowsError(try db.dispatch(item, device: b, lease: lease))
        XCTAssertThrowsError(try db.dispatch(item, device: a, lease: lease, fault: .offline))
        try db.transaction { $0.revoke(a) }
        XCTAssertThrowsError(try db.dispatch(item, device: a, lease: lease))
        XCTAssertEqual(try db.transaction { $0.phase(item.origin) }, .reserved)
        try FileManager.default.removeItem(at: file)
        XCTAssertThrowsError(try db.dispatch(item, device: a, lease: lease))
        XCTAssertEqual(db.posts, 0)
    }

    func testLostResponseOrPostCommitCrashSurvivesReopenRollbackAndExpiry() throws {
        for fault in [EscrowFixture.Fault.afterCommit, .lostResponse] {
            let item = order(), another = order()
            let olderVersion = try JSONEncoder().encode(item)
            let file = try database([item, another])
            let db = try EscrowFixture(file: file)
            let lease = try db.transaction { try $0.claim(item, device: a) }
            XCTAssertThrowsError(try db.dispatch(item, device: a, lease: lease, fault: fault))
            let reopened = try EscrowFixture(file: file)
            let replay = try JSONDecoder().decode(Escrow.Order.self, from: olderVersion)
            XCTAssertThrowsError(try reopened.dispatch(replay, device: a, lease: lease))
            try reopened.transaction {
                $0.revoke(a)
                try $0.advance(to: 100_000)
            }
            XCTAssertThrowsError(try reopened.transaction { try $0.claim(replay, device: b) })
            XCTAssertThrowsError(try reopened.transaction { try $0.claim(another, device: b) })
            XCTAssertEqual(try reopened.transaction { $0.phase(item.origin) }, .unknown)
            XCTAssertEqual(try reopened.transaction { try $0.available(.usd) }, 0)
            XCTAssertEqual(db.posts + reopened.posts, fault == .lostResponse ? 1 : 0)
        }
    }
}
