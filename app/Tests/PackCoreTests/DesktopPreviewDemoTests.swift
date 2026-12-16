import Foundation
import XCTest
@testable import PackApp

final class DesktopPreviewDemoTests: XCTestCase {
    func testBuiltInWindowPreviewsOnlyShowTargets() {
        let commands = DesktopPreviewDemo.examples
        let read = DesktopPreviewDemo.preview(commands[0])
        XCTAssertEqual(read.highlighted, .attachment)
        XCTAssertTrue(read.reply.contains("不是你电脑上的上传结果"))
        let generate = DesktopPreviewDemo.preview(commands[1])
        XCTAssertEqual(generate.highlighted, .generate)
        XCTAssertTrue(generate.reply.contains("没有点击或提交"))
        let export = DesktopPreviewDemo.preview(commands[2])
        XCTAssertEqual(export.highlighted, .export)
        XCTAssertTrue(export.reply.contains("没有写文件"))
    }

    func testLiveAndCombinedInstructionsHaveNoTarget() {
        for text in ["", "实际生成", "点击生成", "启动麦克风", "读取整个屏幕", "https://example.test",
                     "检查参考图，然后点击生成", "检查参考图\n打开真实窗口", String(repeating: "看", count: 100)] {
            let result = DesktopPreviewDemo.preview(text)
            XCTAssertEqual(result, .unsupported, text)
            XCTAssertNil(result.highlighted, text)
        }
    }
}

final class FreefallFixtureBridgeTests: XCTestCase {
    func testReceiptDoesNotAcceptExecutedOrOutsideFrameResults() {
        func body(_ x: Int, _ y: Int, executed: Bool = false, provider: String = "fake:demo") -> Data {
            Data("""
            {"mode":"synthetic-read-only","provider":"\(provider)","point":[\(x),\(y)],"executed":\(executed)}
            """.utf8)
        }
        XCTAssertEqual(FreefallFixtureBridge.decode(body(80, 48)), .init(x: 80, y: 48))
        XCTAssertNil(FreefallFixtureBridge.decode(body(160, 48)))
        XCTAssertNil(FreefallFixtureBridge.decode(body(80, -1)))
        XCTAssertNil(FreefallFixtureBridge.decode(body(80, 48, executed: true)))
        XCTAssertNil(FreefallFixtureBridge.decode(body(80, 48, provider: "real")))
        XCTAssertNil(FreefallFixtureBridge.decode(Data(repeating: 32, count: 513)))
    }

    func testSwiftCallsPinnedFreefallWithSyntheticFrame() throws {
        guard let location = ProcessInfo.processInfo.environment["pythonLocation"] else {
            throw XCTSkip("Set pythonLocation to a Python 3.12 prefix for the fixture round trip.")
        }
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = app.appendingPathComponent("FreefallFixture/freefall-preview.py")
        let python = URL(fileURLWithPath: location).appendingPathComponent("bin/python3.12")
        let point = FreefallFixtureBridge.run(python: python, script: script)
        XCTAssertEqual(point, .init(x: 80, y: 48))
    }
}
