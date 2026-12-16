import Foundation
import XCTest
@testable import PackApp

final class GoogleHandoffCatalogStatusTests: XCTestCase {
    func testReadFailureAndMonotonicExpirationPreventStaleRecipientSelection() throws {
        let current = UUID()
        let clock = ContinuousClock().now
        let date = Date(timeIntervalSince1970: 1_000_000)
        let peer = PackMac(name: "fixture only", key: Data(repeating: 7, count: 32))
        var catalog = GoogleHandoffCatalogStatus()
        func review(_ now: Int) -> GoogleHandoffCatalogStatus.Review {
            catalog.review(epoch: current, now: clock.advanced(by: .seconds(now)))
        }
        XCTAssertEqual(review(100).phase, .notRead)
        XCTAssertNil(review(100).recipient(id: peer.id, in: [peer]))
        let read = catalog.begin(epoch: current)
        XCTAssertEqual(review(100).phase, .reading)
        XCTAssertTrue(catalog.accepted(read, count: 1, at: date, tick: clock.advanced(by: .seconds(100))))
        XCTAssertEqual(review(100).last?.checkedAt, date)
        XCTAssertEqual(review(399).phase, .checked)
        XCTAssertEqual(review(399).recipient(id: peer.id, in: [peer]), peer)
        XCTAssertEqual(review(400).phase, .stale)
        XCTAssertEqual(review(99).phase, .stale, "clock rollback may not elevate cached evidence")
        // The injected continuous clock advances while the wall clock and
        // the UI do not tick, as when the Mac sleeps with the panel open.
        XCTAssertNil(review(3601).recipient(id: peer.id, in: [peer]))
        let readAgain = catalog.begin(epoch: current)
        XCTAssertEqual(review(401).phase, .reading)
        XCTAssertNotNil(review(401).evidence)
        XCTAssertNil(review(401).recipient(id: peer.id, in: [peer]))
        catalog.reject(readAgain)
        XCTAssertEqual(review(402).phase, .failed)
        XCTAssertTrue(review(402).evidence?.contains("当时列出 1 台") == true)
        XCTAssertNil(review(402).recipient(id: peer.id, in: [peer]))
        XCTAssertTrue(GoogleHandoffCatalogStatus.Review.limits.contains("是否在线或已撤销没有核实"))
    }

    func testSupersededAndWrongScopeRepliesCannotReviveSelection() {
        let first = UUID(), second = UUID()
        let clock = ContinuousClock().now
        let oldDate = Date(timeIntervalSince1970: 1_000_000)
        let wallClockBack = oldDate.addingTimeInterval(-3600)
        let peer = PackMac(name: "formerly observed", key: Data(repeating: 8, count: 32))
        var catalog = GoogleHandoffCatalogStatus()
        let initial = catalog.begin(epoch: first)
        XCTAssertTrue(catalog.accepted(initial, count: 1, at: oldDate, tick: clock.advanced(by: .seconds(200))))
        let old = catalog.begin(epoch: first)
        let new = catalog.begin(epoch: first)
        catalog.reject(old)
        XCTAssertFalse(catalog.accepted(old, count: 1, at: oldDate, tick: clock.advanced(by: .seconds(201))))
        XCTAssertTrue(catalog.accepted(new, count: 0, at: wallClockBack, tick: clock.advanced(by: .seconds(202))))
        let fresh = catalog.review(epoch: first, now: clock.advanced(by: .seconds(202)))
        XCTAssertEqual(fresh.phase, .checked, "display wall time is not freshness authority")
        XCTAssertEqual(fresh.last?.count, 0)
        XCTAssertNil(fresh.recipient(id: peer.id, in: [peer]), "old array cannot be adopted even after new success")
        XCTAssertFalse(fresh.title.contains("撤销"), "not listed does not prove revoked")
        let beforeLogout = catalog.begin(epoch: first)
        catalog.clear()
        let afterLogin = catalog.begin(epoch: second)
        XCTAssertFalse(catalog.accepted(beforeLogout, count: 1, at: oldDate, tick: clock.advanced(by: .seconds(203))))
        catalog.reject(beforeLogout)
        XCTAssertEqual(catalog.review(epoch: first, now: clock.advanced(by: .seconds(203))).phase, .notRead)
        XCTAssertNil(catalog.review(epoch: second, now: clock.advanced(by: .seconds(203))).last)
        XCTAssertTrue(catalog.accepted(afterLogin, count: 0, at: oldDate, tick: clock.advanced(by: .seconds(203))))
        let rolledClock = catalog.begin(epoch: second)
        XCTAssertFalse(catalog.accepted(rolledClock, count: 1, at: oldDate, tick: clock.advanced(by: .seconds(202))))
        XCTAssertEqual(catalog.review(epoch: second, now: clock.advanced(by: .seconds(203))).phase, .failed)
        XCTAssertNil(catalog.review(epoch: second, now: clock.advanced(by: .seconds(203))).recipient(id: peer.id, in: [peer]))
        print("PASS device catalog: timestamped directory only, canceled/superseded/logout/expired evidence cannot select saved peer")
    }
}
