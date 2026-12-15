import CryptoKit
import Foundation
import PackCore
import SwiftUI

/// Read-only diagnostics. There is deliberately no transition to connected,
/// nor a way to turn a diagnostic into a Hub client or a dispatch credential.
@MainActor
final class SharedHubPreflight {
    enum Report: Equatable {
        case contextChanged, ownerUnavailable, localOnly, offlineProofOnly

        var text: String {
            switch self {
            case .contextChanged: return "试用目录或连接目标不匹配，已停止检查。"
            case .ownerUnavailable: return "当前没有可用的群主会话，不能核对共享条件。"
            case .localOnly: return "当前 Hub 只支持本机试用目录。重启后会话密钥改变，不能用来识别另一台 Mac。"
            case .offlineProofOnly: return "仅离线证明相符。未连接、未登记，不能据此判断设备在线。"
            }
        }

        var permitsLocalPresence: Bool { self == .localOnly }
    }

    static func inspect(_ session: PackTrialLaunch.Session, launched: PackTrialLaunch.Session?,
                        active: PackTrialLaunch.Session?, ownerEndpoint: String?) -> Report {
        guard session == launched, session == active else { return .contextChanged }
        guard let ownerEndpoint else { return .ownerUnavailable }
        return ownerEndpoint == PackTrialLaunch.hubURL ? .localOnly : .contextChanged
    }

    // Contract for an independent, trusted provisioning layer; NOT wire data.
    // Production has no issuer yet. Never populate from Hub responses, Drive,
    // discovery, Google sign-in, trial IDs or shared owner bearer credentials.
    struct Pin: Equatable {
        struct Device: Equatable {
            let id: UUID
            let generation: UUID
            let publicKey: Data
        }

        let endpoint: String
        let hubKeySHA256: Data
        let owner: UUID
        let workspace: UUID
        let authorityGeneration: UUID
        let local: Device
        let peer: Device
    }

    /// Independently authenticated current state must agree with the user's
    /// out-of-band approval both before and after the challenge. The binding
    /// must be withdrawn on any device removal, key change or owner logout.
    struct Evidence {
        let tlsEndpoint: String
        let hubPublicKey: Data
        let activeOwnerPair: Pin?
    }

    enum Refusal: Error { case unapproved, mismatched, expired, invalidProof }
    private let pin: Pin
    private let start: ContinuousClock.Instant
    private let wall: Date
    private var consumed = false
    private let challenge: Data

    private static func matches(_ pin: Pin, _ evidence: Evidence) -> Bool {
        pin == evidence.activeOwnerPair && pin.endpoint == evidence.tlsEndpoint
            && evidence.hubPublicKey.count == 65
            && Data(SHA256.hash(data: evidence.hubPublicKey)) == pin.hubKeySHA256
            && evidence.hubPublicKey != pin.local.publicKey && evidence.hubPublicKey != pin.peer.publicKey
    }

    /// Retain Pack's existing HTTPS allowlist, with one canonical DNS label
    /// and literal path. No redirects, alternate encodings or rediscovery.
    private static func canonical(_ endpoint: String) -> Bool {
        guard endpoint.utf8.count <= 100, endpoint.hasPrefix("https://"),
              endpoint.hasSuffix(".pinggy-free.link/mcp") else { return false }
        let label = endpoint.dropFirst(8).dropLast(".pinggy-free.link/mcp".count)
        return (1...63).contains(label.utf8.count) && !label.hasPrefix("xn--")
            && !label.hasPrefix("-") && !label.hasSuffix("-")
            && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            && PackHubURLPolicy.isAllowed(endpoint)
    }

    init(approved: Pin?, current: Evidence,
         now: ContinuousClock.Instant = ContinuousClock().now, date: Date = Date()) throws {
        guard let pin = approved else { throw Refusal.unapproved }
        guard Self.canonical(pin.endpoint), Self.matches(pin, current),
              pin.local.id != pin.peer.id, pin.local.publicKey != pin.peer.publicKey,
              pin.local.publicKey.count == 65, pin.peer.publicKey.count == 65
        else { throw Refusal.mismatched }
        self.pin = pin
        start = now
        wall = date
        // Fixed field order, canonical public P-256 keys, UUIDs and Base64.
        // None of these fields can contain the separator. No private data.
        let fields = ["PackSharedPresence/v1", UUID().uuidString, pin.endpoint,
                      pin.hubKeySHA256.base64EncodedString(), pin.owner.uuidString,
                      pin.workspace.uuidString, pin.authorityGeneration.uuidString,
                      pin.local.id.uuidString, pin.local.generation.uuidString,
                      pin.local.publicKey.base64EncodedString(), pin.peer.id.uuidString,
                      pin.peer.generation.uuidString, pin.peer.publicKey.base64EncodedString()]
        challenge = Data(fields.joined(separator: "|").utf8)
    }

    var localMessage: Data { Data("local|".utf8) + challenge }
    var peerMessage: Data { Data("peer|".utf8) + challenge }

    func hubMessage(local: Data, peer: Data) -> Data {
        Data("hub|".utf8) + challenge + Data(SHA256.hash(data: local)) + Data(SHA256.hash(data: peer))
    }

    func check(current: Evidence, local: Data, peer: Data, hub: Data,
               now: ContinuousClock.Instant = ContinuousClock().now, date: Date = Date()) throws -> Report {
        guard !consumed else { throw Refusal.expired }
        consumed = true // a failed check cannot be retried against the same nonce
        let elapsed = start.duration(to: now)
        let seconds = date.timeIntervalSince(wall)
        guard elapsed >= .zero, elapsed < .seconds(30), seconds >= 0, seconds < 30
        else { throw Refusal.expired }
        guard Self.matches(pin, current) else { throw Refusal.mismatched }
        func verifies(_ key: Data, _ signature: Data, _ message: Data) -> Bool {
            guard signature.count == 64,
                  let publicKey = try? P256.Signing.PublicKey(x963Representation: key),
                  let proof = try? P256.Signing.ECDSASignature(rawRepresentation: signature)
            else { return false }
            return publicKey.isValidSignature(proof, for: message)
        }
        guard verifies(pin.local.publicKey, local, localMessage),
              verifies(pin.peer.publicKey, peer, peerMessage),
              verifies(current.hubPublicKey, hub, hubMessage(local: local, peer: peer))
        else { throw Refusal.invalidProof }
        return .offlineProofOnly
    }
}

@MainActor
struct SharedHubPreflightPanel: View {
    @ObservedObject var state: AppState
    let session: PackTrialLaunch.Session
    @State private var expanded = false

    var body: some View {
        DisclosureGroup("跨设备 Hub · 未启用", isExpanded: $expanded) {
            if expanded {
                let report = SharedHubPreflight.inspect(session, launched: PackTrialLaunch.current.session,
                    active: state.mediaTrialSession, ownerEndpoint: state.agentReplyTarget()?.hubURL)
                VStack(alignment: .leading, spacing: 4) {
                    Text(report.text)
                    Text("尚需在两台 Mac 分别确认相同的 HTTPS 地址和长期 Hub 公钥指纹，并验证同一群主、同一工作空间与两份未撤销的独立设备凭证。")
                    Text("这里只检查本机状态，不发网络请求。请勿复制群主令牌或试用目录。Google 设备登记不能替代配对。")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onDisappear { expanded = false }
    }
}
