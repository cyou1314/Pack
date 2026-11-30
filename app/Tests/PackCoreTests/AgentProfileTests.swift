import XCTest
@testable import PackCore

final class AgentProfileTests: XCTestCase {
    func testNativeAccountKeepsProviderContextAndMemoryBoundaries() throws {
        let profile = AgentProfile(
            providerID: "chatgpt",
            displayName: "ChatGPT · 个人账号",
            mode: .nativeAccount,
            accountLabel: "main",
            credentialReference: AgentCredentialReference(
                kind: .nativeSession, vaultKey: "native-session:chatgpt:main"),
            contextBoundary: .providerAccount,
            memoryBoundary: .providerManaged,
            enabledCapabilities: [.chat, .toolCalling, .browserAutomation]
        )
        XCTAssertNoThrow(try profile.validate())
    }

    func testNativeSessionReferenceIsScopedToProfileUUID() throws {
        let id = UUID()
        let reference = AgentCredentialReference.forProfile(id: id, mode: .nativeAccount)
        XCTAssertEqual(reference.kind, .nativeSession)
        XCTAssertEqual(reference.vaultKey, id.uuidString.lowercased())

        let profile = AgentProfile(
            id: id,
            providerID: "gemini",
            displayName: "Gemini 个人账号",
            mode: .nativeAccount,
            credentialReference: reference,
            contextBoundary: .providerAccount,
            memoryBoundary: .providerManaged)
        XCTAssertNoThrow(try profile.validate())
    }

    func testNativeAccountProvidersAreRegisteredAsNativeOnly() throws {
        for providerID in ["chatgpt", "gemini", "doubao"] {
            let provider = try XCTUnwrap(
                AgentProviderCatalog.candidates.first(where: { $0.id == providerID }))
            XCTAssertTrue(provider.modes.contains(.nativeAccount))
            XCTAssertFalse(provider.modes.contains(.officialAPI))
        }
    }

    func testOfficialAPIUsesPackWorkspaceAndPackManagedMemory() throws {
        let profile = AgentProfile(
            providerID: "doubao",
            displayName: "豆包 API",
            mode: .officialAPI,
            modelID: "configured-model",
            credentialReference: AgentCredentialReference(
                kind: .apiKey, vaultKey: "provider-api-key:doubao:primary"),
            contextBoundary: .packWorkspace,
            memoryBoundary: .packManaged,
            enabledCapabilities: [.chat, .toolCalling]
        )
        XCTAssertNoThrow(try profile.validate())
    }

    func testAPICannotClaimProviderPersonalMemory() {
        let profile = AgentProfile(
            providerID: "chatgpt",
            displayName: "ChatGPT API",
            mode: .officialAPI,
            credentialReference: AgentCredentialReference(
                kind: .apiKey, vaultKey: "provider-api-key:openai:primary"),
            contextBoundary: .providerAccount,
            memoryBoundary: .providerManaged
        )
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? AgentProfileValidationError, .contextBoundaryMismatch)
        }
    }

    func testAPICannotUseProviderManagedMemoryEvenWithPackContext() {
        let profile = AgentProfile(
            providerID: "openai",
            displayName: "OpenAI API",
            mode: .officialAPI,
            credentialReference: AgentCredentialReference(
                kind: .apiKey, vaultKey: "provider-api-key:openai:primary"),
            contextBoundary: .packWorkspace,
            memoryBoundary: .providerManaged
        )
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? AgentProfileValidationError, .memoryBoundaryMismatch)
        }
    }

    func testNativeAccountCannotClaimPackManagedMemory() {
        let profile = AgentProfile(
            providerID: "chatgpt",
            displayName: "ChatGPT native",
            mode: .nativeAccount,
            credentialReference: AgentCredentialReference(
                kind: .nativeSession, vaultKey: "native-session:chatgpt:main"),
            contextBoundary: .providerAccount,
            memoryBoundary: .packManaged
        )
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? AgentProfileValidationError, .memoryBoundaryMismatch)
        }
    }

    func testNativeAccountCannotUseAPIKeyReference() {
        let profile = AgentProfile(
            providerID: "doubao",
            displayName: "豆包个人账号",
            mode: .nativeAccount,
            credentialReference: AgentCredentialReference(
                kind: .apiKey, vaultKey: "provider-api-key:doubao:primary"),
            contextBoundary: .providerAccount,
            memoryBoundary: .providerManaged
        )
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? AgentProfileValidationError, .credentialModeMismatch)
        }
    }

    func testProfilesRequireNonEmptyVaultReference() {
        let profile = AgentProfile(
            providerID: "openai",
            displayName: "OpenAI API",
            mode: .officialAPI,
            credentialReference: AgentCredentialReference(kind: .apiKey, vaultKey: "  "),
            contextBoundary: .packWorkspace,
            memoryBoundary: .packManaged
        )
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? AgentProfileValidationError, .emptyCredentialReference)
        }
    }

    func testProfileCodableRoundTripDoesNotContainSecretMaterial() throws {
        let profile = AgentProfile(
            providerID: "openai",
            displayName: "OpenAI API",
            mode: .officialAPI,
            modelID: "model-id",
            credentialReference: AgentCredentialReference(
                kind: .apiKey, vaultKey: "keychain:openai:primary"),
            contextBoundary: .packWorkspace,
            memoryBoundary: .packManaged
        )
        let data = try JSONEncoder().encode(profile)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["apiKey"])
        XCTAssertNil(object["secret"])
        let credential = try XCTUnwrap(object["credentialReference"] as? [String: Any])
        XCTAssertEqual(credential["vaultKey"] as? String, "keychain:openai:primary")
        XCTAssertEqual(try JSONDecoder().decode(AgentProfile.self, from: data), profile)
    }
}
