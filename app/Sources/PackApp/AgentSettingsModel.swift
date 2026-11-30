import Foundation
import SwiftUI
import PackCore

/// One owner for all Settings windows in this process. No secret is published
/// or stored in preferences; only the transient SecureField draft holds input.
@MainActor
final class AgentSettingsModel: ObservableObject {
    static let shared = AgentSettingsModel()

    @Published private(set) var profiles: [AgentProfile] = []
    @Published private(set) var availability: [UUID: AgentCredentialAvailability] = [:]
    @Published private(set) var pending: AgentProvisioningIntent?
    @Published private(set) var recoveryState: AgentProvisioningRecoveryState?
    @Published private(set) var busy = false
    @Published private(set) var testing = false
    @Published private(set) var ready = false
    @Published private(set) var notice = ""
    @Published private(set) var testResult: String?
    @Published private(set) var testProfileID: UUID?

    private var store: AgentRegistryStore?
    private let vault = AgentCredentialVault()
    private var operation: Task<Void, Never>?

    private init() {}

    static let supportedProviders = ["openai", "gemini-api"]

    private func openStore() throws -> AgentRegistryStore {
        if let store { return store }
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
        let directory = base.appendingPathComponent("com.cyou.pack.agent-profiles", isDirectory: true)
        // Never chmod, replace or reset an existing store on failure.
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // The Registry initializer validates the existing directory and files.
        }
        let opened = try AgentRegistryStore(directory: directory)
        store = opened
        ready = true
        return opened
    }

    private func reload(_ store: AgentRegistryStore) async {
        profiles = await store.list()
        pending = await store.pendingProvisioningIntent()
        recoveryState = nil
        if pending != nil {
            recoveryState = try? await store.inspectPendingProvisioning(vault: vault)
        }
        var next: [UUID: AgentCredentialAvailability] = [:]
        for profile in profiles where profile.mode == .officialAPI {
            do {
                let state = try await store.apiCredentialAvailability(id: profile.id, vault: vault)
                next[profile.id] = state
            } catch {
                // An unreadable vault is neither available nor confirmed missing.
            }
        }
        availability = next
    }

    private func run(test: Bool = false, success: String,
                     _ action: @escaping @MainActor (AgentRegistryStore) async throws -> Void) {
        guard !busy else { return }
        busy = true
        testing = test
        notice = ""
        testResult = nil
        testProfileID = nil
        operation = Task {
            defer {
                busy = false
                testing = false
                operation = nil
            }
            do {
                let store = try openStore()
                do {
                    try await action(store)
                    try Task.checkCancellation()
                    notice = success
                } catch {
                    notice = Self.message(for: error, cancelled: Task.isCancelled)
                }
                await reload(store)
            } catch {
                ready = false
                notice = "无法打开本机 Agent 存储。请检查目录权限或恢复记录；未重置任何数据。"
            }
        }
    }

    func refresh() { run(success: "") { _ in } }

    private static func validModel(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 &&
        value.unicodeScalars.allSatisfy { $0.value >= 33 && $0.value != 127 }
    }

    func add(provider: String, name: String, model: String, key: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, Self.supportedProviders.contains(provider), !name.isEmpty,
              name.utf8.count <= 256, Self.validModel(model), !key.isEmpty else {
            return
        }
        let id = UUID()
        let profile = AgentProfile(id: id, providerID: provider, displayName: name,
                                   mode: .officialAPI, modelID: model,
                                   credentialReference: .forProfile(id: id, mode: .officialAPI),
                                   contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
        run(success: "Agent 已保存。尚未发出 API 请求。") { store in
            try await store.provisionAPIProfile(profile, apiKey: key, vault: self.vault)
        }
    }

    func edit(id: UUID, name: String, model: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !name.isEmpty, name.utf8.count <= 256, Self.validModel(model) else { return }
        run(success: "配置已保存。") { store in
            guard var profile = await store.list().first(where: { $0.id == id }),
                  profile.mode == .officialAPI else { throw AgentRegistryError.unknownProfile }
            profile.displayName = name
            profile.modelID = model
            try await store.update(profile)
        }
    }

    func setKey(id: UUID, key: String, replacing: Bool) {
        guard !busy, !key.isEmpty else { return }
        run(success: replacing ? "本地密钥已替换。" : "本地密钥已恢复。") { store in
            if replacing {
                try await store.rotateAPICredential(id: id, apiKey: key, vault: self.vault)
            } else {
                try await store.restoreAPICredential(id: id, apiKey: key, vault: self.vault)
            }
        }
    }

    func disconnect(id: UUID) {
        run(success: "已断开本地凭证，Agent 配置仍保留。") { store in
            try await store.disconnectAPICredential(id: id, vault: self.vault)
        }
    }

    func remove(id: UUID) {
        run(success: "已删除断开的 Agent 配置。") { store in
            try await store.removeDisconnectedAPIProfile(id: id, vault: self.vault)
        }
    }

    func acknowledge(operationID: UUID) {
        run(success: "已清理确认可恢复的记录。") { store in
            try await store.acknowledgeResolvedProvisioning(operationID: operationID, vault: self.vault)
        }
    }

    func resolveOrphan(intent: AgentProvisioningIntent, key: String,
                       name: String, model: String, discard: Bool) {
        guard !busy, !key.isEmpty, pending == intent else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard discard || Self.validFields(name: name, model: model) else { return }
        let resolution: AgentOrphanResolution
        if discard {
            resolution = .discard
        } else {
            let profile = AgentProfile(id: intent.profileID, providerID: intent.providerID,
                                       displayName: name, mode: .officialAPI, modelID: model,
                                       credentialReference: .forProfile(id: intent.profileID, mode: .officialAPI),
                                       contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
            resolution = .adopt(profile)
        }
        run(success: discard ? "已删除核验匹配的本地孤立凭证。" : "已恢复 Agent 配置，原密钥未被替换。") { store in
            try await store.resolveOrphanedProvisioning(operationID: intent.operationID,
                                                       apiKey: key, resolution: resolution, vault: self.vault)
        }
    }

    func test(id: UUID) {
        run(test: true, success: "服务商已返回测试响应。") { store in
            let client = AgentProviderClient(registry: store, vault: self.vault)
            // Fixed, synthetic probe. Never send room messages, files, or memory.
            let request = AgentChatRequest(messages: [.init(role: .user, text: "Reply with OK.")],
                                           maxOutputTokens: 128, timeoutSeconds: 60)
            let result = try await client.send(request, profileID: id)
            try Task.checkCancellation()
            self.testProfileID = id
            self.testResult = String(result.text.prefix(4096))
        }
    }

    func cancelTest() {
        guard testing else { return }
        operation?.cancel()
        notice = "已请求停止本地测试；远端处理或计费可能已经发生。"
    }

    static func validFields(name: String, model: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !n.isEmpty && n.utf8.count <= 256 &&
            validModel(model.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func message(for error: Error, cancelled: Bool) -> String {
        if cancelled || error is CancellationError {
            return "本地测试已取消；不能保证远端请求停止或免除费用。"
        }
        if let error = error as? AgentProviderError {
            switch error {
            case .authenticationRejected: return "服务商拒绝认证，请检查密钥和账户权限。"
            case .rateLimited: return "服务商限流或额度受限，未自动重试。"
            case .missingModel: return "请填写账户可用的模型 ID。"
            case .recoveryPending: return "该 Agent 有待处理的恢复记录。"
            case .unsupportedProvider, .unsupportedMode, .chatCapabilityDisabled:
                return "此 Agent 当前不支持 API 文本测试。"
            default: return "API 测试未确认成功。请检查模型、网络及服务商状态；未自动重试。"
            }
        }
        if let error = error as? AgentVaultError {
            switch error {
            case .missing: return "本地密钥不存在，请恢复密钥。"
            case .duplicate: return "密钥已存在，请使用替换而不是恢复。"
            case .invalidSecret: return "密钥格式无效。"
            default: return "钥匙串操作未确认成功，请检查系统权限。"
            }
        }
        if let error = error as? AgentProvisioningError {
            switch error {
            case .credentialStillPresent: return "请先显式断开凭证，再删除 Agent。"
            case .recoveryCredentialMismatch: return "输入的密钥与待恢复凭证不匹配，未处置。"
            case .recoveryIdentityMismatch, .orphanRecoveryNotApplicable: return "恢复身份或状态已改变，请刷新核对。"
            case .recoveryPending, .credentialCleanupRequired, .recoveryJournalCleanupRequired:
                return "存在待核验的恢复记录；请先刷新检查，不要重复创建。"
            default: return "恢复操作未完成；原有数据不会被自动重置。"
            }
        }
        return "操作未确认成功。请刷新检查状态后再试。"
    }
}
