import Foundation
import CryptoKit

public enum AgentExecutorAuthenticationError: Error, Equatable {
    case invalidIdentity
    case invalidCommand
}

public enum AgentExecutorCommand: Sendable {
    case bind(runID: UUID, executionIDs: [String: UUID])
    case claim(runID: UUID, stepKey: String, executionID: UUID)
    case recoverClaim(runID: UUID, stepKey: String, executionID: UUID)
    case revalidate(runID: UUID, stepKey: String, executionID: UUID, fence: String, skillDigest: String? = nil)
    case finish(runID: UUID, stepKey: String, executionID: UUID, fence: String, succeeded: Bool)

    fileprivate func payload() throws -> String {
        func stepFields(_ action: String, _ run: UUID, _ step: String, _ id: UUID) throws -> [String: Any] {
            guard Self.validStep(step) else { throw AgentExecutorAuthenticationError.invalidCommand }
            return ["action": action, "run_id": Self.wireID(run),
                    "step_key": step, "execution_id": Self.wireID(id)]
        }
        var object: [String: Any]
        switch self {
        case .bind(let run, let ids):
            guard (1...8).contains(ids.count), ids.keys.allSatisfy(Self.validStep),
                  Set(ids.values).count == ids.count else {
                throw AgentExecutorAuthenticationError.invalidCommand
            }
            object = ["action": "bind", "run_id": Self.wireID(run),
                      "execution_ids": ids.mapValues(Self.wireID)]
        case .claim(let run, let step, let id):
            object = try stepFields("claim", run, step, id)
        case .recoverClaim(let run, let step, let id):
            object = try stepFields("recover_claim", run, step, id)
        case .revalidate(let run, let step, let id, let fence, let skillDigest):
            guard Self.validFence(fence), skillDigest.map(Self.validSkillDigest) ?? true else {
                throw AgentExecutorAuthenticationError.invalidCommand
            }
            object = try stepFields("revalidate", run, step, id)
            object["fence"] = fence
            if let skillDigest { object["skill_digest"] = skillDigest }
        case .finish(let run, let step, let id, let fence, let succeeded):
            guard Self.validFence(fence) else { throw AgentExecutorAuthenticationError.invalidCommand }
            object = try stepFields("finish", run, step, id)
            object["fence"] = fence
            object["succeeded"] = succeeded
        }
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    fileprivate static func wireID(_ id: UUID) -> String {
        id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func validStep(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    static func validSkillDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    public static func validFence(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }
}

public struct AgentSignedExecutorCommand: Sendable {
    public let hubURL: String
    public let executorID: String
    public let issuedAt: Int64
    public let nonce: String
    public let payload: String
    public let signature: String
}

/// Strictly metadata-only response from the authenticated transport.
public struct AgentExecutorCommandReply: Sendable {
    public let accepted: Bool
    public let fence: String?
    public let stepStatus: String?

    public init(accepted: Bool, fence: String? = nil, stepStatus: String? = nil) {
        self.accepted = accepted
        self.fence = fence
        self.stepStatus = stepStatus
    }
}

/// Device-only signing key, distinct from provider credentials. Creation is an
/// explicit pairing operation; an ordinary sign operation never creates a key.
/// The private key remains in the local Keychain, not in Hub or request JSON.
public actor AgentExecutorAuthenticator {
    private let backend: any AgentSecretBackend
    private let hubURL: String
    private let executorID: UUID
    private let account: String

    public init(hubURL: String, executorID: UUID,
                backend: any AgentSecretBackend = AgentKeychainBackend()) throws {
        let canonical = try AgentHubMemberBindingStore.canonicalHubURL(hubURL)
        guard canonical == hubURL else { throw AgentExecutorAuthenticationError.invalidIdentity }
        self.hubURL = hubURL
        self.executorID = executorID
        self.backend = backend
        let digest = Self.hex(Data(SHA256.hash(data: Data(hubURL.utf8))))
        self.account = "collaboration-executor:" + digest + ":" + AgentExecutorCommand.wireID(executorID)
    }

    public func preparePairingPublicKey() async throws -> String {
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try await load()
        } catch AgentVaultError.missing {
            let fresh = Curve25519.Signing.PrivateKey()
            do {
                try await backend.insert(account: account, secret: fresh.rawRepresentation)
            } catch AgentVaultError.duplicate {
                // A concurrent explicit pairing may have won. Read its key;
                // never overwrite an existing device identity.
            }
            key = try await load()
        }
        return Self.hex(key.publicKey.rawRepresentation)
    }

    public func sign(_ command: AgentExecutorCommand, ownerID: Int,
                     now: Date = Date(), nonce: UUID = UUID()) async throws -> AgentSignedExecutorCommand {
        guard ownerID > 0, now.timeIntervalSince1970.isFinite,
              now.timeIntervalSince1970 >= 0,
              now.timeIntervalSince1970 < Double(Int64.max) else {
            throw AgentExecutorAuthenticationError.invalidIdentity
        }
        let key = try await load()
        let payload = try command.payload()
        let issuedAt = Int64(now.timeIntervalSince1970.rounded(.down))
        let device = AgentExecutorCommand.wireID(executorID)
        let nonceID = AgentExecutorCommand.wireID(nonce)
        let bytes = Data(["pack-collaboration-executor-v1", String(ownerID), device,
                          String(issuedAt), nonceID, payload].joined(separator: "\n").utf8)
        let signature = try key.signature(for: bytes)
        return .init(hubURL: hubURL, executorID: device, issuedAt: issuedAt,
                     nonce: nonceID, payload: payload, signature: Self.hex(signature))
    }

    private func load() async throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: await backend.read(account: account))
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
