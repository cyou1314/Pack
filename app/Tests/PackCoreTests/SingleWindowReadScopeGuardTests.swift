import Foundation
import XCTest
@testable import PackApp

/// Synthetic identities and explicit clock values only. No window capture or permission APIs.
final class SingleWindowReadScopeGuardTests: XCTestCase {
    private typealias Scope = SingleWindowReadScope<Int>

    func testSingleShotReadAndPublishCannotBeRepeated() throws {
        var scope = Scope()
        let t = ContinuousClock().now
        let source = UUID(), request = UUID(), frame = UUID()
        XCTAssertNil(scope.start(requestID: request, now: t))
        scope.choose(1, sourceID: source)
        let ticket = try XCTUnwrap(scope.start(requestID: request, now: t))
        XCTAssertNil(scope.start(requestID: UUID(), now: t))
        let pass = try XCTUnwrap(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t))
        XCTAssertTrue(pass.admits(window: 1, sourceID: source, frameID: frame, requestID: request))
        XCTAssertFalse(pass.admits(window: 2, sourceID: source, frameID: frame, requestID: request))
        XCTAssertFalse(pass.admits(window: 1, sourceID: UUID(), frameID: frame, requestID: request))
        XCTAssertFalse(pass.admits(window: 1, sourceID: source, frameID: UUID(), requestID: request))
        XCTAssertFalse(pass.admits(window: 1, sourceID: source, frameID: frame, requestID: UUID()))
        XCTAssertNil(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: UUID(), now: t))
        XCTAssertFalse(pass.claim(window: 1, sourceID: source, frameID: frame, requestID: UUID(), now: t))
        XCTAssertTrue(pass.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: t))
        XCTAssertFalse(pass.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: t))
        XCTAssertTrue(pass.canDeliver(at: t))
        if case .publish = scope.finish(pass, now: t) {} else { XCTFail("valid result did not publish") }
        XCTAssertFalse(pass.canDeliver(at: t))
        if case .publish = scope.finish(pass, now: t) { XCTFail("same result published again") }
    }

    func testWaitAndPublicationDeadlinesAreBoundToOriginalRequest() throws {
        var scope = Scope()
        let t = ContinuousClock().now
        let before = t.advanced(by: .seconds(7))
        let boundary = t.advanced(by: .seconds(8))
        let after = t.advanced(by: .seconds(9))
        let source = UUID(), request = UUID(), frame = UUID()
        scope.choose(1, sourceID: source)
        let waiting = try XCTUnwrap(scope.start(requestID: request, now: t))
        XCTAssertFalse(scope.expire(waiting, now: before))
        XCTAssertTrue(scope.expire(waiting, now: after))
        XCTAssertNil(scope.accept(waiting, actualWindow: 1, sourceID: source, frameID: frame, now: after))

        XCTAssertNil(scope.selected)
        let t2 = t.advanced(by: .seconds(10))
        scope.choose(1, sourceID: source)
        let lateClaim = try XCTUnwrap(scope.start(requestID: request, now: t2))
        let expiredPass = try XCTUnwrap(scope.accept(lateClaim, actualWindow: 1, sourceID: source, frameID: frame,
                                                      now: before.advanced(by: .seconds(10))))
        XCTAssertFalse(expiredPass.claim(window: 1, sourceID: source, frameID: frame, requestID: request,
                                          now: after.advanced(by: .seconds(10))))
        if case .publish = scope.finish(expiredPass, now: after.advanced(by: .seconds(10))) {
            XCTFail("expired frame published")
        }

        let t3 = t.advanced(by: .seconds(20))
        let lastSecond = before.advanced(by: .seconds(20))
        scope.choose(1, sourceID: source)
        let lateResult = try XCTUnwrap(scope.start(requestID: request, now: t3))
        let claimed = try XCTUnwrap(scope.accept(lateResult, actualWindow: 1, sourceID: source, frameID: frame,
                                                  now: lastSecond))
        XCTAssertTrue(claimed.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: lastSecond))
        if case .expired = scope.finish(claimed, now: boundary.advanced(by: .seconds(20))) {}
        else { XCTFail("lifetime extended after frame was accepted or claimed") }
    }

    func testAnotherWindowOrSourceCannotFillCurrentConsent() throws {
        let source = UUID(), req = UUID(), frame = UUID()
        let t = ContinuousClock().now
        for (actualWindow, actualSource) in [(2, source), (1, UUID())] {
            var scope = Scope()
            scope.choose(1, sourceID: source)
            let ticket = try XCTUnwrap(scope.start(requestID: req, now: t))
            XCTAssertNil(scope.accept(ticket, actualWindow: actualWindow, sourceID: actualSource, frameID: frame, now: t))
            XCTAssertNil(scope.selected)
            XCTAssertNil(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t),
                         "a mismatched result must invalidate its current consent")
        }
    }

    func testRevokedAndOldTokensCannotAffectNextRequestEvenWithReusedIdentities() throws {
        let req = UUID(), src = UUID(), frame = UUID(), t = ContinuousClock().now
        for transition in 0..<4 {
            var scope = Scope()
            scope.choose(1, sourceID: src)
            let initial = try XCTUnwrap(scope.start(requestID: req, now: t))
            let initialPass = try XCTUnwrap(scope.accept(initial, actualWindow: 1, sourceID: src, frameID: frame, now: t))
            switch transition {
            case 0: XCTAssertTrue(scope.deny(initial))
            case 1: scope.cancelRequest()
            case 2: scope.clear(); scope.choose(1, sourceID: src)
            default: scope.choose(2, sourceID: UUID()); scope.choose(1, sourceID: src)
            }
            XCTAssertFalse(initialPass.claim(window: 1, sourceID: src, frameID: frame, requestID: req, now: t))
            if scope.selected == nil { scope.choose(1, sourceID: src) }
            let newer = try XCTUnwrap(scope.start(requestID: req, now: t))
            XCTAssertFalse(scope.deny(initial))
            XCTAssertFalse(scope.expire(initial, now: t))
            XCTAssertNil(scope.accept(initial, actualWindow: 1, sourceID: src, frameID: frame, now: t))
            if case .publish = scope.finish(initialPass, now: t) { XCTFail("old pass published") }
            let second = try XCTUnwrap(scope.accept(newer, actualWindow: 1, sourceID: src, frameID: frame, now: t))
            XCTAssertTrue(second.claim(window: 1, sourceID: src, frameID: frame, requestID: req, now: t))
            if case .publish = scope.finish(second, now: t) {} else { XCTFail("old event altered active request") }
        }
    }

    func testUnclaimedResultCannotPublish() throws {
        var scope = Scope()
        let t = ContinuousClock().now, source = UUID(), request = UUID(), frame = UUID()
        scope.choose(1, sourceID: source)
        let ticket = try XCTUnwrap(scope.start(requestID: request, now: t))
        let pass = try XCTUnwrap(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t))
        if case .publish = scope.finish(pass, now: t) { XCTFail("identity checks are not read permission") }
    }

    func testConcurrentCopiesOfPassPermitAtMostOneRead() async throws {
        var scope = Scope()
        let t = ContinuousClock().now, source = UUID(), request = UUID(), frame = UUID()
        scope.choose(1, sourceID: source)
        let ticket = try XCTUnwrap(scope.start(requestID: request, now: t))
        let pass = try XCTUnwrap(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t))
        let count = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    pass.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: t)
                }
            }
            var count = 0
            for await got in group { if got { count += 1 } }
            return count
        }
        XCTAssertEqual(count, 1)
        if case .publish = scope.finish(pass, now: t) {} else { XCTFail("only winning read may complete") }
    }

    func testCopiesMadeBeforeAcceptanceStillShareOneConsent() throws {
        var scope = Scope()
        let t = ContinuousClock().now
        let source = UUID(), request = UUID(), frame = UUID()
        scope.choose(1, sourceID: source)
        let ticket = try XCTUnwrap(scope.start(requestID: request, now: t))
        var alias = scope
        let accepted = try XCTUnwrap(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t))
        XCTAssertNil(alias.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t))
        XCTAssertTrue(accepted.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: t))
        if case .publish = scope.finish(accepted, now: t) {} else { XCTFail("legitimate single result did not publish") }
        if case .publish = alias.finish(accepted, now: t) { XCTFail("copy published after consumption") }
    }

    func testRevocationFromCopyInvalidatesIssuedPass() throws {
        var scope = Scope()
        let t = ContinuousClock().now
        let source = UUID(), request = UUID(), frame = UUID()
        scope.choose(1, sourceID: source)
        let ticket = try XCTUnwrap(scope.start(requestID: request, now: t))
        var alias = scope
        let accepted = try XCTUnwrap(scope.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t))
        XCTAssertTrue(alias.deny(ticket))
        XCTAssertFalse(accepted.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: t))
        if case .publish = scope.finish(accepted, now: t) { XCTFail("copy published after revocation") }
    }

    func testAdaptersRacingFromScopeCopiesShareOneIssueFrameAndPublication() async throws {
        var scope = Scope()
        let t = ContinuousClock().now, source = UUID(), request = UUID(), frame = UUID()
        scope.choose(1, sourceID: source)
        let shared = scope
        let tickets = await withTaskGroup(of: Optional<Scope.Ticket>.self, returning: [Scope.Ticket].self) { group in
            for _ in 0..<12 {
                group.addTask {
                    var adapter = shared
                    return adapter.start(requestID: request, now: t)
                }
            }
            var found: [Scope.Ticket] = []
            for await ticket in group { if let ticket { found.append(ticket) } }
            return found
        }
        XCTAssertEqual(tickets.count, 1)
        let ticket = try XCTUnwrap(tickets.first)
        let passes = await withTaskGroup(of: Optional<Scope.FramePass>.self, returning: [Scope.FramePass].self) { group in
            for _ in 0..<12 {
                group.addTask {
                    var adapter = shared
                    return adapter.accept(ticket, actualWindow: 1, sourceID: source, frameID: frame, now: t)
                }
            }
            var found: [Scope.FramePass] = []
            for await pass in group { if let pass { found.append(pass) } }
            return found
        }
        XCTAssertEqual(passes.count, 1)
        let pass = try XCTUnwrap(passes.first)
        XCTAssertTrue(pass.claim(window: 1, sourceID: source, frameID: frame, requestID: request, now: t))
        let releases = await withTaskGroup(of: Scope.Finish.self, returning: Int.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    var adapter = shared
                    return adapter.finish(pass, now: t)
                }
            }
            var count = 0
            for await finish in group { if finish == .publish { count += 1 } }
            return count
        }
        XCTAssertEqual(releases, 1)
    }
}
