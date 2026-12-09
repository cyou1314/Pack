import Foundation
import CryptoKit
import XCTest
@testable import PackCore

private actor ExecutorTestKeychain: AgentSecretBackend {
    private var keys: [String: Data] = [:]
    func insert(account: String, secret: Data) async throws {
        guard keys[account] == nil else { throw AgentVaultError.duplicate }
        keys[account] = secret
    }
    func read(account: String) async throws -> Data {
        guard let key = keys[account] else { throw AgentVaultError.missing }
        return key
    }
    func replace(account: String, secret: Data) async throws {
        XCTFail("device identity must never be silently replaced")
    }
    func remove(account: String) async throws {
        keys.removeValue(forKey: account)
    }
}

final class AgentExecutorAuthenticatorTests: XCTestCase {
    private let hub = "http://127.0.0.1:8794/mcp"

    private func bytes(_ hex: String) -> Data {
        var result = Data()
        var index = hex.startIndex
        while index < hex.endIndex {
            let end = hex.index(index, offsetBy: 2)
            result.append(UInt8(hex[index..<end], radix: 16)!)
            index = end
        }
        return result
    }

    func testExplicitPairingPersistsIdentityAndSignsExactWirePayload() async throws {
        let backend = ExecutorTestKeychain()
        let device = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
        let run = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
        let execution = UUID(uuidString: "00000000-0000-4000-8000-000000000003")!
        let nonce = UUID(uuidString: "00000000-0000-4000-8000-000000000004")!
        let signer = try AgentExecutorAuthenticator(hubURL: hub, executorID: device,
                                                     backend: backend)
        let command = AgentExecutorCommand.claim(runID: run, stepKey: "answer",
                                                  executionID: execution)
        do {
            _ = try await signer.sign(command, ownerID: 1)
            XCTFail("signing must not implicitly create an identity")
        } catch { XCTAssertEqual(error as? AgentVaultError, .missing) }
        let publicKey = try await signer.preparePairingPublicKey()
        let reopened = try AgentExecutorAuthenticator(hubURL: hub, executorID: device,
                                                       backend: backend)
        let repeated = try await reopened.preparePairingPublicKey()
        XCTAssertEqual(repeated, publicKey)
        let signed = try await reopened.sign(command, ownerID: 1,
                                             now: Date(timeIntervalSince1970: 100), nonce: nonce)
        XCTAssertEqual(signed.hubURL, hub)
        XCTAssertEqual(signed.executorID, "00000000000040008000000000000001")
        XCTAssertEqual(signed.issuedAt, 100)
        XCTAssertEqual(signed.nonce, "00000000000040008000000000000004")
        XCTAssertEqual(signed.payload,
                       #"{"action":"claim","execution_id":"00000000000040008000000000000003","run_id":"00000000000040008000000000000002","step_key":"answer"}"#)
        let wire = ["pack-collaboration-executor-v1", "1", signed.executorID,
                    "100", signed.nonce, signed.payload].joined(separator: "\n")
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: bytes(publicKey))
        XCTAssertTrue(key.isValidSignature(bytes(signed.signature), for: Data(wire.utf8)))
        XCTAssertFalse(key.isValidSignature(bytes(signed.signature), for: Data((wire + "x").utf8)))
    }

    func testKeysAreBoundToHubAndDeviceAndCommandsRejectArbitraryFields() async throws {
        let backend = ExecutorTestKeychain(), device = UUID()
        let first = try AgentExecutorAuthenticator(hubURL: hub, executorID: device,
                                                    backend: backend)
        let firstKey = try await first.preparePairingPublicKey()
        let other = try AgentExecutorAuthenticator(hubURL: hub, executorID: UUID(),
                                                    backend: backend)
        let otherKey = try await other.preparePairingPublicKey()
        XCTAssertNotEqual(firstKey, otherKey)
        let otherHub = try AgentExecutorAuthenticator(hubURL: "https://fixture.pinggy-free.link/mcp",
                                                       executorID: device, backend: backend)
        let remoteKey = try await otherHub.preparePairingPublicKey()
        XCTAssertNotEqual(firstKey, remoteKey)
        do {
            _ = try await first.sign(.claim(runID: UUID(), stepKey: "private prompt",
                                             executionID: UUID()), ownerID: 1)
            XCTFail("unstructured text must not be used as a command field")
        } catch { XCTAssertEqual(error as? AgentExecutorAuthenticationError, .invalidCommand) }
        do {
            _ = try await first.sign(.finish(runID: UUID(), stepKey: "answer",
                                              executionID: UUID(), fence: "bad", succeeded: true),
                                     ownerID: 1)
            XCTFail("invalid fence must not be signed")
        } catch { XCTAssertEqual(error as? AgentExecutorAuthenticationError, .invalidCommand) }
    }
}
