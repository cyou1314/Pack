import CoreGraphics
import XCTest
@testable import PackApp

/// Exercise only synthetic observations. No images, OS windows, permissions or input.
final class SampleWindowVisionGuardTests: XCTestCase {
    private typealias Observation = SampleWindowVision.Observation

    private func observation(
        _ text: String = "GENERATE", score: Float = 0.95,
        box: CGRect = CGRect(x: 0.15, y: 0.20, width: 0.21, height: 0.10)
    ) -> Observation {
        Observation(text: text, confidence: score, box: box)
    }

    func testSingleWholeLabelFlipsOriginWithoutChangingSize() throws {
        let selected = observation(" \nGeNeRate\t", score: 0.72)
        let found = try XCTUnwrap(SampleWindowVision.locate([selected], sample: .compose))
        XCTAssertEqual(found.origin.x, 0.15, accuracy: 0.000001)
        XCTAssertEqual(found.origin.y, 0.70, accuracy: 0.000001)
        XCTAssertEqual(found.width, 0.21, accuracy: 0.000001)
        XCTAssertEqual(found.height, 0.10, accuracy: 0.000001)

        let right = CGRect(x: 0.65, y: 0.13, width: 0.23, height: 0.08)
        let export = observation("export", score: 1, box: right)
        let second = try XCTUnwrap(SampleWindowVision.locate([export], sample: .delivery))
        XCTAssertEqual(second.origin.x, 0.65, accuracy: 0.000001)
        XCTAssertEqual(second.origin.y, 0.79, accuracy: 0.000001)
        XCTAssertNil(SampleWindowVision.locate([export], sample: .compose))
        XCTAssertNil(SampleWindowVision.locate([selected], sample: .delivery))
    }

    func testBlanksSubstringsAndOtherActionsAreNotTargets() {
        XCTAssertNil(SampleWindowVision.locate([], sample: .compose))
        for label in ["", " \n ", "REGENERATE", "NOT GENERATE", "GENERATE!", "GEN ERATE",
                      "GENERATE\nEXPORT", "未生成", "GENER\u{200B}ATE"] {
            XCTAssertNil(SampleWindowVision.locate([observation(label)], sample: .compose), label)
        }
        for label in ["NO EXPORT", "EXPORTED", "EX PORT", "EXPORT...", "不导出"] {
            XCTAssertNil(SampleWindowVision.locate([observation(label)], sample: .delivery), label)
        }
    }

    func testDoNotPickFirstOrHighestScoringDuplicate() {
        let original = observation()
        let right = CGRect(x: 0.65, y: 0.22, width: 0.22, height: 0.09)
        let duplicates = [
            original, observation("generate", score: 1, box: right),
            observation("  GENERATE ", score: 0.01, box: right)
        ]
        for duplicate in duplicates {
            XCTAssertNil(SampleWindowVision.locate([original, duplicate], sample: .compose))
            XCTAssertNil(SampleWindowVision.locate([duplicate, original], sample: .compose))
        }
        XCTAssertNil(SampleWindowVision.locate(
            [observation("export"), observation("EXPORT", score: 0.2)], sample: .delivery
        ))
    }

    func testScoresMustBeFiniteAndInRange() {
        let invalid: [Float] = [-1, 0, 0.7199, 1.001, .infinity, -.infinity, .nan]
        for score in invalid {
            XCTAssertNil(SampleWindowVision.locate([observation(score: score)], sample: .compose))
        }
    }

    func testRejectNonFiniteInvertedOversizedAndOffRegionBoxes() {
        let invalid: [CGRect] = [
            .zero, .null, .infinite,
            CGRect(x: CGFloat.nan, y: 0.2, width: 0.2, height: 0.1),
            CGRect(x: 0.15, y: CGFloat.infinity, width: 0.2, height: 0.1),
            CGRect(x: 0.3, y: 0.2, width: -0.1, height: 0.1),
            CGRect(x: 0.2, y: 0.3, width: 0.1, height: -0.1),
            CGRect(x: 0.2, y: 0.2, width: 0.059, height: 0.1),
            CGRect(x: 0.04, y: 0.2, width: 0.43, height: 0.1),
            CGRect(x: 0.2, y: 0.2, width: 0.1, height: 0.037),
            CGRect(x: 0.2, y: 0.1, width: 0.1, height: 0.28),
            CGRect(x: 0.02, y: 0.2, width: 0.2, height: 0.1),
            CGRect(x: 0.8, y: 0.2, width: 0.18, height: 0.1),
            CGRect(x: 0.1, y: 0.05, width: 0.2, height: 0.1),
            CGRect(x: 0.1, y: 0.39, width: 0.2, height: 0.1),
            CGRect(x: 0.1, y: 0.7, width: 0.2, height: 0.1),
            CGRect(x: 0.43, y: 0.2, width: 0.2, height: 0.1)
        ]
        for (index, box) in invalid.enumerated() {
            XCTAssertNil(SampleWindowVision.locate([observation(box: box)], sample: .compose),
                         "Invalid box #\(index)")
        }
    }
}
