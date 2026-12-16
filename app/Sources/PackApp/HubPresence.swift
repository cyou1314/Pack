import CryptoKit
import Darwin
import SwiftUI

/// Private trial only. Fresh process keys, not a Google identity or a grant to
/// execute work. Pin the responding Hub through a one-use local workspace file.
@MainActor
final class HubPresenceSession {
    struct Request: Encodable {
        let action: String
        let workspace: String
        let key: String
        let nonce: String
        let ticket: String
        let target: String
    }

    struct Device: Decodable, Identifiable {
        let id: String
        let age: Int // milliseconds as observed at the Hub; -1 means unknown

        func recent(elapsed: Duration) -> Bool {
            age >= 0 && elapsed >= .zero && elapsed < .milliseconds(90_000 - age)
        }
    }

    private struct Receipt: Decodable {
        let digest: String
        let workspace: String
        let next: String
        let devices: [Device]
    }

    enum Problem: Error { case inactive, invalid }
    typealias Exchange = @MainActor (String, String) async throws -> [String: Any]
    private let session: PackTrialLaunch.Session
    private let key = Curve25519.Signing.PrivateKey()
    private let exchange: Exchange
    private var server: Curve25519.Signing.PublicKey?
    private var ticket = ""
    private var retired = false
    private(set) var busy = false
    private(set) var devices = [Device]()
    private(set) var observed = ContinuousClock().now

    var id: String { Self.digest(key.publicKey.rawRepresentation) }

    init(session: PackTrialLaunch.Session, exchange: @escaping Exchange) {
        self.session = session
        self.exchange = exchange
    }

    static func local(_ state: AppState, session: PackTrialLaunch.Session,
                      expected target: AgentRoomReplyTarget) throws -> HubPresenceSession {
        guard state.agentReplyTarget() == target,
              SharedHubPreflight.inspect(session, launched: PackTrialLaunch.current.session,
                  active: state.mediaTrialSession, ownerEndpoint: target.hubURL).permitsLocalPresence else {
            throw Problem.inactive
        }
        let client = try state.collaborationClient(for: target)
        return HubPresenceSession(session: session) { [weak state] packet, proof in
            @MainActor func stillLocal(_ state: AppState) -> Bool {
                state.agentReplyTarget() == target && SharedHubPreflight.inspect(session,
                    launched: PackTrialLaunch.current.session, active: state.mediaTrialSession,
                    ownerEndpoint: target.hubURL).permitsLocalPresence
            }
            guard let state, stillLocal(state) else { throw Problem.inactive }
            let response = try await client.roomWorkerCall("trial_device_presence", ["packet": packet, "proof": proof])
            guard stillLocal(state) else { throw Problem.inactive }
            return response
        }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func valid(_ value: String, count: Int = 64) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func unhex(_ hex: String) throws -> Data {
        guard valid(hex, count: 128) else { throw Problem.invalid }
        var value = Data()
        var rest = hex[...]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { throw Problem.invalid }
            value.append(byte)
            rest = rest.dropFirst(2)
        }
        return value
    }

    /// Every reply is pinned, challenge-bound and one-use. Never retry with a
    /// lost token; a fresh explicit opt-in creates a different identity.
    func perform(_ action: String, target: String = "") async throws {
        guard !busy, !retired, (action == "register") == (server == nil) else { throw Problem.inactive }
        try Task.checkCancellation()
        busy = true
        var accepted = false
        defer {
            busy = false
            if !accepted || action == "disconnect" {
                retired = true
                devices = []
                ticket = ""
            }
        }
        let nonce = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let request = Request(action: action, workspace: session.id,
                              key: key.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined(),
                              nonce: nonce, ticket: ticket, target: target)
        let bytes = try JSONEncoder().encode(request)
        let digest = Self.digest(bytes)
        let proof = try key.signature(for: Data("PackTrialPresenceRequest/v1|".utf8) + bytes)
        let url = session.workspace.appendingPathComponent(".pack-presence-" + nonce)
        var challenge: FileHandle?
        defer {
            if let challenge {
                try? challenge.close()
                try? FileManager.default.removeItem(at: url)
            }
        }
        if action == "register" {
            // Only the challenge digest and a public key touch disk. Use the
            // original open descriptor for read-back, not a returned URL.
            let fd = Darwin.open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            guard fd >= 0 else { throw Problem.invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            challenge = handle
            try handle.write(contentsOf: Data(digest.utf8))
        }
        let start = ContinuousClock().now
        let response = try await exchange(String(decoding: bytes, as: UTF8.self),
                                          proof.map { String(format: "%02x", $0) }.joined())
        try Task.checkCancellation()
        if let challenge {
            guard let bytes = try challenge.read(upToCount: 33), bytes.count == 32 else { throw Problem.invalid }
            server = try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
        }
        guard let server, let data = response["payload"] as? String, data.utf8.count <= 48_000,
              let payload = Data(base64Encoded: data), let signature = response["signature"] as? String,
              server.isValidSignature(try Self.unhex(signature), for: Data("PackTrialPresenceReceipt/v1|".utf8) + payload),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: payload),
              receipt.workspace == session.id, receipt.digest == digest,
              receipt.devices.count <= 256,
              Set(receipt.devices.map(\.id)).count == receipt.devices.count,
              receipt.devices.allSatisfy({ Self.valid($0.id) && (-1...90_000).contains($0.age) }),
              receipt.devices.contains(where: { $0.id == self.id }) == (action != "disconnect"),
              action != "revoke" || !receipt.devices.contains(where: { $0.id == target }),
              (action == "disconnect" ? receipt.next.isEmpty : Self.valid(receipt.next))
        else { throw Problem.invalid }
        ticket = receipt.next
        devices = receipt.devices
        observed = start
        accepted = true
    }
}

@MainActor
final class HubPresenceMonitor: ObservableObject {
    struct StartScope: Equatable {
        let session: PackTrialLaunch.Session
        let target: AgentRoomReplyTarget
    }

    struct StartReview: Equatable {
        fileprivate let id: UUID
        let scope: StartScope
    }

    @Published private(set) var active: HubPresenceSession?
    @Published private(set) var busy = false
    @Published private(set) var note = ""
    private var timer: Task<Void, Never>?
    private var pending: StartReview?

    func prepare(_ scope: StartScope?) -> StartReview? {
        pending = nil
        guard active == nil, !busy, let scope,
              scope.target.hubURL == PackTrialLaunch.hubURL else { return nil }
        let review = StartReview(id: UUID(), scope: scope)
        pending = review
        return review
    }

    func start(_ review: StartReview, current: StartScope?,
               open: @MainActor (StartScope) throws -> HubPresenceSession) {
        guard active == nil, !busy, pending == review else { return }
        pending = nil // The explicit review is consumed, even on loss or mismatch.
        guard current == review.scope else {
            note = "本机工作区或群主连接已变化。未登记，请重新核对后开启。"
            return
        }
        do {
            let channel = try open(review.scope)
            active = channel
            update(channel, action: "register")
        } catch { note = "请先连接当前试用目录的本机 Hub，并确认群主身份。" }
    }

    func revoke(_ peer: String, in channel: HubPresenceSession) {
        guard active === channel, !busy, peer != channel.id,
              channel.devices.contains(where: { $0.id == peer }) else { return }
        update(channel, action: "revoke", target: peer)
    }

    private func update(_ channel: HubPresenceSession, action: String, target: String = "") {
        timer?.cancel()
        busy = true
        note = action == "register" ? "正在登记本机临时会话并核对首次心跳…" : ""
        timer = Task { [weak self] in
            do {
                try await channel.perform(action, target: target)
                if action == "register" { try await channel.perform("beat") }
                try Task.checkCancellation()
                guard let self, self.active === channel else { return }
                self.busy = false
                self.note = action == "revoke" ? "本机 Hub 已回执：该试用会话的心跳资格已撤销。Google 名录未作更改。" : ""
                try await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, self.active === channel else { return }
                self.update(channel, action: "beat")
            } catch {
                guard let self, !Task.isCancelled, self.active === channel else { return }
                self.active = nil
                self.busy = false
                self.note = action == "revoke"
                    ? "撤销结果未确认，本机已停止心跳。重新确认开启后再核对，不会自动重复撤销。"
                    : "本机心跳已停止，登记或回执结果未确认。检查本机 Hub 后需重新确认；不会自动重连。"
            }
        }
    }

    func stop() {
        pending = nil
        guard let channel = active else { return }
        timer?.cancel()
        timer = nil
        active = nil
        busy = false
        note = "本机已停止；未确认退出的会话将在最后一次心跳 90 秒后显示为未知。"
        if !channel.busy { Task { try? await channel.perform("disconnect") } }
    }
}

@MainActor
struct HubPresencePanel: View {
    @ObservedObject var state: AppState
    let session: PackTrialLaunch.Session
    @StateObject private var monitor = HubPresenceMonitor()
    @State private var requested: HubPresenceMonitor.StartReview?
    @State private var selection: Selection?

    private struct Selection { let peer: String; let channel: HubPresenceSession }

    private var currentScope: HubPresenceMonitor.StartScope? {
        guard let target = state.agentReplyTarget(),
              SharedHubPreflight.inspect(session, launched: PackTrialLaunch.current.session,
                  active: state.mediaTrialSession, ownerEndpoint: target.hubURL).permitsLocalPresence else { return nil }
        return .init(session: session, target: target)
    }

    private func reset() {
        requested = nil
        selection = nil
        monitor.stop()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            SharedHubPreflightPanel(state: state, session: session)
            Text("本机 Hub 会话预览").bold()
            Text("仅显示同一私有试用目录的会话，不是 Google 设备列表。心跳不授予任务或付款权限。")
                .font(.caption).foregroundStyle(.secondary)
            if let channel = monitor.active {
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    let age = channel.observed.duration(to: ContinuousClock().now)
                    let recent = channel.devices.contains { $0.id == channel.id && $0.recent(elapsed: age) }
                    Text(recent ? "本机 Hub：近 90 秒的心跳已核对" : "本机 Hub：心跳未核对或已过期")
                        .font(.caption)
                    ForEach(channel.devices) { peer in
                        HStack {
                            Text((peer.id == channel.id ? "本次 " : "会话 ") + String(peer.id.prefix(8)))
                            Text(peer.recent(elapsed: age)
                                 ? "近 90 秒有心跳" : "已登记 · 活跃未知")
                            if peer.id != channel.id {
                                Button("撤销此会话") { selection = Selection(peer: peer.id, channel: channel) }
                                    .disabled(monitor.busy)
                            }
                        }
                    }
                }
                Button("停止并退出") { monitor.stop() }
            } else {
                Text(currentScope == nil ? "本机 Hub：连接或群主身份未核对" : "本机 Hub：尚未核对本次心跳")
                    .font(.caption)
                Button("确认开启本机心跳…") { requested = monitor.prepare(currentScope) }
                    .disabled(currentScope == nil)
            }
            if !monitor.note.isEmpty { Text(monitor.note).font(.caption) }
        }
        .confirmationDialog("向当前本机 Hub 登记临时会话？", isPresented: Binding(
            get: { requested != nil }, set: { if !$0 { requested = nil } }
        ), presenting: requested) { review in
            Button("确认开启") {
                monitor.start(review, current: currentScope) { approved in
                    try HubPresenceSession.local(state, session: approved.session, expected: approved.target)
                }
            }
        } message: { review in
            Text("仅当前试用目录和群组「\(review.scope.target.room)」。使用随机会话标识，每 30 秒向本机 Hub 发心跳；回执丢失不会自动重连。不上传设备名称，不开启远程服务。")
        }
        .confirmationDialog("仅撤销此会话的心跳资格？", isPresented: Binding(
            get: { selection != nil }, set: { if !$0 { selection = nil } }
        ), presenting: selection) { item in
            Button("确认撤销", role: .destructive) { monitor.revoke(item.peer, in: item.channel) }
        } message: { item in
            Text("会话 \(String(item.peer.prefix(8))) 不再能用原凭证发心跳；不撤销账号、删除备份或禁用设备重新登记。")
        }
        .onDisappear { reset() }
        .onReceive(state.$connected) { connected in if !connected { reset() } }
        .onChange(of: currentScope) { _, _ in reset() }
        .onChange(of: state.collaborationScope) { _, _ in reset() }
    }
}
