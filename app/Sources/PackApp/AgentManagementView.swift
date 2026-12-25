import SwiftUI
import PackCore

@MainActor
private final class AgentManagementModel: ObservableObject {
    static let shared = AgentManagementModel()

    private init() {}

    @Published private(set) var profiles: [AgentProfile] = []
    @Published private(set) var credentialAvailability: [UUID: AgentCredentialAvailability] = [:]
    @Published private(set) var hubBindings: [AgentHubMemberBinding] = []
    @Published private(set) var pendingHubRegistrations: [AgentHubPendingRegistration] = []
    @Published private(set) var nativeSessionConfirmed: [UUID: Bool] = [:]
    @Published private(set) var activeNativeSessionIDs: Set<UUID> = []
    @Published private(set) var pendingRecoveryState: AgentProvisioningRecoveryState?
    @Published private(set) var pendingRecoveryOperationID: UUID?
    @Published private(set) var pendingRecoveryIntent: AgentProvisioningIntent?
    @Published private(set) var unresolvedExecutions: [AgentExecutionRecord] = []
    @Published private(set) var completedExecutions: [AgentExecutionRecord] = []
    @Published var statusMessage = ""
    @Published var errorMessage = ""

    private var registry: AgentRegistryStore?
    private var providerClient: AgentProviderClient?
    private var agentDirectory: URL?
    private var hubBindingStore: AgentHubMemberBindingStore?
    private var workspaceLease: AgentWorkspaceLease?
    private var executionJournal: AgentExecutionJournal?
    private var costLedger: AgentCostLedger?
    private var executionRequestStore: AgentExecutionRequestStore?
    private let vault = AgentCredentialVault()
    private let hubTokenVault = AgentHubMemberTokenVault()

    private func validateDirectory(_ url: URL, requirePrivate: Bool) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw AgentRegistryError.unsafeStorage
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw AgentRegistryError.unsafeStorage
        }
        if requirePrivate {
            guard let permissions = attributes[.posixPermissions] as? NSNumber,
                  permissions.intValue & 0o077 == 0 else {
                throw AgentRegistryError.unsafeStorage
            }
        }
    }

    private func services() throws -> (AgentRegistryStore, AgentProviderClient) {
        if let registry, let providerClient {
            return (registry, providerClient)
        }

        let fileManager = FileManager.default
        let support = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true)
        let packDirectory = support.appendingPathComponent("Pack", isDirectory: true)
        try fileManager.createDirectory(
            at: packDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try validateDirectory(packDirectory, requirePrivate: false)

        let agentDirectory = packDirectory.appendingPathComponent("Agents", isDirectory: true)
        try fileManager.createDirectory(
            at: agentDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try validateDirectory(agentDirectory, requirePrivate: true)

        // Acquire before reading registry, journal, or ledger snapshots.
        let lease = try AgentWorkspaceLease(directory: agentDirectory)
        let store = try AgentRegistryStore(directory: agentDirectory)
        let journal = try AgentExecutionJournal(directory: agentDirectory)
        let ledger = try AgentCostLedger(directory: agentDirectory)
        let requestStore = try AgentExecutionRequestStore(directory: agentDirectory)
        let client = AgentProviderClient(registry: store, vault: vault,
                                         journal: journal, requestStore: requestStore,
                                         costLedger: ledger)
        self.agentDirectory = agentDirectory
        workspaceLease = lease
        executionJournal = journal
        costLedger = ledger
        executionRequestStore = requestStore
        registry = store
        providerClient = client
        return (store, client)
    }

    private func bindingServices() throws -> AgentHubMemberBindingStore {
        if let hubBindingStore { return hubBindingStore }
        if agentDirectory == nil { _ = try services() }
        guard let agentDirectory else { throw AgentHubBindingError.unsafeStorage }
        let store = try AgentHubMemberBindingStore(directory: agentDirectory)
        hubBindingStore = store
        return store
    }

    func hubBinding(profileID: UUID, hubURL: String) -> AgentHubMemberBinding? {
        guard let canonical = try? AgentHubMemberBindingStore.canonicalHubURL(hubURL) else {
            return nil
        }
        return hubBindings.first {
            $0.profileID == profileID && $0.hubURL == canonical
        }
    }

    func registerWithHub(profileID: UUID, state: AppState) async -> Bool {
        errorMessage = ""
        guard let profile = profiles.first(where: { $0.id == profileID }),
              profile.mode == .officialAPI else {
            errorMessage = AgentHubBindingError.unsupportedProfile.localizedDescription
            return false
        }
        guard pendingRecoveryState == nil else {
            errorMessage = "请先完成凭证恢复核对，再登记 Hub Agent。"
            return false
        }
        guard credentialAvailability[profileID] == .available else {
            errorMessage = "请先恢复本机 API Key；凭证不可用时不能完成 Hub 身份绑定。"
            return false
        }
        do {
            let store = try bindingServices()
            let binding = try await state.registerAgentHubMember(
                profile: profile, bindingStore: store, tokenVault: hubTokenVault)
            hubBindings = await store.list()
            pendingHubRegistrations = (try? await store.pendingRegistrations()) ?? []
            statusMessage = "\(profile.displayName) 已绑定到 Hub 成员 \(binding.memberName)。当前只完成身份绑定，自动执行仍关闭。"
            return true
        } catch {
            let message = Self.describe(error)
            await state.refresh()
            await refresh()
            errorMessage = message
            return false
        }
    }

    func unbindFromHub(profileID: UUID, hubURL: String, state: AppState) async -> Bool {
        errorMessage = ""
        do {
            let store = try bindingServices()
            guard let binding = try await store.binding(profileID: profileID, hubURL: hubURL) else {
                throw AgentHubBindingError.unknownBinding
            }
            try await state.removeAgentHubMember(
                binding, bindingStore: store, tokenVault: hubTokenVault)
            hubBindings = await store.list()
            statusMessage = "已从当前 Hub 移除该 Agent 成员身份；API Key 保持不变。"
            return true
        } catch {
            let message = Self.describe(error)
            await state.refresh()
            await refresh()
            errorMessage = message
            return false
        }
    }

    func reconcilePendingHubRegistration(
        profileID: UUID, hubURL: String, state: AppState
    ) async -> Bool {
        errorMessage = ""
        do {
            let store = try bindingServices()
            guard let pending = try await store.pendingRegistration(
                profileID: profileID, hubURL: hubURL) else {
                throw AgentHubBindingError.unknownPendingRegistration
            }
            try await state.reconcilePendingAgentHubRegistration(
                pending, bindingStore: store, tokenVault: hubTokenVault)
            hubBindings = await store.list()
            pendingHubRegistrations = (try? await store.pendingRegistrations()) ?? []
            statusMessage = "已核对并清理未完成的 Hub 登记；现在可以重新登记该 Agent。"
            return true
        } catch {
            let message = Self.describe(error)
            await state.refresh()
            await refresh()
            errorMessage = message
            return false
        }
    }

    func refresh() async {
        errorMessage = ""
        do {
            let (store, client) = try services()
            profiles = await store.list()
            unresolvedExecutions = await executionJournal?.unresolvedRecords() ?? []
            completedExecutions = await executionJournal?.completedRecords(limit: 20) ?? []
            for record in completedExecutions {
                await client.reconcileCompletedResultCost(executionID: record.executionID)
            }
            if let costLedger {
                for record in unresolvedExecutions where record.state == .outcomeUnknown {
                    let reservations = await costLedger.snapshot(scopeID: record.executionID)
                    if reservations.contains(where: {
                        $0.executionID == record.executionID && $0.state == .reserved
                    }) {
                        do {
                            try await costLedger.markUnknown(executionID: record.executionID)
                        } catch {
                            errorMessage = "未知结果的本地费用预留更新失败：\(Self.describe(error))"
                        }
                    }
                }
            }
            let preparedIDs = Set(unresolvedExecutions.filter { $0.state == .prepared }
                .map(\.executionID))
            do {
                try executionRequestStore?.retainOnly(preparedIDs)
            } catch {
                errorMessage = "本机待继续请求清理失败：\(Self.describe(error))"
            }
            do {
                let bindingStore = try bindingServices()
                hubBindings = await bindingStore.list()
            } catch {
                hubBindings = []
                errorMessage = "Hub 绑定记录读取失败：\(Self.describe(error))"
            }
            do {
                let bindingStore = try bindingServices()
                pendingHubRegistrations = try await bindingStore.pendingRegistrations()
            } catch {
                pendingHubRegistrations = []
                errorMessage = "Hub 待处理登记读取失败：\(Self.describe(error))"
            }
            nativeSessionConfirmed = Dictionary(uniqueKeysWithValues: profiles
                .filter { $0.mode == .nativeAccount }
                .map { ($0.id, AgentNativeSessionStore.isConfirmed(profileID: $0.id)) })

            if let intent = await store.pendingProvisioningIntent() {
                pendingRecoveryIntent = intent
                pendingRecoveryOperationID = intent.operationID
                pendingRecoveryState = nil
                pendingRecoveryState = try await store.inspectPendingProvisioning(vault: vault)
            } else {
                pendingRecoveryIntent = nil
                pendingRecoveryOperationID = nil
                pendingRecoveryState = nil
            }

            var availability: [UUID: AgentCredentialAvailability] = [:]
            for profile in profiles where profile.mode == .officialAPI {
                do {
                    availability[profile.id] = try await store.apiCredentialAvailability(
                        id: profile.id, vault: vault)
                } catch {
                    // Unknown is intentionally distinct from a missing Keychain item.
                    errorMessage = Self.describe(error)
                }
            }
            credentialAvailability = availability
            statusMessage = "已加载 \(profiles.count) 个 Agent 配置"
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    func addAPIProfile(providerID: String, displayName: String,
                       modelID: String, apiKey: String) async -> UUID? {
        errorMessage = ""
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !model.isEmpty, !apiKey.isEmpty else {
            errorMessage = "显示名称、模型 ID 和 API Key 均为必填项"
            return nil
        }
        guard ["openai", "gemini-api"].contains(providerID) else {
            errorMessage = "当前界面只开放 OpenAI 与 Gemini 官方 API"
            return nil
        }

        do {
            let (store, _) = try services()
            let profileID = UUID()
            let profile = AgentProfile(
                id: profileID,
                providerID: providerID,
                displayName: name,
                mode: .officialAPI,
                modelID: model,
                credentialReference: .forProfile(id: profileID, mode: .officialAPI),
                contextBoundary: .packWorkspace,
                memoryBoundary: .packManaged,
                enabledCapabilities: [.chat])
            try await store.provisionAPIProfile(profile, apiKey: apiKey, vault: vault)
            await refresh()
            statusMessage = "\(name) 已添加，API Key 已写入本机钥匙串"
            return profileID
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return nil
        }
    }

    func addNativeProfile(providerID: String, displayName: String) async -> UUID? {
        errorMessage = ""
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            errorMessage = "显示名称不能为空"
            return nil
        }
        guard ["chatgpt", "gemini", "doubao"].contains(providerID) else {
            errorMessage = "该服务商暂未开放原生账号会话"
            return nil
        }
        do {
            let (store, _) = try services()
            let profileID = UUID()
            let profile = AgentProfile(
                id: profileID,
                providerID: providerID,
                displayName: name,
                mode: .nativeAccount,
                credentialReference: .forProfile(id: profileID, mode: .nativeAccount),
                contextBoundary: .providerAccount,
                memoryBoundary: .providerManaged,
                enabledCapabilities: [])
            try await store.insert(profile)
            await refresh()
            statusMessage = "\(name) 已创建独立原生账号配置；尚未验证登录状态"
            return profileID
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return nil
        }
    }

    func openNativeSession(id: UUID) -> Bool {
        guard profiles.contains(where: { $0.id == id && $0.mode == .nativeAccount }) else {
            errorMessage = "找不到原生账号 Agent"
            return false
        }
        guard activeNativeSessionIDs.insert(id).inserted else {
            errorMessage = "该 Agent 的会话已在另一个 Pack 窗口打开"
            return false
        }
        errorMessage = ""
        return true
    }

    func closeNativeSession(id: UUID) {
        activeNativeSessionIDs.remove(id)
    }

    func confirmNativeSession(id: UUID) {
        guard profiles.contains(where: { $0.id == id && $0.mode == .nativeAccount }) else { return }
        AgentNativeSessionStore.confirm(profileID: id)
        nativeSessionConfirmed[id] = true
        statusMessage = "已记录你的登录确认；Pack 未向服务商验证登录状态"
    }

    func resetNativeSessionConfirmation(id: UUID) {
        AgentNativeSessionStore.resetConfirmation(profileID: id)
        nativeSessionConfirmed[id] = false
        statusMessage = "已重置本机登录确认状态；WebKit 会话数据未清除"
    }

    func clearNativeSessionData(id: UUID) async -> Bool {
        errorMessage = ""
        guard activeNativeSessionIDs.insert(id).inserted else {
            errorMessage = "请先关闭该 Agent 的账号会话窗口"
            return false
        }
        defer { activeNativeSessionIDs.remove(id) }
        do {
            let (store, _) = try services()
            let currentProfiles = await store.list()
            guard let profile = currentProfiles.first(where: { $0.id == id }),
                  profile.mode == .nativeAccount else {
                errorMessage = "找不到原生账号 Agent"
                return false
            }
            let removed = try await AgentNativeSessionStore.remove(profileID: id)
            await refresh()
            statusMessage = removed
                ? "已清除该 Agent 的本机 WebKit 登录数据；配置保留，可重新登录"
                : "该 Agent 尚无已登记的 WebKit 会话数据；配置保留"
            return true
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return false
        }
    }

    func removeNativeProfile(id: UUID) async -> Bool {
        errorMessage = ""
        guard activeNativeSessionIDs.insert(id).inserted else {
            errorMessage = "请先关闭该 Agent 的账号会话窗口"
            return false
        }
        defer { activeNativeSessionIDs.remove(id) }
        do {
            let (store, _) = try services()
            let currentProfiles = await store.list()
            guard let profile = currentProfiles.first(where: { $0.id == id }),
                  profile.mode == .nativeAccount else {
                errorMessage = "找不到原生账号 Agent"
                return false
            }
            _ = try await AgentNativeSessionStore.remove(profileID: id)
            try await store.remove(id: id)
            await refresh()
            statusMessage = "已删除原生账号配置及 Pack 本机 WebKit 会话数据；服务商账号本身不受影响"
            return true
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return false
        }
    }

    func updateProfile(id: UUID, displayName: String, modelID: String) async -> Bool {
        errorMessage = ""
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !model.isEmpty else {
            errorMessage = "显示名称和模型 ID 不能为空"
            return false
        }
        do {
            let (store, _) = try services()
            let currentProfiles = await store.list()
            guard var profile = currentProfiles.first(where: { $0.id == id }) else {
                errorMessage = "找不到所选 Agent"
                return false
            }
            guard profile.mode == .officialAPI else {
                errorMessage = "原生账号配置不能通过 API 管理界面修改"
                return false
            }
            let unresolved = await executionJournal?.unresolvedRecords() ?? []
            let hasPreparedInvocation = unresolved.contains {
                $0.profileID == id && $0.state == .prepared
            }
            if profile.modelID?.trimmingCharacters(in: .whitespacesAndNewlines) != model,
               hasPreparedInvocation {
                errorMessage = "存在尚未发送的原请求；请先明确继续或放弃，再更改模型。"
                return false
            }
            profile.displayName = name
            profile.modelID = model
            try await store.update(profile)
            await refresh()
            statusMessage = "Agent 配置已保存"
            return true
        } catch {
            errorMessage = Self.describe(error)
            return false
        }
    }

    func updateCredential(id: UUID, apiKey: String) async -> Bool {
        errorMessage = ""
        guard !apiKey.isEmpty else {
            errorMessage = "请输入新的 API Key"
            return false
        }
        do {
            let (store, _) = try services()
            switch try await store.apiCredentialAvailability(id: id, vault: vault) {
            case .available:
                try await store.rotateAPICredential(id: id, apiKey: apiKey, vault: vault)
            case .missing:
                try await store.restoreAPICredential(id: id, apiKey: apiKey, vault: vault)
            }
            await refresh()
            statusMessage = "API Key 已更新到本机钥匙串"
            return true
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return false
        }
    }

    func disconnectCredential(id: UUID) async -> Bool {
        errorMessage = ""
        do {
            let (store, _) = try services()
            let bindingStore = try bindingServices()
            let bindings = await bindingStore.list()
            if bindings.contains(where: { $0.profileID == id }) {
                errorMessage = "请先解除此 Agent 的 Hub 成员绑定，再断开 API Key。"
                return false
            }
            let pending = try await bindingStore.pendingRegistrations()
            if pending.contains(where: { $0.profileID == id }) {
                errorMessage = "请先核对并清理此 Agent 的 Hub 待处理登记，再断开 API Key。"
                return false
            }
            try await store.disconnectAPICredential(id: id, vault: vault)
            await refresh()
            statusMessage = "本机 API Key 已断开；服务商控制台中的密钥不会被撤销"
            return true
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return false
        }
    }

    func removeDisconnectedProfile(id: UUID) async -> Bool {
        errorMessage = ""
        do {
            let (store, _) = try services()
            let bindingStore = try bindingServices()
            let bindings = await bindingStore.list()
            if bindings.contains(where: { $0.profileID == id }) {
                errorMessage = "请先解除此 Agent 的 Hub 成员绑定，再删除配置。"
                return false
            }
            let pending = try await bindingStore.pendingRegistrations()
            if pending.contains(where: { $0.profileID == id }) {
                errorMessage = "请先核对并清理此 Agent 的 Hub 待处理登记，再删除配置。"
                return false
            }
            try await store.removeDisconnectedAPIProfile(id: id, vault: vault)
            await refresh()
            statusMessage = "Agent 配置已删除"
            return true
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return false
        }
    }

    func acknowledgeResolvedRecovery() async {
        errorMessage = ""
        guard let operationID = pendingRecoveryOperationID else { return }
        do {
            let (store, _) = try services()
            try await store.acknowledgeResolvedProvisioning(
                operationID: operationID, vault: vault)
            await refresh()
            statusMessage = "已确认恢复状态并清理事务记录"
        } catch {
            errorMessage = Self.describe(error)
        }
    }

    func resolveOrphanedRecovery(apiKey: String, displayName: String,
                                 modelID: String, discard: Bool) async -> Bool {
        errorMessage = ""
        guard let intent = pendingRecoveryIntent,
              pendingRecoveryState == .orphanCredentialPresent else {
            errorMessage = "当前没有可处置的孤立凭证记录，请先刷新核对。"
            return false
        }
        guard !apiKey.isEmpty else {
            errorMessage = "请重新输入与本机孤立凭证完全匹配的 API Key。"
            return false
        }

        let resolution: AgentOrphanResolution
        if discard {
            resolution = .discard
        } else {
            let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.utf8.count <= 256,
                  !model.isEmpty, model.utf8.count <= 128,
                  model.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value != 127 }) else {
                errorMessage = "接管前必须填写有效的显示名称和模型 ID。"
                return false
            }
            let profile = AgentProfile(
                id: intent.profileID,
                providerID: intent.providerID,
                displayName: name,
                mode: .officialAPI,
                modelID: model,
                credentialReference: .forProfile(id: intent.profileID, mode: .officialAPI),
                contextBoundary: .packWorkspace,
                memoryBoundary: .packManaged,
                enabledCapabilities: [.chat])
            resolution = .adopt(profile)
        }

        do {
            let (store, _) = try services()
            try await store.resolveOrphanedProvisioning(
                operationID: intent.operationID,
                apiKey: apiKey,
                resolution: resolution,
                vault: vault)
            await refresh()
            statusMessage = discard
                ? "已删除经核验的本机孤立凭证；服务商侧密钥不受影响。"
                : "已接管经核验的孤立凭证，原密钥未被替换。"
            return true
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
            return false
        }
    }

    func preparedRequest(profileID: UUID, executionID: UUID) throws -> AgentChatRequest {
        _ = try services()
        guard let request = try executionRequestStore?.read(
            executionID: executionID, profileID: profileID) else {
            throw AgentExecutionRequestStoreError.corruptRequest
        }
        return request
    }

    func discardPreparedInvocation(profileID: UUID, executionID: UUID) async {
        do {
            _ = try services()
            guard let journal = executionJournal, let requestStore = executionRequestStore,
                  let record = await journal.record(executionID),
                  record.profileID == profileID, record.state == .prepared else {
                throw AgentExecutionJournalError.invalidTransition
            }
            try await journal.cancelBeforeDispatch(executionID)
            try requestStore.remove(executionID: executionID)
            await refresh()
            statusMessage = "已放弃尚未发送的本机请求；没有调用服务商。"
        } catch {
            let message = Self.describe(error)
            await refresh()
            errorMessage = message
        }
    }

    func sendTestMessage(profileID: UUID,
                         request: AgentChatRequest,
                         executionID: UUID) async throws -> AgentChatResponse {
        let (_, client) = try services()
        return try await client.send(
            request,
            profileID: profileID, executionID: executionID)
    }

    func replayCompletedResult(profileID: UUID,
                               executionID: UUID) async throws -> AgentChatResponse {
        let (_, client) = try services()
        guard let journal = executionJournal,
              let record = await journal.record(executionID),
              record.profileID == profileID, record.state == .completed else {
            throw AgentExecutionJournalError.recordNotFound
        }
        await client.reconcileCompletedResultCost(executionID: executionID)
        let saved = try await journal.readCompletedResult(executionID)
        return AgentChatResponse(
            providerID: saved.providerID, modelID: saved.modelID, text: saved.text,
            usage: AgentTokenUsage(inputTokens: saved.inputTokens,
                                   outputTokens: saved.outputTokens),
            requestID: saved.requestID)
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? AgentHubBindingError {
            return error.localizedDescription
        }
        if let error = error as? AgentHubBindingOperationError {
            return error.localizedDescription
        }
        if let error = error as? HubError {
            switch error {
            case .badResponse(let detail): return "Hub 响应无效：\(detail)"
            case .toolError(let detail): return "Hub 拒绝了操作：\(detail)"
            }
        }
        if let error = error as? AgentVaultError {
            switch error {
            case .invalidReference: return "凭证引用无效"
            case .unsupportedProvider: return "该服务商尚未开放 API 凭证接入"
            case .invalidSecret: return "API Key 格式无效；目前只接受可打印 ASCII 字符"
            case .duplicate: return "本机钥匙串中已存在该凭证，未覆盖原密钥"
            case .missing: return "本机钥匙串中没有该凭证"
            case .keychainFailure(let status): return "macOS 钥匙串操作失败（OSStatus \(status)）"
            }
        }
        if let error = error as? AgentRegistryError {
            switch error {
            case .unknownProvider: return "未登记的服务商"
            case .unsupportedMode: return "该服务商不支持此连接模式"
            case .duplicateProfile: return "Agent 配置已存在"
            case .credentialAlreadyInUse: return "该凭证引用已被其他 Agent 使用"
            case .immutableIdentity: return "服务商、连接模式和凭证身份不可原地修改"
            case .unknownProfile: return "找不到 Agent 配置"
            case .unsupportedSchema: return "Agent 配置版本不受支持"
            case .unsafeStorage: return "Agent 私有存储目录权限不安全，已拒绝读写"
            }
        }
        if let error = error as? AgentProvisioningError {
            switch error {
            case .operationInProgress: return "另一个凭证操作仍在进行"
            case .credentialStillPresent: return "凭证仍存在，请先明确断开"
            case .orphanRecoveryNotApplicable: return "当前状态不符合孤立凭证恢复条件"
            case .recoveryCredentialMismatch: return "输入的 API Key 与待恢复凭证不匹配"
            case .recoveryIdentityMismatch: return "恢复配置与原始身份不匹配"
            case .recoveryPending: return "存在未解决的凭证恢复事务，已阻止此操作"
            case .recoveryJournalCleanupRequired: return "凭证操作已完成，但恢复日志清理失败；请重新检查状态"
            case .credentialCleanupRequired: return "配置提交失败且凭证清理未完成；请勿重复添加，先处理恢复状态"
            }
        }
        if let error = error as? AgentProviderError {
            switch error {
            case .invalidRequest: return "请求内容无效或超出限制"
            case .profileNotFound: return "找不到 Agent 配置"
            case .unsupportedMode: return "原生账号不能通过官方 API Adapter 调用"
            case .chatCapabilityDisabled: return "此 Agent 未启用聊天能力"
            case .recoveryPending: return "凭证恢复事务尚未解决，已阻止 API 调用"
            case .unsupportedProvider(let provider): return "\(provider) 尚未实现 API Adapter"
            case .missingModel: return "请填写有效的模型 ID"
            case .authenticationRejected: return "服务商拒绝 API Key（401/403），请检查密钥和项目权限"
            case .rateLimited(_, let retryAfter):
                return retryAfter.map { "服务商限流，请在 \($0) 后重试" } ?? "服务商限流，请稍后重试"
            case .redirectRejected: return "服务商请求发生重定向，已出于凭证安全拒绝"
            case .remoteFailure(_, let status, _): return "服务商返回 HTTP \(status)"
            case .transportFailure: return "网络请求失败，请检查网络和服务商可用性"
            case .requestTimedOut: return "请求超时；该次调用结果未知，费用预留仍保留，请核对服务商记录后再处理"
            case .invalidHTTPResponse: return "服务商返回了无效的 HTTP 响应"
            case .responseTooLarge: return "服务商响应超过大小限制"
            case .malformedResponse: return "服务商响应格式无法识别"
            case .emptyResponse: return "服务商没有返回可显示的文本"
            case .incompleteResponse(_, let status): return "服务商响应未完成（\(status)）"
            case .contentBlocked: return "服务商阻止了该内容"
            case .executionBlocked(let state):
                switch state {
                case .prepared: return "请求尚未发送；请用同一请求明确继续"
                case .dispatching, .outcomeUnknown: return "该次调用结果未知，已阻止自动重发；请先核对服务商记录"
                case .completed: return "该次请求已完成，但本地结果暂不可用；请重新加载状态"
                case .rejected, .cancelledBeforeDispatch: return "该次请求已终止；如需重新调用，请作为新请求发送"
                }
            }
        }
        if let error = error as? AgentExecutionJournalError {
            switch error {
            case .executionConflict: return "恢复请求与原请求不一致；请恢复完全相同的对话内容"
            case .invalidTransition: return "该次请求当前不能继续；请刷新状态"
            case .unsafeStorage, .corruptJournal, .unsupportedSchema:
                return "本地调用恢复记录无法安全读取，已阻止 API 调用"
            case .invalidRecord, .responseTooLarge, .recordNotFound, .resultStorageFull:
                return "本地调用恢复记录无效或存储空间不足"
            }
        }
        if let error = error as? AgentWorkspaceLeaseError {
            switch error {
            case .alreadyOpen: return "此 Agent 工作区已由另一个 Pack 进程打开"
            case .unsafeStorage: return "Agent 工作区权限或文件状态不安全"
            case .systemFailure: return "无法取得 Agent 工作区独占锁"
            }
        }
        if let error = error as? AgentExecutionRequestStoreError {
            switch error {
            case .executionConflict: return "恢复请求与已保存请求不一致，已阻止继续"
            case .requestTooLarge, .storageFull: return "本地待继续请求超出安全存储限制"
            case .unsafeStorage, .corruptRequest: return "本地待继续请求无法安全读取，已阻止调用"
            }
        }
        if let error = error as? AgentCostBudgetError {
            switch error {
            case .requestBudgetExceeded: return "费用预留超过单次 API 请求预算，已阻止调用"
            case .runBudgetExceeded: return "费用预留超过本次调用预算，已阻止调用"
            case .pricingUnavailable: return "当前模型没有可用的本地价格数据，已阻止 API 调用"
            case .pricingContextUnsupported: return "当前模型的输入长度超出本地费用估算范围"
            case .invalidPricing, .invalidPolicy, .invalidUsage, .arithmeticOverflow:
                return "本地费用估算无法安全完成，已阻止 API 调用"
            }
        }
        if let error = error as? AgentCostLedgerError {
            switch error {
            case .runBudgetExceeded: return "本地 API 费用预留已达到预算上限"
            case .reservationConflict, .invalidTransition: return "本地费用预留状态冲突，已阻止请求"
            default: return "本地费用记录无法安全读取或更新，已阻止请求"
            }
        }
        return "操作失败：\(String(describing: error))"
    }
}

struct AgentManagementView: View {
    @ObservedObject var state: AppState
    @StateObject private var model = AgentManagementModel.shared

    @State private var providerID = "openai"
    @State private var newDisplayName = "OpenAI API"
    @State private var nativeProviderID = "chatgpt"
    @State private var nativeDisplayName = "ChatGPT 个人账号"
    @State private var isAddingNative = false
    @State private var activeNativeProfile: AgentProfile?
    @State private var activeNativeProfileID: UUID?
    @State private var showDeleteNativeConfirmation = false
    @State private var showClearNativeSessionConfirmation = false
    @State private var newModelID = ""
    @State private var newAPIKey = ""
    @State private var selectedProfileID: UUID?
    @State private var editDisplayName = ""
    @State private var editModelID = ""
    @State private var replacementAPIKey = ""
    @State private var testInput = ""
    @State private var testMessages: [AgentChatMessage] = []
    @State private var testError = ""
    @State private var testUsage = ""
    @State private var testReplyProfile: AgentProfile?
    @State private var testReplyModelID: String?
    @State private var testReplyRevision = UUID()
    @State private var pendingResumeExecutionID: UUID?
    @State private var pendingDiscardExecutionID: UUID?
    @State private var isAdding = false
    @State private var isSavingProfile = false
    @State private var isSavingKey = false
    @State private var isDisconnecting = false
    @State private var isDeleting = false
    @State private var isSendingTest = false
    @State private var testConversationGeneration = 0
    @State private var showSendConfirmation = false
    @State private var showDiscardConfirmation = false
    @State private var showDisconnectConfirmation = false
    @State private var showDeleteConfirmation = false
    @State private var isBindingAgent = false
    @State private var isUnbindingAgent = false
    @State private var showUnbindAgentConfirmation = false
    @State private var isReconcilingHubRegistration = false
    @State private var showPendingHubRegistrationConfirmation = false

    private var selectedProfile: AgentProfile? {
        model.profiles.first(where: { $0.id == selectedProfileID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent 管理").font(.system(size: 16, weight: .semibold))
            Text("原生账号与官方 API 是两种独立模式。原生账号使用服务商网页和独立本机会话；官方 API 使用 Pack 管理的 API Key。两种模式不会互相转换。")
                .font(.system(size: 11)).foregroundStyle(.secondary)

            addProfileSection
            addNativeProfileSection

            if let recovery = model.pendingRecoveryState {
                recoverySection(recovery)
            }

            if !model.errorMessage.isEmpty {
                Text(model.errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            if !model.statusMessage.isEmpty {
                Text(model.statusMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            profileListSection

            if let profile = selectedProfile {
                if profile.mode == .officialAPI {
                    apiProfileSection(profile)
                    hubBindingSection(profile)
                    testChatSection(profile)
                } else {
                    nativeProfileSection(profile)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            await model.refresh()
            if selectedProfileID == nil {
                selectedProfileID = model.profiles.first(where: { $0.mode == .officialAPI })?.id
                syncEditorFromSelection()
            }
        }
        .onChange(of: selectedProfileID) { _, _ in
            syncEditorFromSelection()
        }
        .onChange(of: model.profiles) { _, profiles in
            if let selectedProfileID,
               !profiles.contains(where: { $0.id == selectedProfileID }) {
                self.selectedProfileID = nil
                syncEditorFromSelection()
            }
        }
        .sheet(item: $activeNativeProfile, onDismiss: {
            if let id = activeNativeProfileID {
                model.closeNativeSession(id: id)
            }
            activeNativeProfileID = nil
        }) { profile in
            AgentNativeSessionSheet(
                state: state,
                profile: profile,
                isConfirmed: model.nativeSessionConfirmed[profile.id] ?? false,
                onConfirm: { model.confirmNativeSession(id: profile.id) },
                onResetConfirmation: { model.resetNativeSessionConfirmation(id: profile.id) },
                onClose: { model.closeNativeSession(id: profile.id) })
        }
        .onDisappear {
            if let id = activeNativeProfileID {
                model.closeNativeSession(id: id)
            }
            activeNativeProfileID = nil
            activeNativeProfile = nil
        }
    }

    private var addProfileSection: some View {
        GroupBox("添加官方 API Agent") {
            VStack(alignment: .leading, spacing: 9) {
                Picker("服务商", selection: $providerID) {
                    Text("OpenAI").tag("openai")
                    Text("Gemini").tag("gemini-api")
                }
                .pickerStyle(.segmented)
                .onChange(of: providerID) { _, value in
                    newDisplayName = value == "openai" ? "OpenAI API" : "Gemini API"
                    newAPIKey = ""
                }

                TextField("显示名称", text: $newDisplayName)
                    .textFieldStyle(.roundedBorder)
                TextField("模型 ID（按服务商控制台填写）", text: $newModelID)
                    .textFieldStyle(.roundedBorder)
                SecureField("API Key", text: $newAPIKey)
                    .textFieldStyle(.roundedBorder)

                HStack {
                    Text("密钥仅写入此 Mac 的本机钥匙串，不写入配置文件或仓库。")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Button(isAdding ? "添加中…" : "添加 Agent") {
                        let key = newAPIKey
                        newAPIKey = ""
                        isAdding = true
                        Task {
                            let id = await model.addAPIProfile(
                                providerID: providerID,
                                displayName: newDisplayName,
                                modelID: newModelID,
                                apiKey: key)
                            isAdding = false
                            if let id {
                                selectedProfileID = id
                                replacementAPIKey = ""
                                testMessages = []
                                testError = ""
                            }
                        }
                    }
                    .disabled(isAdding || newDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              newModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              newAPIKey.isEmpty || model.pendingRecoveryState != nil)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var addNativeProfileSection: some View {
        GroupBox("添加原生账号 Agent") {
            VStack(alignment: .leading, spacing: 9) {
                Picker("服务商", selection: $nativeProviderID) {
                    Text("ChatGPT").tag("chatgpt")
                    Text("Gemini").tag("gemini")
                    Text("豆包").tag("doubao")
                }
                .pickerStyle(.segmented)
                .onChange(of: nativeProviderID) { _, value in
                    switch value {
                    case "gemini": nativeDisplayName = "Gemini 个人账号"
                    case "doubao": nativeDisplayName = "豆包个人账号"
                    default: nativeDisplayName = "ChatGPT 个人账号"
                    }
                }

                TextField("显示名称", text: $nativeDisplayName)
                    .textFieldStyle(.roundedBorder)
                Text("使用服务商自己的网页账号。每个 Agent 使用独立 WebKit 数据分区；Pack 不提取或向 Hub 导出密码、Cookie、历史和个人记忆。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button(isAddingNative ? "创建中…" : "创建原生账号配置") {
                        isAddingNative = true
                        Task {
                            let id = await model.addNativeProfile(
                                providerID: nativeProviderID,
                                displayName: nativeDisplayName)
                            isAddingNative = false
                            if let id {
                                selectedProfileID = id
                                syncEditorFromSelection()
                            }
                        }
                    }
                    .disabled(isAddingNative ||
                              nativeDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func hubBindingSection(_ profile: AgentProfile) -> some View {
        let currentHubURL = try? AgentHubMemberBindingStore.canonicalHubURL(
            state.agentBindingHubURL)
        let binding = model.hubBinding(
            profileID: profile.id, hubURL: state.agentBindingHubURL)
        let otherBindings = model.hubBindings.filter {
            $0.profileID == profile.id && $0.hubURL != currentHubURL
        }
        let otherPending = model.pendingHubRegistrations.filter {
            $0.profileID == profile.id && $0.hubURL != currentHubURL
        }
        let pending = model.pendingHubRegistrations.first {
            $0.profileID == profile.id && $0.hubURL == currentHubURL
        }
        return GroupBox("Hub 群聊身份绑定") {
            VStack(alignment: .leading, spacing: 8) {
                if let binding {
                    Text("已登记：\(binding.memberName) · Hub 成员 #\(binding.memberID)")
                        .font(.system(size: 11, weight: .medium))
                    Text("Hub 只保存成员身份与任务元数据。Hub 成员令牌保存在此 Mac 的独立钥匙串命名空间，不包含 Agent API Key。当前仍未开放自动派活。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button(isUnbindingAgent ? "解除中…" : "解除 Hub 绑定", role: .destructive) {
                            showUnbindAgentConfirmation = true
                        }
                        .disabled(isUnbindingAgent || isBindingAgent || !state.connected)
                    }
                } else if let pending {
                    Text("存在一笔未完成登记：\(pending.memberName)")
                        .font(.system(size: 11, weight: .medium))
                    Text("上次登记可能已在 Hub 创建成员，但本机没有收到完整回执。先核对并清理这笔登记，避免重复创建成员。")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    HStack {
                        Spacer()
                        Button(isReconcilingHubRegistration ? "核对中…" : "核对并清理未完成登记",
                               role: .destructive) {
                            showPendingHubRegistrationConfirmation = true
                        }
                        .disabled(isReconcilingHubRegistration || isBindingAgent ||
                                  isUnbindingAgent || !state.connected)
                    }
                } else {
                    Text("将此官方 API Agent 登记为当前 Hub 的独立成员。此操作只建立本机身份映射，不会把 API Key、Prompt、聊天记录或 Pack 记忆发送到 Hub。")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    HStack {
                        Spacer()
                        Button(isBindingAgent ? "登记中…" : "登记为 Hub Agent") {
                            isBindingAgent = true
                            Task {
                                _ = await model.registerWithHub(profileID: profile.id, state: state)
                                isBindingAgent = false
                            }
                        }
                        .disabled(isBindingAgent || isUnbindingAgent ||
                                  !state.connected || model.pendingRecoveryState != nil ||
                                  !PackHubURLPolicy.isAllowed(state.agentBindingHubURL) ||
                                  model.credentialAvailability[profile.id] != .available)
                    }
                }
                if !otherBindings.isEmpty || !otherPending.isEmpty {
                    let endpoints = Set(
                        otherBindings.map(\.hubURL) + otherPending.map(\.hubURL))
                    Text("此 Agent 在其他 Hub 仍有绑定或待核对登记：\(endpoints.sorted().joined(separator: "、"))。切换到对应 Hub 后才能解除或核对。")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog("核对未完成的 Hub 登记？",
                            isPresented: $showPendingHubRegistrationConfirmation) {
            Button("核对并清理登记", role: .destructive) {
                isReconcilingHubRegistration = true
                Task {
                    _ = await model.reconcilePendingHubRegistration(
                        profileID: profile.id,
                        hubURL: state.agentBindingHubURL,
                        state: state)
                    isReconcilingHubRegistration = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("读取当前 Hub 成员列表。如果找到该成员，将执行 Hub 成员移除；该成员未完成的任务会按 Hub 规则回收。如果未找到，则只清除本机待处理记录。不会删除 Agent API Key。")
        }
        .confirmationDialog("解除 Hub Agent 绑定？",
                            isPresented: $showUnbindAgentConfirmation) {
            Button("解除并移除 Hub 成员", role: .destructive) {
                isUnbindingAgent = true
                Task {
                    _ = await model.unbindFromHub(
                        profileID: profile.id,
                        hubURL: state.agentBindingHubURL,
                        state: state)
                    isUnbindingAgent = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将从当前 Hub 移除该成员，并删除此 Mac 上对应的 Hub 成员令牌和绑定记录。该成员未完成的任务会按 Hub 规则回收；不会删除 Agent API Key 或服务商账号。")
        }
    }

    private func nativeProfileSection(_ profile: AgentProfile) -> some View {
        GroupBox("原生账号会话") {
            VStack(alignment: .leading, spacing: 9) {
                Text("上下文：服务商账号 · 记忆：服务商管理")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text("打开独立网页会话后，由账号本人在服务商页面登录和使用。Pack 不读取页面内容，也不会将该账号接入主群聊或自动化任务。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)

                HStack {
                    Text(credentialLabel(profile))
                        .font(.system(size: 10))
                        .foregroundStyle(credentialColor(profile))
                    Spacer()
                    Button("打开账号会话") {
                        guard model.openNativeSession(id: profile.id) else { return }
                        activeNativeProfileID = profile.id
                        activeNativeProfile = profile
                    }
                }

                HStack {
                    Button("清除本机登录会话", role: .destructive) {
                        showClearNativeSessionConfirmation = true
                    }
                    .disabled(isDeleting || model.activeNativeSessionIDs.contains(profile.id))
                    Spacer()
                    Button("删除配置并清除本机数据", role: .destructive) {
                        showDeleteNativeConfirmation = true
                    }
                    .disabled(isDeleting || model.activeNativeSessionIDs.contains(profile.id))
                }
                Text("清除会话会删除该 Agent 的本机 Cookie 和站点存储，但保留配置；删除配置会同时移除本机分区和 Profile。两者都不会删除服务商云端账号或历史，且必须先关闭会话窗口。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog("清除本机登录会话？", isPresented: $showClearNativeSessionConfirmation) {
            Button("清除本机数据", role: .destructive) {
                isDeleting = true
                Task {
                    _ = await model.clearNativeSessionData(id: profile.id)
                    isDeleting = false
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清除此 Agent 的本机 WebKit Cookie 和站点数据。Agent 配置保留，服务商云端账号和历史不受影响。")
        }
        .confirmationDialog("删除原生账号配置？", isPresented: $showDeleteNativeConfirmation) {
            Button("删除并清除本机数据", role: .destructive) {
                isDeleting = true
                Task {
                    let removed = await model.removeNativeProfile(id: profile.id)
                    isDeleting = false
                    if removed { selectedProfileID = nil }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除此 Agent 的本机 WebKit 登录分区及配置。不会注销或删除服务商云端账号。")
        }
    }

    private func recoverySection(_ recovery: AgentProvisioningRecoveryState) -> some View {
        GroupBox("凭证恢复保护") {
            VStack(alignment: .leading, spacing: 8) {
                Text(recoveryDescription(recovery))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                switch recovery {
                case .credentialAbsent, .registeredCredentialAvailable, .registeredCredentialMissing:
                    Button("确认恢复状态并清理事务记录") {
                        Task { await model.acknowledgeResolvedRecovery() }
                    }
                case .orphanCredentialPresent:
                    if let intent = model.pendingRecoveryIntent {
                        AgentOrphanRecoveryForm(model: model, intent: intent)
                            .id(intent.operationID)
                    } else {
                        Text("恢复身份暂不可用，请刷新核对；Pack 未修改本机凭证。")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                case .identityConflict:
                    Text("身份冲突：已阻止自动处理。请保留现状，不要重复创建或删除密钥。")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func recoveryDescription(_ recovery: AgentProvisioningRecoveryState) -> String {
        switch recovery {
        case .credentialAbsent:
            return "检测到一次未完成的添加操作，当前没有对应的钥匙串凭证。确认后可以清理恢复记录。"
        case .orphanCredentialPresent:
            return "检测到未登记到 Agent 列表的孤立凭证。需要人工核验原始身份，不会自动接管或删除。"
        case .registeredCredentialAvailable:
            return "Agent 配置已登记且钥匙串凭证存在，但上次操作的恢复记录尚未清理。"
        case .registeredCredentialMissing:
            return "Agent 配置已登记，但钥匙串凭证缺失。可以确认状态并清理恢复记录，之后重新添加密钥。"
        case .identityConflict:
            return "恢复日志与当前 Agent 身份发生冲突。所有相关凭证操作均应暂停，不能自动修复。"
        }
    }

    private var profileListSection: some View {
        GroupBox("已配置 Agent") {
            VStack(alignment: .leading, spacing: 8) {
                if model.profiles.isEmpty {
                    Text("尚无 Agent 配置。可添加原生账号或官方 API Agent。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    ForEach(model.profiles) { profile in
                        Button {
                            selectedProfileID = profile.id
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                    Text("\(providerName(profile.providerID)) · \(profile.mode == .officialAPI ? "官方 API" : "原生账号") · \(profile.mode == .officialAPI ? (profile.modelID ?? "未设置模型") : "独立网页会话")")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(credentialLabel(profile))
                                    .font(.system(size: 10))
                                    .foregroundStyle(credentialColor(profile))
                                if selectedProfileID == profile.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if profile.id != model.profiles.last?.id {
                            Divider()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func apiProfileSection(_ profile: AgentProfile) -> some View {
        GroupBox("Agent 配置与凭证") {
            VStack(alignment: .leading, spacing: 9) {
                TextField("显示名称", text: $editDisplayName)
                    .textFieldStyle(.roundedBorder)
                TextField("模型 ID", text: $editModelID)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text("上下文：Pack Workspace · 记忆：Pack Managed")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Button(isSavingProfile ? "保存中…" : "保存配置") {
                        isSavingProfile = true
                        Task {
                            _ = await model.updateProfile(
                                id: profile.id,
                                displayName: editDisplayName,
                                modelID: editModelID)
                            isSavingProfile = false
                        }
                    }
                    .disabled(isSavingProfile || editDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              editModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                Divider()
                SecureField("输入新 API Key（更新或恢复）", text: $replacementAPIKey)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Text(credentialLabel(profile))
                        .font(.system(size: 10)).foregroundStyle(credentialColor(profile))
                    Spacer()
                    Button(isSavingKey ? "保存中…" : "保存新密钥") {
                        let key = replacementAPIKey
                        replacementAPIKey = ""
                        isSavingKey = true
                        Task {
                            _ = await model.updateCredential(id: profile.id, apiKey: key)
                            isSavingKey = false
                        }
                    }
                    .disabled(isSavingKey || replacementAPIKey.isEmpty ||
                              model.pendingRecoveryState != nil)
                }

                HStack {
                    Button("断开本机密钥", role: .destructive) {
                        showDisconnectConfirmation = true
                    }
                    .disabled(isDisconnecting || isSendingTest || isBindingAgent ||
                              model.credentialAvailability[profile.id] != .available ||
                              model.pendingRecoveryState != nil ||
                              model.hubBindings.contains(where: { $0.profileID == profile.id }) ||
                              model.pendingHubRegistrations.contains(where: { $0.profileID == profile.id }))

                    Spacer()

                    Button("删除配置", role: .destructive) {
                        showDeleteConfirmation = true
                    }
                    .disabled(isDeleting ||
                              model.credentialAvailability[profile.id] != .missing ||
                              model.pendingRecoveryState != nil ||
                              model.hubBindings.contains(where: { $0.profileID == profile.id }) ||
                              model.pendingHubRegistrations.contains(where: { $0.profileID == profile.id }))
                }
                Text("断开只删除本机钥匙串中的副本，不会撤销服务商控制台中的 API Key。存在 Hub 绑定或待核对登记时，必须先解除或核对；断开后才能删除配置。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog("断开本机 API Key？", isPresented: $showDisconnectConfirmation) {
            Button("断开密钥", role: .destructive) {
                isDisconnecting = true
                Task {
                    _ = await model.disconnectCredential(id: profile.id)
                    isDisconnecting = false
                    testMessages = []
                    testUsage = ""
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作会删除 Pack 在本机钥匙串中的密钥副本，不会撤销服务商账户中的密钥。")
        }
        .confirmationDialog("删除 Agent 配置？", isPresented: $showDeleteConfirmation) {
            Button("删除配置", role: .destructive) {
                isDeleting = true
                Task {
                    let removed = await model.removeDisconnectedProfile(id: profile.id)
                    isDeleting = false
                    if removed {
                        selectedProfileID = nil
                        testMessages = []
                        testUsage = ""
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅当本机钥匙串已确认没有该密钥时，才会删除配置元数据。")
        }
    }

    private func testChatSection(_ profile: AgentProfile) -> some View {
        GroupBox("独立测试对话") {
            VStack(alignment: .leading, spacing: 9) {
                Text("测试消息默认只保留在当前窗口内存；经单独审阅确认的回复可转发到群聊并由 Hub 保存。每次发送都会真实调用 API，可能产生费用；这不等同于服务商零数据保留。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)

                let prepared = model.unresolvedExecutions.filter {
                    $0.profileID == profile.id && $0.state == .prepared
                }
                if !prepared.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("尚未发送的请求")
                            .font(.system(size: 11, weight: .semibold))
                        Text("恢复不会自动发送。待处理请求内容仅保存在本机私有目录；点击继续后才会用原执行 ID 和原内容发送，完成或进入未知结果后清理。Hub 不接收请求内容。")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        ForEach(prepared, id: \.executionID) { record in
                            HStack {
                                Button("继续原请求 · \(record.executionID.uuidString.prefix(8))") {
                                    pendingResumeExecutionID = record.executionID
                                    showSendConfirmation = true
                                }
                                .disabled(isSendingTest ||
                                          model.credentialAvailability[profile.id] != .available)
                                Button("放弃") {
                                    pendingDiscardExecutionID = record.executionID
                                    showDiscardConfirmation = true
                                }
                                .disabled(isSendingTest)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                }

                let uncertain = model.unresolvedExecutions.filter {
                    $0.profileID == profile.id && $0.state != .prepared
                }
                if !uncertain.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("需要核对的调用结果")
                            .font(.system(size: 11, weight: .semibold))
                        ForEach(uncertain, id: \.executionID) { record in
                            Text("\(record.executionID.uuidString.prefix(8)) · 结果未知。请核对服务商调用记录；此调用不会自动重发。")
                                .font(.system(size: 10)).foregroundStyle(.orange)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
                }

                let completed = model.completedExecutions.filter { $0.profileID == profile.id }
                if !completed.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("本机已保存的完成结果")
                            .font(.system(size: 11, weight: .semibold))
                        Text("恢复显示只读取本机已校验的完整结果，不会再次连接服务商。")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                        ForEach(Array(completed.prefix(5)), id: \.executionID) { record in
                            Button("本机恢复显示 · \(record.executionID.uuidString.prefix(8))") {
                                Task {
                                    do {
                                        let response = try await model.replayCompletedResult(
                                            profileID: profile.id, executionID: record.executionID)
                                        guard selectedProfileID == profile.id else { return }
                                        testMessages = [AgentChatMessage(role: .assistant,
                                                                        text: response.text)]
                                        testReplyProfile = profile
                                        testReplyModelID = response.modelID
                                        testReplyRevision = UUID()
                                        testUsage = "已从本机恢复 · \(response.modelID)"
                                        testError = ""
                                    } catch {
                                        testError = AgentManagementModel.describe(error)
                                    }
                                }
                            }
                            .disabled(isSendingTest)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                }

                if testMessages.isEmpty {
                    Text("尚无测试消息")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(testMessages.indices, id: \.self) { index in
                                let message = testMessages[index]
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(message.role == .user ? "你" : "Agent")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(message.role == .user ? Color.accentColor : Color.gray)
                                    Text(message.text)
                                        .font(.system(size: 12))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(8)
                                .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 7))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                }

                HStack(alignment: .bottom, spacing: 8) {
                    TextField("输入测试消息…", text: $testInput, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...5)
                    Button(isSendingTest ? "发送中…" : "发送") {
                        showSendConfirmation = true
                    }
                    .disabled(isSendingTest || testInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              model.credentialAvailability[profile.id] != .available ||
                              model.pendingRecoveryState != nil)
                }

                if let source = testReplyProfile, source.id == profile.id,
                   let reply = testMessages.last, reply.role == .assistant {
                    AgentRoomPublishButton(state: state, profile: source, reply: reply.text,
                                           actualModelID: testReplyModelID, available: !isSendingTest)
                        .id(testReplyRevision)
                }

                if !testError.isEmpty {
                    Text(testError).font(.system(size: 10)).foregroundStyle(.red)
                }
                if !testUsage.isEmpty {
                    Text(testUsage).font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
        }
        .confirmationDialog(pendingResumeExecutionID == nil ? "发送真实 API 测试请求？" : "明确继续原 API 请求？",
                            isPresented: $showSendConfirmation) {
            Button(pendingResumeExecutionID == nil ? "发送测试请求" : "继续原请求") {
                Task { await sendTestMessage(profile: profile) }
            }
            Button("取消", role: .cancel) { pendingResumeExecutionID = nil }
        } message: {
            Text(pendingResumeExecutionID == nil
                 ? "将把当前测试对话发送给 \(profile.displayName)（\(profile.modelID ?? "未设置模型")）。服务商可能按输入和输出 Token 计费。"
                 : "将从本机私有目录读取并发送原始测试对话，继续同一个执行 ID。发送边界后的中断不会自动重试。服务商可能计费。")
        }
        .alert("放弃尚未发送的请求？", isPresented: $showDiscardConfirmation) {
            Button("放弃请求", role: .destructive) {
                guard let executionID = pendingDiscardExecutionID else { return }
                pendingDiscardExecutionID = nil
                Task {
                    await model.discardPreparedInvocation(
                        profileID: profile.id, executionID: executionID)
                }
            }
            Button("取消", role: .cancel) { pendingDiscardExecutionID = nil }
        } message: {
            Text("只会删除本机保存的待发送内容；尚未调用服务商，也不会产生新的 API 请求。")
        }
    }

    private func sendTestMessage(profile: AgentProfile) async {
        let prompt = testInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pendingResumeExecutionID != nil || !prompt.isEmpty else { return }
        let requestGeneration = testConversationGeneration
        let requestProfileID = profile.id
        let executionID = pendingResumeExecutionID ?? UUID()
        isSendingTest = true
        testError = ""
        let nextMessages = Array((testMessages + [
            AgentChatMessage(role: .user, text: prompt)
        ]).suffix(40))
        do {
            let request = try pendingResumeExecutionID.map {
                try model.preparedRequest(profileID: requestProfileID, executionID: $0)
            } ?? AgentChatRequest(messages: nextMessages, maxOutputTokens: 1024)
            let response = try await model.sendTestMessage(
                profileID: requestProfileID, request: request,
                executionID: executionID)
            guard selectedProfileID == requestProfileID,
                  testConversationGeneration == requestGeneration else { return }
            pendingResumeExecutionID = nil
            testMessages = request.messages + [
                AgentChatMessage(role: .assistant, text: response.text)
            ]
            testReplyProfile = profile
            testReplyModelID = response.modelID
            testReplyRevision = UUID()
            testInput = ""
            let input = response.usage.inputTokens.map { String($0) } ?? "—"
            let output = response.usage.outputTokens.map { String($0) } ?? "—"
            testUsage = "请求成功 · \(response.modelID) · 输入 \(input) Token · 输出 \(output) Token"
        } catch {
            guard selectedProfileID == requestProfileID,
                  testConversationGeneration == requestGeneration else { return }
            testError = AgentManagementModel.describe(error)
        }
        await model.refresh()
        if selectedProfileID == requestProfileID,
           testConversationGeneration == requestGeneration {
            isSendingTest = false
        }
    }

    private func syncEditorFromSelection() {
        testConversationGeneration += 1
        testReplyProfile = nil
        testReplyModelID = nil
        isSendingTest = false
        pendingResumeExecutionID = nil
        pendingDiscardExecutionID = nil
        guard let profile = selectedProfile else {
            editDisplayName = ""
            editModelID = ""
            replacementAPIKey = ""
            testInput = ""
            testMessages = []
            return
        }
        editDisplayName = profile.displayName
        editModelID = profile.modelID ?? ""
        replacementAPIKey = ""
        testInput = ""
        testMessages = []
        testError = ""
        testUsage = ""
    }

    private func providerName(_ id: String) -> String {
        switch id {
        case "openai": return "OpenAI"
        case "gemini-api": return "Gemini"
        case "gemini": return "Gemini"
        case "chatgpt": return "ChatGPT"
        case "muse": return "Muse"
        case "doubao": return "豆包"
        case "volcengine": return "火山引擎"
        default: return id
        }
    }

    private func credentialLabel(_ profile: AgentProfile) -> String {
        if profile.mode == .nativeAccount {
            return model.nativeSessionConfirmed[profile.id] == true ? "已手动确认（未验证）" : "等待本人登录"
        }
        switch model.credentialAvailability[profile.id] {
        case .available: return "本机密钥已保存"
        case .missing: return "本机密钥缺失"
        case nil: return "密钥状态未知"
        }
    }

    private func credentialColor(_ profile: AgentProfile) -> Color {
        if profile.mode == .nativeAccount {
            return model.nativeSessionConfirmed[profile.id] == true ? .secondary : .orange
        }
        switch model.credentialAvailability[profile.id] {
        case .available: return .green
        case .missing: return .orange
        case nil: return .secondary
        }
    }
}


@MainActor
private struct AgentOrphanRecoveryForm: View {
    @ObservedObject var model: AgentManagementModel
    let intent: AgentProvisioningIntent

    @State private var apiKey = ""
    @State private var displayName: String
    @State private var modelID = ""
    @State private var isResolving = false
    @State private var showDiscardConfirmation = false

    init(model: AgentManagementModel, intent: AgentProvisioningIntent) {
        self.model = model
        self.intent = intent
        let suggestedName: String
        switch intent.providerID {
        case "openai": suggestedName = "OpenAI API"
        case "gemini-api": suggestedName = "Gemini API"
        default: suggestedName = intent.providerID + " API"
        }
        _displayName = State(initialValue: suggestedName)
    }

    private var canAdopt: Bool {
        !isResolving && !apiKey.isEmpty &&
        !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("孤立凭证需要人工核验。Pack 不会读取、显示或记录原密钥；请重新输入原 API Key，系统只进行本机逐字节匹配。")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(verbatim: "\(intent.providerID) · \(intent.profileID.uuidString)")
                .font(.system(size: 10))
                .textSelection(.enabled)
            TextField("接管后的显示名称", text: $displayName)
                .textFieldStyle(.roundedBorder)
            TextField("模型 ID（按原账号填写）", text: $modelID)
                .textFieldStyle(.roundedBorder)
            SecureField("重新输入原 API Key 以核验身份", text: $apiKey)
                .textFieldStyle(.roundedBorder)

            HStack {
                Button(isResolving ? "核验中…" : "核验并接管配置") {
                    resolve(discard: false)
                }
                .disabled(!canAdopt)

                Spacer()

                Button("核验后删除孤立密钥", role: .destructive) {
                    showDiscardConfirmation = true
                }
                .disabled(isResolving || apiKey.isEmpty)
            }
        }
        .confirmationDialog("删除经核验的孤立凭证？",
                            isPresented: $showDiscardConfirmation) {
            Button("删除匹配的本机密钥", role: .destructive) {
                resolve(discard: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只有重新输入的 API Key 与本机现存凭证完全匹配时才会删除。此操作仅删除 Pack 本机钥匙串中的副本，不会撤销服务商侧密钥，也不会影响其他 Agent。")
        }
        .onDisappear { apiKey = "" }
    }

    private func resolve(discard: Bool) {
        guard !isResolving else { return }
        let submittedKey = apiKey
        apiKey = ""
        isResolving = true
        Task {
            _ = await model.resolveOrphanedRecovery(
                apiKey: submittedKey,
                displayName: displayName,
                modelID: modelID,
                discard: discard)
            isResolving = false
        }
    }
}
