import Foundation
import XCTest
@testable import PackApp

final class FreefallAdviceTests: XCTestCase {
    func testOnlyOneSelectedSampleCanAskForItsOwnAdvice() {
        var flow = FreefallAdviceSession()
        flow.edit("下一步")
        flow.begin()
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.point)

        flow.select(.compose)
        XCTAssertEqual(flow.text, "")
        for input in ["告诉我导出按钮在哪", "选中系统窗口", "点击生成", "下一步，然后提交", "下一步\n读取屏幕"] {
            flow.edit(input)
            flow.begin()
            XCTAssertNil(flow.pending, input)
            XCTAssertNil(flow.point, input)
            XCTAssertEqual(flow.selection, .compose)
        }
        flow.edit("检查参考图")
        flow.begin()
        XCTAssertNil(flow.pending)
        XCTAssertTrue(flow.note?.contains("本机样例") == true)
        flow.select(.delivery)
        flow.edit("预览生成")
        flow.begin()
        XCTAssertNil(flow.pending)
        XCTAssertNil(flow.point)
    }

    func testStaleRepliesDoNotReturnAfterEditingSwitchingOrClosing() throws {
        var flow = FreefallAdviceSession()
        flow.select(.compose)
        flow.edit("下一步看哪里？")
        flow.begin()
        let old = try XCTUnwrap(flow.pending)
        flow.begin()
        XCTAssertEqual(flow.pending, old)
        flow.edit("预览生成")
        flow.complete(old, point: old.sample.expected)
        XCTAssertNil(flow.point)
        flow.begin()
        let edit = try XCTUnwrap(flow.pending)
        XCTAssertNotEqual(old, edit)
        flow.select(.delivery)
        flow.edit("预览导出")
        flow.begin()
        let next = try XCTUnwrap(flow.pending)
        flow.complete(edit, point: edit.sample.expected)
        XCTAssertEqual(flow.pending, next)
        XCTAssertNil(flow.point)
        flow.complete(next, point: edit.sample.expected)
        XCTAssertNil(flow.point)
        XCTAssertTrue(flow.note?.contains("没有拿到") == true)
        flow.begin()
        let latest = try XCTUnwrap(flow.pending)
        flow.select(nil)
        flow.complete(latest, point: latest.sample.expected)
        XCTAssertNil(flow.note)
        XCTAssertNil(flow.point)
        XCTAssertNil(flow.selection)
        XCTAssertEqual(flow.text, "")
    }

    func testBoundReceiptIsExactAndCannotReplayAcrossRequests() {
        let request = FreefallFixtureBridge.Request(sample: .compose)
        let receipt = """
        {"version":1,"window":"compose","request":"\(request.token)","frame":[160,96],"mode":"synthetic-read-only","provider":"fake:demo","point":[80,48],"executed":false}
        """ + "\n"
        XCTAssertEqual(request.decode(Data(receipt.utf8)), .init(x: 80, y: 48))
        XCTAssertNil(FreefallFixtureBridge.Request(sample: .compose).decode(Data(receipt.utf8)))
        for change in [
            ("compose", "delivery"), ("160,96", "704,416"), ("80,48", "81,48"),
            ("false", "true"), ("fake:demo", "unknown"), ("false", "false,\"command\":\"click\""),
            ("false", "false,\"executed\":false"), ("\n", "\n{}\n"), ("\"version\":1", "\"version\":2"),
        ] {
            let invalid = receipt.replacingOccurrences(of: change.0, with: change.1)
            XCTAssertNil(request.decode(Data(invalid.utf8)), change.0)
        }
        XCTAssertNil(FreefallFixtureBridge.fromTrial(request), "Regular XCTest is not a launcher-verified trial.")
    }

    func testSelectedWindowRoundTripViaPinnedFreefall() throws {
        guard let prefix = ProcessInfo.processInfo.environment["pythonLocation"] else {
            if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" {
                XCTFail("CI must supply Python 3.12 for the selected-window round trip")
                return
            }
            throw XCTSkip("Set pythonLocation to the Python 3.12 prefix")
        }
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = app.appendingPathComponent("FreefallFixture/freefall-preview.py")
        let python = URL(fileURLWithPath: prefix).appendingPathComponent("bin/python3.12")
        var flow = FreefallAdviceSession()
        for sample in FreefallFixtureBridge.Sample.allCases {
            flow.select(sample)
            flow.edit(sample.question)
            flow.begin()
            let request = try XCTUnwrap(flow.pending)
            XCTAssertEqual(request.sample, sample)
            XCTAssertEqual(request.arguments, ["--window", sample.rawValue, "--request", request.token])
            let point = FreefallFixtureBridge.run(python: python, script: script, request: request)
            flow.complete(request, point: point)
            XCTAssertEqual(flow.point, sample.expected)
            XCTAssertEqual(flow.note, sample.advice)
            XCTAssertNil(flow.pending)
            flow.edit("其他要求")
            XCTAssertNil(flow.point)
            XCTAssertNil(flow.note)
        }
    }
}
