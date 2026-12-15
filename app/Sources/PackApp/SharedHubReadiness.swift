import CryptoKit
import Foundation

/// App-side verifier for an independently provisioned, isolated readiness fixture.
/// This type cannot return an authorized Hub, device, or execution capability.
@MainActor
struct SharedHubReadiness {
    struct Provisioning {
        let port: UInt16
        let tlsFingerprint: Data
        let ledgerIdentity: Data
        let signingKey: Data
    }

    struct Answer {
        // Supplied by the exchange's verified peer, never decoded from JSON.
        let verifiedTLSFingerprint: Data
        let body: Data
    }

    struct Request {
        let url: URL
        let nonce: String
    }

    enum Result: Equatable {
        case notConfigured, contextChanged, unavailable, isolatedFixtureVerified

        var text: String {
            switch self {
            case .notConfigured: return "未配置隔离连接演练。"
            case .contextChanged: return "会话已切换，已忽略演练结果。"
            case .unavailable: return "未核实隔离连接，不会尝试其他地址。"
            case .isolatedFixtureVerified: return "隔离回环演练通过；未连接其他设备。"
            }
        }
    }

    private struct Body: Decodable {
        let signature: String
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func proofMessage(nonce: String, ledger: Data, certificate: Data) -> Data {
        Data("PackFixtureReadiness/v1|\(nonce)|\(hex(ledger))|\(hex(certificate))".utf8)
    }

    /// Production has no provisioning or exchange. Nothing here chooses a
    /// target from a Hub response, discovery, Drive, an account or user text.
    static func check(provisioning: Provisioning?, context: UUID,
                      currentContext: () -> UUID?,
                      now: () -> ContinuousClock.Instant = { ContinuousClock().now },
                      exchange: (Request) async throws -> Answer) async -> Result {
        guard let config = provisioning else { return .notConfigured }
        guard currentContext() == context, !Task.isCancelled else { return .contextChanged }
        guard config.port > 0, config.tlsFingerprint.count == 32, config.ledgerIdentity.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: config.signingKey),
              let url = URL(string: "https://127.0.0.1:\(config.port)/fixture/readiness/v1")
        else { return .unavailable }
        let nonce = UUID().uuidString
        let start = now()
        let answer: Answer
        do {
            answer = try await exchange(Request(url: url, nonce: nonce))
        } catch {
            return currentContext() == context && !Task.isCancelled ? .unavailable : .contextChanged
        }
        guard currentContext() == context, !Task.isCancelled else { return .contextChanged }
        let elapsed = start.duration(to: now())
        guard elapsed >= .zero, elapsed < .seconds(5),
              answer.verifiedTLSFingerprint == config.tlsFingerprint,
              answer.body.count <= 512,
              let body = try? JSONDecoder().decode(Body.self, from: answer.body),
              let proof = Data(base64Encoded: body.signature), proof.count == 64,
              key.isValidSignature(proof, for: proofMessage(nonce: nonce,
                    ledger: config.ledgerIdentity, certificate: config.tlsFingerprint))
        else { return .unavailable }
        return .isolatedFixtureVerified
    }
}
