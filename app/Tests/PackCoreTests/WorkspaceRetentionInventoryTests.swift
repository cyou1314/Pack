import Foundation
import XCTest
@testable import PackApp

final class WorkspaceRetentionInventoryTests: XCTestCase {
    private typealias Inventory = WorkspaceRetentionInventory
    private typealias Source = Inventory.Source
    private typealias Event = Inventory.Event

    private struct Fixture {
        let scope = Inventory.Scope(account: UUID(), client: UUID(), generation: UUID())
        let first = UUID(), second = UUID(), local = UUID(), other = UUID()
        var events: [Source: [Event]] = [:]

        mutating func abandon(_ object: UUID) {
            events[.uploads, default: []] += [
                Event(object: object, kind: .stagedV2Block),
                Event(object: object, kind: .confirmedAbortBeforePublication)
            ]
        }

        func observe(_ tick: UInt64) -> Inventory.Observation {
            var journals: [Source: [Event]] = [.uploads: [], .manualBackups: [], .media: [],
                                              .space(first): [], .space(second): [],
                                              .device(local): [], .device(other): []]
            for (source, entries) in events { journals[source] = entries }
            return Inventory.Observation(scope: scope, tick: tick, journals: journals)
        }

        func seal() -> Inventory.Anchor {
            let original = observe(0)
            var digests = [Source: String]()
            for source in original.journals.keys { digests[source] = original.digest(for: source) }
            return Inventory.Anchor(scope: scope, spaces: [first, second],
                                    devices: [local, other], digests: digests)
        }
    }

    func testOnlyVerifiedUnpublishedBlockCanReachSyntheticReview() throws {
        var fixture = Fixture()
        let abandoned = UUID()
        fixture.abandon(abandoned)
        let pins: [(Source, Event.Kind)] = [
            (.space(fixture.first), .referenced), (.space(fixture.second), .referenced),
            (.manualBackups, .referenced), (.media, .activeChunk),
            (.device(fixture.local), .draft), (.device(fixture.other), .unsynced),
            (.device(fixture.other), .pendingRestore), (.uploads, .lostAcknowledgement),
            (.uploads, .unknown)
        ]
        for (source, kind) in pins {
            let id = UUID()
            fixture.abandon(id)
            fixture.events[source, default: []].append(Event(object: id, kind: kind))
            fixture.events[source, default: []].append(Event(object: id, kind: .released))
        }
        let authority = fixture.seal()
        let plan = try Inventory.preview(first: fixture.observe(10), second: fixture.observe(11),
                                         against: authority, now: 11)
        XCTAssertEqual(plan.reviewCount, 1)
        XCTAssertEqual(try plan.review(fixture.observe(12), against: authority, now: 12), [abandoned])
    }

    func testUnknownUploadOutcomesAndAmbiguousReceiptsAreHeld() throws {
        var fixture = Fixture()
        let sequences: [[Event.Kind]] = [
            [.stagedV2Block], [.confirmedAbortBeforePublication],
            [.confirmedAbortBeforePublication, .stagedV2Block],
            [.stagedV2Block, .lostAcknowledgement, .confirmedAbortBeforePublication],
            [.stagedV2Block, .stagedV2Block, .confirmedAbortBeforePublication],
            [.stagedV2Block, .confirmedAbortBeforePublication, .confirmedAbortBeforePublication]
        ]
        for sequence in sequences {
            let id = UUID()
            fixture.events[.uploads, default: []] += sequence.map { Event(object: id, kind: $0) }
        }
        let plan = try Inventory.preview(first: fixture.observe(0), second: fixture.observe(1),
                                         against: fixture.seal(), now: 1)
        XCTAssertEqual(plan.reviewCount, 0)
    }

    func testMissingSourceTruncationOrCrossScopeReadFailsClosed() throws {
        var fixture = Fixture()
        let id = UUID()
        fixture.abandon(id)
        fixture.events[.space(fixture.second)] = [Event(object: id, kind: .referenced)]
        let anchor = fixture.seal()
        let first = fixture.observe(9)
        let actual = fixture.observe(10)
        for source in actual.journals.keys {
            var incomplete = actual
            incomplete.journals[source] = nil
            XCTAssertThrowsError(try Inventory.preview(first: first, second: incomplete, against: anchor, now: 10))
        }
        var truncated = actual
        truncated.journals[.space(fixture.second)] = []
        XCTAssertThrowsError(try Inventory.preview(first: first, second: truncated, against: anchor, now: 10))
        var swapped = actual
        swapped.journals[.space(fixture.first)] = actual.journals[.space(fixture.second)]
        swapped.journals[.space(fixture.second)] = []
        XCTAssertThrowsError(try Inventory.preview(first: first, second: swapped, against: anchor, now: 10))
        let foreign = Inventory.Observation(scope: Fixture().scope, tick: 10, journals: actual.journals)
        XCTAssertThrowsError(try Inventory.preview(first: first, second: foreign, against: anchor, now: 10))
        var missing = anchor
        missing.digests[.device(fixture.other)] = nil
        XCTAssertThrowsError(try Inventory.preview(first: first, second: actual, against: missing, now: 10))
    }

    func testConcurrentWriterOrExpiredPreviewRequiresNewInventory() throws {
        var fixture = Fixture()
        let id = UUID()
        fixture.abandon(id)
        let old = fixture.seal()
        let first = fixture.observe(1)
        let second = fixture.observe(2)
        let plan = try Inventory.preview(first: first, second: second, against: old, now: 2)
        XCTAssertThrowsError(try Inventory.preview(first: first, second: first, against: old, now: 1))
        XCTAssertThrowsError(try Inventory.preview(first: second, second: first, against: old, now: 1))
        XCTAssertThrowsError(try Inventory.preview(first: first, second: second, against: old, now: 3))
        XCTAssertThrowsError(try plan.review(second, against: old, now: 2))
        XCTAssertThrowsError(try plan.review(fixture.observe(32), against: old, now: 32))
        fixture.events[.device(fixture.other)] = [Event(object: id, kind: .activeChunk)]
        let latest = fixture.observe(3)
        XCTAssertThrowsError(try plan.review(latest, against: old, now: 3))
        XCTAssertThrowsError(try plan.review(latest, against: fixture.seal(), now: 3))
        let updated = try Inventory.preview(first: latest, second: fixture.observe(4),
                                            against: fixture.seal(), now: 4)
        XCTAssertEqual(updated.reviewCount, 0)
    }
}
