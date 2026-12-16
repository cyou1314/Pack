import CryptoKit
import Foundation
import XCTest
@testable import PackApp

/// Exercise the exact human acceptance assets using the Pack decoders and
/// Apple's local OCR. No user images, system chooser, desktop or network.
final class OfflineScreenshotAcceptanceFixtureTests: XCTestCase {
    func testDownloadableFixturesMatchLocalOCRAcceptanceCard() throws {
        let repository = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { path, _ in
            path.deletingLastPathComponent()
        }
        let folder = repository.appendingPathComponent("docs/freefall-offline-samples", isDirectory: true)
        let verified = [
            ("png", "be797eafe2c0c809deaf0e733501b58a80e2526214971e82ef21c4065967686f"),
            ("jpg", "3b879556bdd8cbc9f707e1e9f73b6108dfeac993f6fbbf9f967bbb15269ab993")
        ]
        for (suffix, expectedHash) in verified {
            let file = folder.appendingPathComponent("pack-local-ocr-sample.\(suffix)")
            let bytes = try Data(contentsOf: file)
            let checked = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(checked, expectedHash, suffix)
            let image = try LocalScreenshot.decode(bytes, fileExtension: suffix)
            XCTAssertEqual(image.width, 1200, suffix)
            XCTAssertEqual(image.height, 850, suffix)

            let observations = try XCTUnwrap(OnDeviceLabelScan.read(image, chinese: false), suffix)
            let labels = observations.compactMap { ScreenshotLabel($0.text)?.value.uppercased() }
            XCTAssertEqual(labels.filter { $0 == "GENERATE" }.count, 1, suffix)
            XCTAssertEqual(labels.filter { $0 == "EXPORT" }.count, 2, "Both real duplicates must be read: \(suffix)")
            let generate = try XCTUnwrap(ScreenshotLabel("GENERATE")?.find(observations), suffix)
            XCTAssertEqual(generate.midX, 0.5, accuracy: 0.10, suffix)
            XCTAssertTrue((0.24...0.47).contains(generate.midY), suffix)
            XCTAssertNil(ScreenshotLabel("EXPORT")?.find(observations), suffix)
            XCTAssertNil(ScreenshotLabel("REFRESH")?.find(observations), suffix)
        }
    }
}
