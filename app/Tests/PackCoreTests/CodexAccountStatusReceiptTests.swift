import Foundation
import XCTest
@testable import PackCore

final class CodexAccountStatusReceiptTests: XCTestCase {
    private let prefix = "pack-codex-account-status-v1 "

    func testRecognizesOnlyFiniteStatusOutputs() {
        for status in CodexAccountStatusReceipt.allCases {
            XCTAssertEqual(CodexAccountStatusReceipt.decode(Data((prefix + status.rawValue + "\n").utf8)),
                           status)
        }
        XCTAssertEqual(CodexAccountStatusReceipt.allCases.count, 8)
        XCTAssertEqual(CodexAccountStatusReceipt.decode(
            Data((prefix + "chatgpt_reported_management_unverified\n").utf8)),
            .chatGPTReportedManagementUnverified)
    }

    func testRejectsIdentityFreeFormAndUnrecognizedReadinessClaims() {
        for body in ["subscription_ready", "chatgpt_verified", "plus", "unavailable user@example.invalid",
                     "workspace=private", "api_key=\u{4E2D}", "tenant-unknown", ""] {
            XCTAssertNil(CodexAccountStatusReceipt.decode(Data((prefix + body + "\n").utf8)))
        }
        XCTAssertNil(CodexAccountStatusReceipt.decode(
            Data(#"{"result":{"account":{"type":"chatgpt","email":"user@example.invalid"}}}"#.utf8)))
    }

    func testRejectsWrongVersionMultilineOverflowAndByteMutations() {
        for variant in ["pack-codex-account-status-v0 unavailable\n", prefix + "unavailable",
                        prefix + " unavailable\n", prefix + "unavailable\r\n",
                        prefix + "unavailable\n" + prefix + "api_key\n",
                        prefix + String(repeating: "a", count: 128) + "\n"] {
            XCTAssertNil(CodexAccountStatusReceipt.decode(Data(variant.utf8)))
        }
        let invalidBytes = Data(Array(prefix.utf8) + [0xFF, 0x0A])
        XCTAssertNil(CodexAccountStatusReceipt.decode(invalidBytes))
    }
}
