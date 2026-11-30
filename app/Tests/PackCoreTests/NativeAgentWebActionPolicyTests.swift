import Foundation
import XCTest
@testable import PackCore

final class NativeAgentWebActionPolicyTests: XCTestCase {
    func testOnlyChatGPTAndGeminiAreEnabledForTheFirstWebActionAdapter() {
        XCTAssertTrue(NativeAgentWebActionPolicy.supports(providerID: "chatgpt"))
        XCTAssertTrue(NativeAgentWebActionPolicy.supports(providerID: "gemini"))
        XCTAssertFalse(NativeAgentWebActionPolicy.supports(providerID: "doubao"))
        XCTAssertFalse(NativeAgentWebActionPolicy.supports(providerID: "openai"))
    }

    func testChatGPTRequiresExactHTTPSOrigin() throws {
        XCTAssertTrue(NativeAgentWebActionPolicy.permitsAutomation(
            providerID: "chatgpt", url: try XCTUnwrap(URL(string: "https://chatgpt.com/c/123"))))
        for value in [
            "http://chatgpt.com/",
            "https://evil-chatgpt.com/",
            "https://chatgpt.com.evil.invalid/",
            "https://chatgpt.com:8443/",
            "https://user:pass@chatgpt.com/"
        ] {
            XCTAssertFalse(NativeAgentWebActionPolicy.permitsAutomation(
                providerID: "chatgpt", url: URL(string: value)), value)
        }
    }

    func testGeminiRequiresExactHTTPSOrigin() throws {
        XCTAssertTrue(NativeAgentWebActionPolicy.permitsAutomation(
            providerID: "gemini", url: try XCTUnwrap(URL(string: "https://gemini.google.com/app"))))
        for value in [
            "http://gemini.google.com/",
            "https://google.com/",
            "https://evil.gemini.google.com/",
            "https://gemini.google.com:9443/"
        ] {
            XCTAssertFalse(NativeAgentWebActionPolicy.permitsAutomation(
                providerID: "gemini", url: URL(string: value)), value)
        }
    }

    func testUnsupportedProviderNeverGetsAutomationEvenWithMatchingURL() throws {
        let url = try XCTUnwrap(URL(string: "https://www.doubao.com/chat/"))
        XCTAssertFalse(NativeAgentWebActionPolicy.permitsAutomation(
            providerID: "doubao", url: url))
    }

    func testPromptValidationTrimsWhitespaceAndEnforcesByteLimit() throws {
        XCTAssertNoThrow(try NativeAgentWebActionPolicy.validate(prompt: "  hello  "))
        XCTAssertThrowsError(try NativeAgentWebActionPolicy.validate(prompt: " \n ")) {
            XCTAssertEqual($0 as? NativeAgentWebActionError, .emptyPrompt)
        }
        let oversized = String(repeating: "界", count: NativeAgentWebActionPolicy.maximumPromptBytes / 3 + 1)
        XCTAssertThrowsError(try NativeAgentWebActionPolicy.validate(prompt: oversized)) {
            XCTAssertEqual($0 as? NativeAgentWebActionError, .promptTooLarge)
        }
    }

    func testPromptAllowsNewlinesAndTabsButRejectsOtherControlCharacters() {
        XCTAssertNoThrow(try NativeAgentWebActionPolicy.validate(prompt: "line one\nline two\tvalue"))
        XCTAssertThrowsError(try NativeAgentWebActionPolicy.validate(prompt: "hello\u{001B}world")) {
            XCTAssertEqual($0 as? NativeAgentWebActionError, .promptContainsControlCharacters)
        }
    }

    func testPromptRejectsNullAndReplyHasSeparateSizeLimit() {
        XCTAssertThrowsError(try NativeAgentWebActionPolicy.validate(prompt: "hello\0world")) {
            XCTAssertEqual($0 as? NativeAgentWebActionError, .promptContainsControlCharacters)
        }
        XCTAssertEqual(try? NativeAgentWebActionPolicy.boundedReply("answer"), "answer")
        let oversized = String(repeating: "x", count: NativeAgentWebActionPolicy.maximumReplyBytes + 1)
        XCTAssertThrowsError(try NativeAgentWebActionPolicy.boundedReply(oversized)) {
            XCTAssertEqual($0 as? NativeAgentWebActionError, .replyTooLarge)
        }
    }
}
