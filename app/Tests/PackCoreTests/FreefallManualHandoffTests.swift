import XCTest
@testable import PackApp

final class FreefallManualHandoffTests: XCTestCase {
    private final class Sink {
        var writes: [[UInt8]] = []
        var accepts = true

        func write(_ text: String) -> Bool {
            writes.append(Array(text.utf8))
            return accepts
        }
    }

    func testEditingAndCancellationNeverWriteAndDiscardDraft() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        XCTAssertTrue(draft.text.isEmpty)
        XCTAssertFalse(draft.canCopy)
        draft.acceptEditorText("只标记下一步，不要操作。")
        XCTAssertTrue(draft.canCopy)
        XCTAssertTrue(sink.writes.isEmpty)
        draft.cancel()
        XCTAssertTrue(draft.text.isEmpty)
        XCTAssertEqual(draft.feedback, .none)
        XCTAssertFalse(draft.copyAll(to: sink.write))
        XCTAssertTrue(sink.writes.isEmpty)
    }

    func testOnlyExplicitCopyWritesEveryOriginalByte() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        let exact = " \t请只读说明 👩🏽‍💻 e\u{0301} \n保持原样。 \t "
        draft.acceptEditorText(exact)
        XCTAssertTrue(sink.writes.isEmpty)
        XCTAssertTrue(draft.copyAll(to: sink.write))
        XCTAssertEqual(draft.feedback, .copied)
        XCTAssertEqual(sink.writes, [Array(exact.utf8)])
        draft.acceptEditorText("另一个草稿")
        draft.cancel()
        XCTAssertEqual(sink.writes, [Array(exact.utf8)])
    }

    func testEmptyAndWhitespaceDoNotCallClipboard() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        for text in ["", " \n\t", "\u{3000}\n"] {
            draft.acceptEditorText(text)
            XCTAssertFalse(draft.canCopy)
            XCTAssertFalse(draft.copyAll(to: sink.write))
        }
        XCTAssertTrue(sink.writes.isEmpty)
    }

    func testUTF8LimitBlocksOversizedReplacementAndStaleCopy() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        let limit = FreefallManualHandoff.maximumBytes
        let full = String(repeating: "字", count: limit / 3) + String(repeating: "x", count: limit % 3)
        XCTAssertEqual(full.utf8.count, limit)
        draft.acceptEditorText(full)
        XCTAssertTrue(draft.canCopy)
        draft.acceptEditorText(full + "x")
        XCTAssertEqual(draft.feedback, .inputTooLong)
        XCTAssertEqual(draft.text, full)
        XCTAssertFalse(draft.copyAll(to: sink.write))
        XCTAssertTrue(sink.writes.isEmpty)
        draft.acceptEditorText(full)
        XCTAssertTrue(draft.copyAll(to: sink.write))
        XCTAssertEqual(sink.writes, [Array(full.utf8)])
    }

    func testRejectedEditorChangeAndExplicitClearDoNotTouchPreviousClipboard() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        let old = "上次明确复制的原文"
        draft.acceptEditorText(old)
        XCTAssertTrue(draft.copyAll(to: sink.write))
        draft.rejectOversizedEdit()
        XCTAssertFalse(draft.copyAll(to: sink.write))
        draft.cancel()
        XCTAssertFalse(draft.canCopy)
        XCTAssertEqual(sink.writes, [Array(old.utf8)])
    }

    func testClipboardFailureNeverReportsSuccessOrRetriesWithoutUser() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        sink.accepts = false
        draft.acceptEditorText("手工输入")
        XCTAssertFalse(draft.copyAll(to: sink.write))
        XCTAssertEqual(draft.feedback, .clipboardWriteFailed)
        XCTAssertEqual(sink.writes.count, 1)
        XCTAssertTrue(draft.canCopy)
        draft.cancel()
        XCTAssertEqual(sink.writes.count, 1)
        XCTAssertEqual(draft.feedback, .none)
    }

    func testOversizedReplacementMustBeCorrectedAndExplicitlyCopied() {
        var draft = FreefallManualHandoff()
        let sink = Sink()
        let first = "先前明确复制的指令"
        let corrected = "缩短后的新指令"
        draft.acceptEditorText(first)
        XCTAssertTrue(draft.copyAll(to: sink.write))

        draft.acceptEditorText(String(repeating: "长", count: FreefallManualHandoff.maximumBytes))
        XCTAssertEqual(draft.feedback, .inputTooLong)
        XCTAssertEqual(draft.text, first)
        XCTAssertFalse(draft.copyAll(to: sink.write))
        XCTAssertEqual(sink.writes, [Array(first.utf8)])

        draft.acceptEditorText(corrected)
        XCTAssertEqual(draft.feedback, .none)
        XCTAssertTrue(draft.canCopy)
        XCTAssertEqual(sink.writes, [Array(first.utf8)])
        XCTAssertTrue(draft.copyAll(to: sink.write))
        XCTAssertEqual(draft.feedback, .copied)
        XCTAssertEqual(sink.writes, [Array(first.utf8), Array(corrected.utf8)])
    }
}
