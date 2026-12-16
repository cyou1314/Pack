import CoreGraphics
import XCTest
@testable import PackApp

/// These tests do not inject text results: Vision must read both labels from
/// both layouts on the macOS runner. No desktop or capture permission needed.
final class SampleWindowVisionTests: XCTestCase {
    func testActualVisionReadsBothLabelsAndFollowsTheSwappedPixels() async throws {
        var flow = FreefallAdviceSession()
        flow.choose(.vision)
        flow.edit("下一步")
        flow.begin()
        XCTAssertNil(flow.frame)
        XCTAssertNil(flow.pending)
        for sample in FreefallFixtureBridge.Sample.allCases {
            flow.select(sample)
            flow.edit("下一步看哪里？")
            var previous: CGFloat?
            for _ in 0..<2 {
                let frame = try XCTUnwrap(flow.frame)
                flow.begin()
                let request = try XCTUnwrap(flow.pending)
                let result = await SampleWindowVisionWorker.shared.inspect(frame, for: request)
                let reading = try XCTUnwrap(result, "Missing Vision result for \(sample) / \(frame.layout)")
                flow.completeVision(request, reading: reading)
                let rect = try XCTUnwrap(flow.highlight)
                XCTAssertEqual(rect.midX, frame.layout == .left ? 0.25 : 0.75, accuracy: 0.05)
                XCTAssertEqual(rect.midY, 1 - 85.0 / 320.0, accuracy: 0.06)
                if let previous { XCTAssertGreaterThan(abs(previous - rect.midX), 0.40) }
                XCTAssertTrue(flow.note?.contains(sample == .compose ? "GENERATE" : "EXPORT") == true)
                XCTAssertNil(flow.point)
                XCTAssertNil(flow.pending)
                previous = rect.midX
                flow.flipLayout()
                XCTAssertNotEqual(flow.frame?.id, frame.id)
                XCTAssertNil(flow.highlight)
                XCTAssertNil(flow.note)
            }
        }
    }

    func testScriptedCoordinatesNeverSubstituteForVisionAndViceVersa() async throws {
        var flow = FreefallAdviceSession()
        flow.select(.compose)
        flow.edit("预览生成")
        flow.begin()
        let scripted = try XCTUnwrap(flow.pending)
        XCTAssertNil(flow.frame)
        flow.choose(.vision)
        let frame = try XCTUnwrap(flow.frame)
        flow.complete(scripted, point: scripted.sample.expected)
        XCTAssertNil(flow.point)
        XCTAssertNil(flow.note)
        XCTAssertEqual(flow.text, "")
        flow.edit("下一步")
        flow.begin()
        let scan = try XCTUnwrap(flow.pending)
        flow.complete(scan, point: scan.sample.expected)
        XCTAssertEqual(flow.pending, scan)
        XCTAssertNil(flow.point)
        flow.completeVision(scan, reading: nil)
        XCTAssertNil(flow.highlight)
        XCTAssertTrue(flow.note?.contains("不会改用预设位置") == true)
        let mismatch = FreefallFixtureBridge.Request(sample: .delivery)
        let wrong = await SampleWindowVisionWorker.shared.inspect(frame, for: mismatch)
        XCTAssertNil(wrong)

        flow.begin()
        let retry = try XCTUnwrap(flow.pending)
        let late = await SampleWindowVisionWorker.shared.inspect(frame, for: retry)
        let old = try XCTUnwrap(late)
        flow.flipLayout()
        flow.begin()
        let fresh = try XCTUnwrap(flow.pending)
        flow.completeVision(retry, reading: old)
        XCTAssertEqual(flow.pending, fresh)
        XCTAssertNil(flow.highlight)
        flow.completeVision(fresh, reading: old)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.point)
        flow.begin()
        let current = try XCTUnwrap(flow.pending)
        let mixed = await SampleWindowVisionWorker.shared.inspect(frame, for: current)
        let wrongFrame = try XCTUnwrap(mixed)
        flow.completeVision(current, reading: wrongFrame)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.point)
        flow.choose(.freefall)
        XCTAssertNil(flow.frame)
        flow.edit("下一步")
        flow.begin()
        let next = try XCTUnwrap(flow.pending)
        flow.completeVision(next, reading: old)
        XCTAssertEqual(flow.pending, next)
        XCTAssertNil(flow.highlight)
        flow.complete(next, point: next.sample.expected)
        XCTAssertEqual(flow.point, next.sample.expected)
    }

    func testEditSwitchAndCloseInvalidatePendingRecognition() throws {
        var flow = FreefallAdviceSession()
        flow.choose(.vision)
        flow.select(.compose)
        flow.edit("下一步")
        flow.begin()
        let old = try XCTUnwrap(flow.pending)
        flow.edit("另一句")
        flow.completeVision(old, reading: nil)
        XCTAssertNil(flow.note)
        XCTAssertNil(flow.pending)
        flow.edit("下一步")
        flow.begin()
        let beforeSwitch = try XCTUnwrap(flow.pending)
        flow.select(.delivery)
        flow.completeVision(beforeSwitch, reading: nil)
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.note)
        flow.edit("下一步")
        flow.begin()
        let beforeClose = try XCTUnwrap(flow.pending)
        flow.select(nil)
        flow.completeVision(beforeClose, reading: nil)
        XCTAssertNil(flow.frame)
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.note)
    }

    func testOriginalLengthBoundAppliesBeforeTrimmingInBothModes() {
        var flow = FreefallAdviceSession()
        flow.select(.compose)
        for source in [FreefallAdviceSession.Source.freefall, .vision] {
            flow.choose(source)
            for question in ["下一步", "预览生成"] {
                let limit = String(repeating: " ", count: 192 - question.utf8.count) + question
                flow.edit(" " + limit)
                XCTAssertFalse(flow.canSubmit)
                flow.begin()
                XCTAssertNil(flow.pending)
                XCTAssertTrue(flow.note?.contains("太长") == true)
                flow.edit(limit)
                XCTAssertTrue(flow.canSubmit)
                flow.begin()
                XCTAssertNotNil(flow.pending)
            }
        }
    }
}
