import Foundation
import XCTest
@testable import PackCore

final class CharacterContinuityTests: XCTestCase {
    private typealias Book = CharacterContinuity
    private let scope = Book.Scope(trial: "trial-a", owner: UUID(), room: 7, character: UUID())
    private let portrait = UUID()

    private func initial(_ book: inout Book) throws -> Book.Look {
        let look = try book.propose(in: scope, basedOn: 0,
            intent: .selectedIdentity(source: scope, selection: portrait),
            edits: [.wardrobe: .set("白衬衫"), .accessory: .set("左耳银钉"), .pose: .set("正脸平视")],
            lock: [.accessory, .pose])
        XCTAssertNil(book.current(in: scope))
        try book.adopt(look.reviewID, in: scope)
        return look
    }

    func testWardrobeChangeAndExplicitLockedCorrectionKeepOtherConstraints() throws {
        var book = Book()
        let first = try initial(&book)
        let dress = try book.propose(in: scope, basedOn: first.version, intent: .reuseAdoptedIdentity,
                                     edits: [.wardrobe: .set("黑礼服")])
        XCTAssertEqual(book.current(in: scope), first)
        XCTAssertEqual(dress.fields[.accessory], "左耳银钉")
        try book.adopt(dress.reviewID, in: scope)
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 2, intent: .reuseAdoptedIdentity,
                                              edits: [.accessory: .set("珍珠耳钉")])) {
            XCTAssertEqual($0 as? Book.Problem, .locked)
        }
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 2, intent: .reuseAdoptedIdentity,
            edits: [.accessory: .replaceLocked(from: "右耳银钉", to: "左耳珍珠")]))
        XCTAssertEqual(book.current(in: scope), dress)
        let pearl = try book.propose(in: scope, basedOn: 2, intent: .reuseAdoptedIdentity,
            edits: [.accessory: .replaceLocked(from: "左耳银钉", to: "左耳珍珠")])
        try book.adopt(pearl.reviewID, in: scope)
        XCTAssertEqual(pearl.version, 3)
        XCTAssertEqual(pearl.fields, [.wardrobe: "黑礼服", .accessory: "左耳珍珠", .pose: "正脸平视"])
        XCTAssertEqual(pearl.locked, first.locked)
        XCTAssertEqual(pearl.identitySelection, portrait)
        XCTAssertNil(pearl.styleWords)
    }

    func testStyleOnlyDropsIdentityAndCannotSilentlyRecoverIt() throws {
        var book = Book()
        _ = try initial(&book)
        let style = try book.propose(in: scope, basedOn: 1, intent: .styleOnly("冷白布光、哑光质感"), edits: [:])
        XCTAssertNil(style.identitySelection)
        XCTAssertEqual(style.styleWords, "冷白布光、哑光质感")
        try book.adopt(style.reviewID, in: scope)
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 2, intent: .reuseAdoptedIdentity, edits: [:]))
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 2, intent: .styleOnly("  "), edits: [:]))
        XCTAssertEqual(book.current(in: scope), style)
    }

    func testOtherTrialOwnerRoomOrCharacterCannotReadAdoptOrReuseSelection() throws {
        var book = Book()
        _ = try initial(&book)
        let next = try book.propose(in: scope, basedOn: 1, intent: .reuseAdoptedIdentity, edits: [:])
        let others: [Book.Scope] = [
            .init(trial: "trial-b", owner: scope.owner, room: 7, character: scope.character),
            .init(trial: scope.trial, owner: UUID(), room: 7, character: scope.character),
            .init(trial: scope.trial, owner: scope.owner, room: 8, character: scope.character),
            .init(trial: scope.trial, owner: scope.owner, room: 7, character: UUID())
        ]
        for other in others {
            XCTAssertNil(book.current(in: other))
            XCTAssertThrowsError(try book.adopt(next.reviewID, in: other))
            XCTAssertThrowsError(try book.propose(in: other, basedOn: 0, intent: .reuseAdoptedIdentity, edits: [:]))
            XCTAssertThrowsError(try book.propose(in: other, basedOn: 0,
                intent: .selectedIdentity(source: scope, selection: portrait), edits: [:])) {
                XCTAssertEqual($0 as? Book.Problem, .wrongScope)
            }
        }
        try book.adopt(next.reviewID, in: scope)
        XCTAssertEqual(book.current(in: scope), next)
    }

    func testAmbiguousCancelledReplacedAndStaleEditsDoNotChangeAdoptedLook() throws {
        var book = Book()
        let original = try initial(&book)
        let draft = try book.propose(in: scope, basedOn: 1, intent: .reuseAdoptedIdentity, edits: [.hair: .set("短发")])
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 1, intent: .unclear, edits: [:])) {
            XCTAssertEqual($0 as? Book.Problem, .clarify)
        }
        XCTAssertThrowsError(try book.adopt(draft.reviewID, in: scope))
        let other = try book.propose(in: scope, basedOn: 1, intent: .styleOnly("自然光"), edits: [:])
        let last = try book.propose(in: scope, basedOn: 1, intent: .reuseAdoptedIdentity, edits: [:])
        XCTAssertNil(last.fields[.hair])
        XCTAssertThrowsError(try book.adopt(other.reviewID, in: scope))
        book.discard(last.reviewID, in: scope)
        XCTAssertThrowsError(try book.adopt(last.reviewID, in: scope))
        XCTAssertThrowsError(try book.adopt(original.reviewID, in: scope))
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 0, intent: .reuseAdoptedIdentity, edits: [:]))
        XCTAssertThrowsError(try book.propose(in: scope, basedOn: 1, intent: .reuseAdoptedIdentity,
                                              edits: [:], lock: [.framing]))
        XCTAssertEqual(book.current(in: scope), original)
    }
}
