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
                let pass = try XCTUnwrap(flow.acceptVision(frame, for: request))
                let result = await SampleWindowVisionWorker.shared.inspect(frame, for: request, permission: pass)
                let reading = try XCTUnwrap(result, "Missing Vision result for \(sample) / \(frame.layout)")
                flow.completeVision(request, permission: pass, reading: reading)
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
        let permission = try XCTUnwrap(flow.acceptVision(frame, for: scan))
        let wrong = await SampleWindowVisionWorker.shared.inspect(
            frame, for: FreefallFixtureBridge.Request(sample: .delivery), permission: permission)
        XCTAssertNil(wrong)
        let found = await SampleWindowVisionWorker.shared.inspect(frame, for: scan, permission: permission)
        let old = try XCTUnwrap(found)
        let replay = await SampleWindowVisionWorker.shared.inspect(frame, for: scan, permission: permission)
        XCTAssertNil(replay)
        flow.completeVision(scan, permission: permission, reading: nil)
        XCTAssertNil(flow.highlight)
        XCTAssertTrue(flow.note?.contains("不会改用预设位置") == true)

        flow.flipLayout()
        flow.begin()
        let fresh = try XCTUnwrap(flow.pending)
        let moved = try XCTUnwrap(flow.frame)
        let newPermission = try XCTUnwrap(flow.acceptVision(moved, for: fresh))
        flow.completeVision(scan, permission: permission, reading: old)
        flow.completeVision(fresh, permission: permission, reading: old)
        XCTAssertEqual(flow.pending, fresh)
        XCTAssertNil(flow.highlight)

        let differentFrame = await SampleWindowVisionWorker.shared.inspect(
            frame, for: fresh, permission: newPermission)
        XCTAssertNil(differentFrame)
        let current = await SampleWindowVisionWorker.shared.inspect(moved, for: fresh, permission: newPermission)
        XCTAssertNotNil(current)
        // Even an exact current permission cannot publish a different result.
        flow.completeVision(fresh, permission: newPermission, reading: old)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.point)
        XCTAssertNil(flow.pending)
        flow.choose(.freefall)
        XCTAssertNil(flow.frame)
        flow.edit("下一步")
        flow.begin()
        let next = try XCTUnwrap(flow.pending)
        flow.completeVision(next, permission: permission, reading: old)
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
        let initialFrame = try XCTUnwrap(flow.frame)
        let old = try XCTUnwrap(flow.pending)
        let pass = try XCTUnwrap(flow.acceptVision(initialFrame, for: old))
        flow.edit("另一句")
        XCTAssertFalse(pass.claim(window: .compose, sourceID: initialFrame.id,
                                  frameID: initialFrame.id, requestID: old.id, now: ContinuousClock().now))
        flow.completeVision(old, permission: pass, reading: nil)
        XCTAssertNil(flow.note)
        XCTAssertNil(flow.pending)

        flow.edit("下一步")
        flow.begin()
        let beforeSwitch = try XCTUnwrap(flow.pending)
        let beforeSwitchPass = try XCTUnwrap(flow.acceptVision(initialFrame, for: beforeSwitch))
        flow.select(.delivery)
        flow.completeVision(beforeSwitch, permission: beforeSwitchPass, reading: nil)
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.note)
        XCTAssertFalse(beforeSwitchPass.claim(window: .compose, sourceID: initialFrame.id,
                                              frameID: initialFrame.id, requestID: beforeSwitch.id,
                                              now: ContinuousClock().now))

        flow.edit("下一步")
        flow.begin()
        let beforeClose = try XCTUnwrap(flow.pending)
        let delivery = try XCTUnwrap(flow.frame)
        let beforeClosePass = try XCTUnwrap(flow.acceptVision(delivery, for: beforeClose))
        flow.select(nil)
        flow.completeVision(beforeClose, permission: beforeClosePass, reading: nil)
        XCTAssertNil(flow.frame)
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.note)
        XCTAssertFalse(beforeClosePass.claim(window: .delivery, sourceID: delivery.id,
                                              frameID: delivery.id, requestID: beforeClose.id,
                                              now: ContinuousClock().now))
    }

    func testWrongWindowOrDeadlineClearsTheVisibleScope() throws {
        let now = ContinuousClock().now
        var flow = FreefallAdviceSession()
        flow.choose(.vision)
        flow.select(.compose)
        flow.edit("下一步")
        flow.begin(now: now)
        let first = try XCTUnwrap(flow.pending)
        let other = try XCTUnwrap(SampleWindowVision.Frame(sample: .delivery, layout: .left))
        XCTAssertNil(flow.acceptVision(other, for: first, now: now))
        XCTAssertNil(flow.selection)
        XCTAssertNil(flow.frame)
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.highlight)
        XCTAssertTrue(flow.note?.contains("请选择窗口") == true)

        flow.select(.compose)
        flow.edit("下一步")
        flow.begin(now: now)
        let ticket = try XCTUnwrap(flow.visionTicket)
        let second = try XCTUnwrap(flow.pending)
        let frame = try XCTUnwrap(flow.frame)
        let pass = try XCTUnwrap(flow.acceptVision(frame, for: second, now: now))
        XCTAssertTrue(pass.claim(window: .compose, sourceID: frame.id,
                                 frameID: frame.id, requestID: second.id, now: now))
        flow.expireVision(ticket, now: ticket.deadline)
        flow.completeVision(second, permission: pass, reading: nil, now: ticket.deadline)
        XCTAssertNil(flow.selection)
        XCTAssertNil(flow.frame)
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.highlight)
        XCTAssertTrue(flow.note?.contains("超时") == true)
        XCTAssertFalse(pass.canDeliver(at: now), "Revocation persists even if a stale callback uses an old instant.")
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
