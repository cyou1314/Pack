import Foundation
import XCTest
@testable import PackApp

final class ChatMediaTests: XCTestCase {
    func testComposerPlansDoNotTreatOrdinaryMessagesAsApprovals() throws {
        let image = try XCTUnwrap(MediaPlan.parse("用这张参考图生成一版", references: 1))
        XCTAssertEqual(image.kind, .image)
        XCTAssertEqual(image.holdFen, 12)
        let movie = try XCTUnwrap(MediaPlan.parse("把这张图做成 5 秒视频", references: 1))
        XCTAssertEqual(movie.kind, .video)
        XCTAssertEqual(movie.seconds, 5)
        XCTAssertEqual(movie.estimateFen, 497)
        for text in ["怎么生成视频？", "帮我写生成图片的提示词", "不要生成图片", "明天见", "@张三 生成图片"] {
            XCTAssertNil(try MediaPlan.parse(text, references: 1))
        }
        XCTAssertThrowsError(try MediaPlan.parse("把这张图做成 5 秒视频", references: 0))
        XCTAssertThrowsError(try MediaPlan.parse("用这张参考图生成一版", references: 2))
        XCTAssertThrowsError(try MediaPlan.parse("生成30秒视频", references: 0))
        XCTAssertFalse(ArkMedia.permitsDownload(URL(string: "https://example.invalid/out.mp4")!))
        XCTAssertFalse(ArkMedia.permitsDownload(URL(string: "https://ark-acg-cn-beijing.tos-cn-beijing.volces.com@invalid.test/file")!))
    }
}
