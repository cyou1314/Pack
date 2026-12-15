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
