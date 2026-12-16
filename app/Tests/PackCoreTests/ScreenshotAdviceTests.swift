import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import PackApp

final class ScreenshotAdviceTests: XCTestCase {
    private func encoded(_ frame: SampleWindowVision.Frame, type: UTType) throws -> Data {
        let bytes = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(bytes as CFMutableData, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, frame.image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return bytes as Data
    }

    func testPickedScreenshotDoesActualLocalOCRForPNGAndJPEG() async throws {
        let origin = try XCTUnwrap(SampleWindowVision.Frame(sample: .compose, layout: .right))
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Pack synthetic screenshots \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        var flow = ScreenshotAdviceSession()
        for (suffix, type) in [("png", UTType.png), ("jpeg", .jpeg)] {
            let file = root.appendingPathComponent("Synthetic.\(suffix)")
            try encoded(origin, type: type).write(to: file)
            let choice = flow.choose()
            flow.picked([file], choice: choice)
            let load = try XCTUnwrap(flow.loading)
            let image = await ScreenshotAdviceWorker.shared.load(load)
            let frame = try XCTUnwrap(image, suffix)
            flow.loaded(load, frame: frame)
            XCTAssertNil(flow.loading, "Do not keep the selected source URL after decode.")
            flow.edit("generate")
            flow.ask()
            let job = try XCTUnwrap(flow.reading)
            let found = await ScreenshotAdviceWorker.shared.inspect(frame, job: job)
            let result = try XCTUnwrap(found, suffix)
            flow.complete(job, result: result)
            XCTAssertEqual(try XCTUnwrap(flow.highlight).midX, 0.75, accuracy: 0.05)
            XCTAssertNil(flow.reading)
            XCTAssertTrue(flow.notice?.contains("没有点击或输入") == true)
            let duplicate = await ScreenshotAdviceWorker.shared.inspect(frame, job: job)
            XCTAssertNil(duplicate)
            flow.clear()
        }
    }

    func testOnlyNewestExplicitFileAndReadMayPublish() async throws {
        let one = URL(fileURLWithPath: "/synthetic-1.png")
        let two = URL(fileURLWithPath: "/synthetic-2.jpg")
        var flow = ScreenshotAdviceSession()
        let stale = flow.choose()
        flow.picked([one], choice: stale)
        let oldLoad = try XCTUnwrap(flow.loading)
        let current = flow.choose()
        flow.picked([one], choice: stale)
        XCTAssertNil(flow.loading)
        flow.picked([two], choice: current)
        let currentLoad = try XCTUnwrap(flow.loading)
        let fixture = try XCTUnwrap(SampleWindowVision.Frame(sample: .delivery, layout: .left))
        let frame = ScreenshotAdviceSession.Frame(image: fixture.image)
        flow.loaded(oldLoad, frame: frame)
        XCTAssertNil(flow.frame)
        flow.loaded(currentLoad, frame: frame)
        flow.edit("EXPORT")
        flow.ask()
        let job = try XCTUnwrap(flow.reading)
        let wrong = await ScreenshotAdviceWorker.shared.inspect(.init(image: frame.image), job: job)
        XCTAssertNil(wrong, "Even identical pixels in a different selection aren't the selected file.")
        let found = await ScreenshotAdviceWorker.shared.inspect(frame, job: job)
        let result = try XCTUnwrap(found)
        let cancelled = flow.choose()
        flow.picked([], choice: cancelled)
        flow.complete(job, result: result)
        XCTAssertNil(flow.frame)
        XCTAssertNil(flow.highlight)
        XCTAssertNil(flow.notice)
        let multiple = flow.choose()
        flow.picked([one, two], choice: multiple)
        XCTAssertNil(flow.loading)
        XCTAssertNil(flow.frame)
        XCTAssertTrue(flow.notice?.contains("只允许选择一个") == true)
    }

    func testTargetBoundedExactUniqueAndNoActionLanguage() throws {
        for bad in ["", "-----", "/etc/passwd", "https://example.test", "输入\n提交", "😀", String(repeating: " ", count: 49)+"EXPORT"] {
            XCTAssertNil(ScreenshotLabel(bad), bad)
        }
        let term = try XCTUnwrap(ScreenshotLabel("  导出  "))
        XCTAssertTrue(term.chinese)
        let pt = CGRect(x: 0.25, y: 0.2, width: 0.15, height: 0.1)
        let hit = SampleWindowVision.Observation(text: "导出", confidence: 0.99, box: pt)
        let weak = SampleWindowVision.Observation(text: "导出", confidence: 0.2, box: pt)
        let approximate = SampleWindowVision.Observation(text: "尚未导出", confidence: 0.99, box: pt)
        XCTAssertEqual(try XCTUnwrap(term.find([hit])).origin.y, 0.7, accuracy: 0.00001)
        XCTAssertNil(term.find([weak]))
        XCTAssertNil(term.find([hit, weak]))
        XCTAssertNil(term.find([approximate]))
        let ascii = try XCTUnwrap(ScreenshotLabel("SS"))
        XCTAssertNil(ascii.find([.init(text: "ß", confidence: 0.99, box: pt)]))
        XCTAssertNil(term.find([.init(text: "导出", confidence: 0.99,
                                      box: CGRect(x: 0.9, y: 0.2, width: 0.2, height: 0.2))]))
    }
}
