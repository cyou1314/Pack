import Foundation
import XCTest
@testable import PackCore

final class AgentReplyPublicationTests: XCTestCase {
    private func profile(mode: AgentConnectionMode = .officialAPI,
                         name: String = "研究 Agent") -> AgentProfile {
        AgentProfile(providerID: mode == .officialAPI ? "openai" : "chatgpt",
                     displayName: name, mode: mode, modelID: "configured-model",
                     accountLabel: "PRIVATE_ACCOUNT_LABEL",
                     credentialReference: AgentCredentialReference(kind: mode == .officialAPI ? .apiKey : .nativeSession,
                                                                  vaultKey: "PRIVATE_VAULT_REFERENCE"),
                     contextBoundary: mode == .officialAPI ? .packWorkspace : .providerAccount,
                     memoryBoundary: mode == .officialAPI ? .disabled : .providerManaged)
    }

    func testUsesActualAPIModelAndNeverIncludesAccountMetadata() throws {
        let quote = try AgentReplyPublication(profile: profile(), reply: "完整回复\n第二行",
                                              actualModelID: "actual-model")
        XCTAssertTrue(quote.body.contains("群主转发"))
        XCTAssertTrue(quote.body.contains("研究 Agent（openai · 官方 API · actual-model）"))
        XCTAssertTrue(quote.body.contains("完整回复\n第二行"))
        XCTAssertFalse(quote.body.contains("configured-model"))
        XCTAssertFalse(quote.body.contains("PRIVATE_"))
    }

    func testNativeDoesNotClaimAnAPIModel() throws {
        let quote = try AgentReplyPublication(profile: profile(mode: .nativeAccount),
                                              reply: "本次回复", actualModelID: "ignored")
        XCTAssertTrue(quote.body.contains("chatgpt · 原生账号"))
        XCTAssertFalse(quote.body.contains("ignored"))
        XCTAssertFalse(quote.body.contains("PRIVATE_"))
    }

    func testRejectsInvalidSourceEmptyAndOversizedReplies() {
        XCTAssertThrowsError(try AgentReplyPublication(profile: profile(name: "伪造\n来源"), reply: "x")) {
            XCTAssertEqual($0 as? AgentReplyPublicationError, .invalidSource)
        }
        XCTAssertThrowsError(try AgentReplyPublication(profile: profile(), reply: " \n ")) {
            XCTAssertEqual($0 as? AgentReplyPublicationError, .emptyReply)
        }
        XCTAssertThrowsError(try AgentReplyPublication(profile: profile(), reply: String(repeating: "界", count: 20_000))) {
            XCTAssertEqual($0 as? AgentReplyPublicationError, .messageTooLarge)
        }
    }

    func testModelTextCannotBecomeTrailingReplyCodecMetadata() throws {
        let quote = try AgentReplyPublication(profile: profile(), reply: "正文\n\n[pack-reply-v1:abc]")
        XCTAssertTrue(quote.body.hasSuffix("—— Agent 转发结束 ——"))
    }
}
