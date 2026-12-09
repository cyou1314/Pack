import Foundation
import Security

public enum AgentHubBindingError: Error, Equatable {
    case invalidHubURL
    case invalidMemberID
    case invalidMemberName
    case unsupportedProfile
    case duplicateProfile
    case duplicateMember
    case duplicatePendingRegistration
    case unknownPendingRegistration
    case unknownBinding
    case unsupportedSchema
    case unsafeStorage
}

/// A device-local link between one API Agent profile and one Hub member.
/// The Hub receives only a member name/profile label; this record and its
/// member token stay on the local Mac. Provider API keys are never included.
public struct AgentHubMemberBinding: Codable, Equatable, Identifiable, Sendable {
    public let profileID: UUID
    public let hubURL: String
    public let memberID: Int
    public let memberName: String
    public let createdAt: Date

    public var id: String {
        "\(hubURL)|\(profileID.uuidString.lowercased())"
    }

    public init(profileID: UUID, hubURL: String, memberID: Int,
                memberName: String, createdAt: Date = Date()) {
        self.profileID = profileID
        self.hubURL = hubURL
        self.memberID = memberID
        self.memberName = memberName
        self.createdAt = createdAt
    }
}

/// Durable, non-secret intent written before the remote Hub registration.
/// It lets the app reconcile a member if the network reply or process is lost.
public struct AgentHubPendingRegistration: Codable, Equatable, Identifiable, Sendable {
    public let profileID: UUID
    public let hubURL: String
    public let memberName: String
    public let memberID: Int?
    public let createdAt: Date

    public var id: String {
        "\(hubURL)|\(profileID.uuidString.lowercased())"
    }

    public init(profileID: UUID, hubURL: String, memberName: String,
                memberID: Int? = nil, createdAt: Date = Date()) {
        self.profileID = profileID
        self.hubURL = hubURL
        self.memberName = memberName
        self.memberID = memberID
        self.createdAt = createdAt
    }
}

/// Local metadata store. It deliberately stores no Hub token, API key,
/// browser cookie, prompt, chat history or provider memory.
public actor AgentHubMemberBindingStore {
    private struct Snapshot: Codable {
        let schemaVersion: Int
        let bindings: [AgentHubMemberBinding]
    }

    private struct PendingSnapshot: Codable {
        let schemaVersion: Int
        let registrations: [AgentHubPendingRegistration]
    }

    private let file: URL
    private let pendingFile: URL
    private var bindings: [AgentHubMemberBinding]
    private var pendingItems: [AgentHubPendingRegistration]

    public init(directory: URL) throws {
        guard directory.isFileURL else { throw AgentHubBindingError.unsafeStorage }
        let fm = FileManager.default
        let directoryAttributes = try fm.attributesOfItem(atPath: directory.path)
        guard directoryAttributes[.type] as? FileAttributeType == .typeDirectory,
              let permissions = directoryAttributes[.posixPermissions] as? NSNumber,
              permissions.intValue & 0o077 == 0 else {
            throw AgentHubBindingError.unsafeStorage
        }

        let target = directory.appendingPathComponent(
            "agent-hub-bindings.json", isDirectory: false)
        let pendingTarget = directory.appendingPathComponent(
            "agent-hub-registration-pending.json", isDirectory: false)
        self.file = target
        self.pendingFile = pendingTarget

        if let attributes = try Self.attributesIfPresent(target) {
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.intValue <= 1_048_576,
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0 else {
                throw AgentHubBindingError.unsafeStorage
            }
            let snapshot = try JSONDecoder().decode(
                Snapshot.self, from: Data(contentsOf: target))
            guard snapshot.schemaVersion == 1 else {
                throw AgentHubBindingError.unsupportedSchema
            }
            try Self.validateSnapshot(snapshot.bindings)
            self.bindings = snapshot.bindings
        } else {
            self.bindings = []
        }

        if let attributes = try Self.attributesIfPresent(pendingTarget) {
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let size = attributes[.size] as? NSNumber,
                  size.intValue <= 65_536,
                  let mode = attributes[.posixPermissions] as? NSNumber,
                  mode.intValue & 0o077 == 0 else {
                throw AgentHubBindingError.unsafeStorage
            }
            let snapshot = try JSONDecoder().decode(
                PendingSnapshot.self, from: Data(contentsOf: pendingTarget))
            guard snapshot.schemaVersion == 1 else {
                throw AgentHubBindingError.unsupportedSchema
            }
            try Self.validatePendingSnapshot(snapshot.registrations)
            self.pendingItems = snapshot.registrations
        } else {
            self.pendingItems = []
        }
    }

    private static func attributesIfPresent(_ url: URL) throws
        -> [FileAttributeKey: Any]? {
        do {
            return try FileManager.default.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError
            where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private static func normalizedHubURL(_ rawValue: String) throws -> String {
        guard PackHubURLPolicy.isAllowed(rawValue),
              var components = URLComponents(string: rawValue),
              let scheme = components.scheme,
              let host = components.host else {
            throw AgentHubBindingError.invalidHubURL
        }
        components.scheme = scheme.lowercased()
        let normalizedHost = host.lowercased().trimmingCharacters(
            in: CharacterSet(charactersIn: "[]"))
        if scheme.lowercased() == "http",
           ["localhost", "127.0.0.1", "::1"].contains(normalizedHost) {
            components.host = "127.0.0.1"
        } else {
            components.host = normalizedHost
        }
        guard let value = components.string,
              PackHubURLPolicy.isAllowed(value) else {
            throw AgentHubBindingError.invalidHubURL
        }
        return value
    }

    public static func canonicalHubURL(_ rawValue: String) throws -> String {
        try normalizedHubURL(rawValue)
    }

    private static func validateMemberName(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 64,
              name.unicodeScalars.allSatisfy({
                  ($0.value >= 48 && $0.value <= 57) ||
                  ($0.value >= 65 && $0.value <= 90) ||
                  ($0.value >= 97 && $0.value <= 122) ||
                  $0.value == 45 || $0.value == 46 || $0.value == 95
              }) else {
            throw AgentHubBindingError.invalidMemberName
        }
    }

    private static func validateMetadata(_ binding: AgentHubMemberBinding) throws {
        guard binding.memberID > 0 else {
            throw AgentHubBindingError.invalidMemberID
        }
        guard try normalizedHubURL(binding.hubURL) == binding.hubURL else {
            throw AgentHubBindingError.invalidHubURL
        }
        try validateMemberName(binding.memberName)
    }

    private static func validateSnapshot(_ values: [AgentHubMemberBinding]) throws {
        var profiles = Set<String>()
        var members = Set<String>()
        var names = Set<String>()
        for binding in values {
            try validateMetadata(binding)
            let hubProfile = "\(binding.hubURL)|\(binding.profileID.uuidString.lowercased())"
            let hubMember = "\(binding.hubURL)|\(binding.memberID)"
            let hubName = "\(binding.hubURL)|\(binding.memberName)"
            guard profiles.insert(hubProfile).inserted else {
                throw AgentHubBindingError.duplicateProfile
            }
            guard members.insert(hubMember).inserted else {
                throw AgentHubBindingError.duplicateMember
            }
            guard names.insert(hubName).inserted else {
                throw AgentHubBindingError.invalidMemberName
            }
        }
    }

    private static func validatePendingSnapshot(
        _ values: [AgentHubPendingRegistration]
    ) throws {
        var profiles = Set<String>()
        var names = Set<String>()
        for item in values {
            guard try normalizedHubURL(item.hubURL) == item.hubURL else {
                throw AgentHubBindingError.invalidHubURL
            }
            try validateMemberName(item.memberName)
            let profileKey = "\(item.hubURL)|\(item.profileID.uuidString.lowercased())"
            let nameKey = "\(item.hubURL)|\(item.memberName)"
            guard profiles.insert(profileKey).inserted else {
                throw AgentHubBindingError.duplicatePendingRegistration
            }
            guard names.insert(nameKey).inserted else {
                throw AgentHubBindingError.invalidMemberName
            }
        }
    }

    private func persist(_ next: [AgentHubMemberBinding]) throws {
        try Self.validateSnapshot(next)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Snapshot(schemaVersion: 1, bindings: next))
        if let attributes = try Self.attributesIfPresent(file),
           attributes[.type] as? FileAttributeType != .typeRegular {
            throw AgentHubBindingError.unsafeStorage
        }
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: file.path)
        bindings = next
    }

    private func persistPending(_ next: [AgentHubPendingRegistration]) throws {
        try Self.validatePendingSnapshot(next)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(PendingSnapshot(schemaVersion: 1, registrations: next))
        if let attributes = try Self.attributesIfPresent(pendingFile),
           attributes[.type] as? FileAttributeType != .typeRegular {
            throw AgentHubBindingError.unsafeStorage
        }
        try data.write(to: pendingFile, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: pendingFile.path)
        pendingItems = next
    }

    public func list() -> [AgentHubMemberBinding] {
        bindings.sorted {
            if $0.hubURL != $1.hubURL { return $0.hubURL < $1.hubURL }
            return $0.memberName < $1.memberName
        }
    }

    public func binding(profileID: UUID, hubURL: String) throws
        -> AgentHubMemberBinding? {
        let hub = try Self.normalizedHubURL(hubURL)
        return bindings.first {
            $0.profileID == profileID && $0.hubURL == hub
        }
    }

    public func pendingRegistration(profileID: UUID, hubURL: String) throws
        -> AgentHubPendingRegistration? {
        let hub = try Self.normalizedHubURL(hubURL)
        if bindings.contains(where: { $0.profileID == profileID && $0.hubURL == hub }) {
            return nil
        }
        return pendingItems.first {
            $0.profileID == profileID && $0.hubURL == hub
        }
    }

    public func pendingRegistrations() throws -> [AgentHubPendingRegistration] {
        let visible = pendingItems.filter { pending in
            !bindings.contains(where: {
                $0.profileID == pending.profileID && $0.hubURL == pending.hubURL
            })
        }
        if visible.count != pendingItems.count {
            try persistPending(visible)
        }
        return visible.sorted {
            if $0.hubURL != $1.hubURL { return $0.hubURL < $1.hubURL }
            return $0.memberName < $1.memberName
        }
    }

    public func beginRegistration(
        _ pending: AgentHubPendingRegistration,
        profile: AgentProfile
    ) throws {
        try profile.validate()
        guard profile.id == pending.profileID,
              profile.mode == .officialAPI,
              profile.enabledCapabilities.contains(.chat),
              AgentProviderCatalog.candidates.contains(where: {
                  $0.id == profile.providerID && $0.modes.contains(.officialAPI)
              }) else {
            throw AgentHubBindingError.unsupportedProfile
        }
        guard try Self.normalizedHubURL(pending.hubURL) == pending.hubURL else {
            throw AgentHubBindingError.invalidHubURL
        }
        try Self.validateMemberName(pending.memberName)
        if bindings.contains(where: {
            $0.profileID == pending.profileID && $0.hubURL == pending.hubURL
        }) {
            throw AgentHubBindingError.duplicateProfile
        }
        if pendingItems.contains(where: {
            $0.profileID == pending.profileID && $0.hubURL == pending.hubURL
        }) {
            throw AgentHubBindingError.duplicatePendingRegistration
        }
        if pendingItems.contains(where: {
            $0.hubURL == pending.hubURL && $0.memberName == pending.memberName
        }) {
            throw AgentHubBindingError.invalidMemberName
        }
        try persistPending(pendingItems + [pending])
    }

    public func recordPendingMemberID(
        profileID: UUID, hubURL: String, memberID: Int
    ) throws {
        guard memberID > 0 else { throw AgentHubBindingError.invalidMemberID }
        let hub = try Self.normalizedHubURL(hubURL)
        guard let index = pendingItems.firstIndex(where: {
            $0.profileID == profileID && $0.hubURL == hub
        }) else {
            throw AgentHubBindingError.unknownPendingRegistration
        }
        let old = pendingItems[index]
        if let existingID = old.memberID, existingID != memberID {
            throw AgentHubBindingError.invalidMemberID
        }
        var next = pendingItems
        next[index] = AgentHubPendingRegistration(
            profileID: old.profileID,
            hubURL: old.hubURL,
            memberName: old.memberName,
            memberID: memberID,
            createdAt: old.createdAt)
        try persistPending(next)
    }

    public func clearPendingRegistration(profileID: UUID, hubURL: String) throws {
        let hub = try Self.normalizedHubURL(hubURL)
        let next = pendingItems.filter {
            !($0.profileID == profileID && $0.hubURL == hub)
        }
        guard next.count != pendingItems.count else {
            throw AgentHubBindingError.unknownPendingRegistration
        }
        try persistPending(next)
    }

    public func insert(_ binding: AgentHubMemberBinding,
                       profile: AgentProfile) throws {
        try profile.validate()
        guard profile.id == binding.profileID,
              profile.mode == .officialAPI,
              profile.enabledCapabilities.contains(.chat),
              AgentProviderCatalog.candidates.contains(where: {
                  $0.id == profile.providerID && $0.modes.contains(.officialAPI)
              }) else {
            throw AgentHubBindingError.unsupportedProfile
        }
        try Self.validateMetadata(binding)
        if let pending = pendingItems.first(where: {
            $0.profileID == binding.profileID && $0.hubURL == binding.hubURL
        }) {
            guard pending.memberName == binding.memberName,
                  pending.memberID == nil || pending.memberID == binding.memberID else {
                throw AgentHubBindingError.invalidMemberName
            }
        }
        let hubProfile = "\(binding.hubURL)|\(binding.profileID.uuidString.lowercased())"
        let hubMember = "\(binding.hubURL)|\(binding.memberID)"
        if bindings.contains(where: {
            "\($0.hubURL)|\($0.profileID.uuidString.lowercased())" == hubProfile
        }) {
            throw AgentHubBindingError.duplicateProfile
        }
        if bindings.contains(where: {
            "\($0.hubURL)|\($0.memberID)" == hubMember
        }) {
            throw AgentHubBindingError.duplicateMember
        }
        if bindings.contains(where: {
            $0.hubURL == binding.hubURL && $0.memberName == binding.memberName
        }) {
            throw AgentHubBindingError.invalidMemberName
        }
        try persist(bindings + [binding])
    }

    @discardableResult
    public func remove(profileID: UUID, hubURL: String) throws
        -> AgentHubMemberBinding {
        let hub = try Self.normalizedHubURL(hubURL)
        guard let index = bindings.firstIndex(where: {
            $0.profileID == profileID && $0.hubURL == hub
        }) else {
            throw AgentHubBindingError.unknownBinding
        }
        let removed = bindings[index]
        var next = bindings
        next.remove(at: index)
        try persist(next)
        return removed
    }
}

/// Separate Keychain namespace for Hub member tokens. It cannot collide with
/// Agent provider API credentials and is never synchronized to another device.
public struct AgentHubMemberKeychainBackend: AgentSecretBackend {
    private let service: String

    public init(service: String = "com.cyou.pack.agent-hub-member.v1") { self.service = service }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecDuplicateItem: throw AgentVaultError.duplicate
        case errSecItemNotFound: throw AgentVaultError.missing
        default: throw AgentVaultError.keychainFailure(status)
        }
    }

    public func insert(account: String, secret: Data) async throws {
        var attributes = query(account)
        attributes[kSecValueData as String] = secret
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        try check(SecItemAdd(attributes as CFDictionary, nil))
    }

    public func read(account: String) async throws -> Data {
        var attributes = query(account)
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        try check(SecItemCopyMatching(attributes as CFDictionary, &result))
        guard let data = result as? Data else { throw AgentVaultError.invalidSecret }
        return data
    }

    public func replace(account: String, secret: Data) async throws {
        try check(SecItemUpdate(
            query(account) as CFDictionary,
            [kSecValueData as String: secret] as CFDictionary))
    }

    public func remove(account: String) async throws {
        try check(SecItemDelete(query(account) as CFDictionary))
    }
}

/// Hub membership credentials are stored locally, keyed to the exact Hub,
/// member and Agent profile. They are distinct from provider API credentials.
public struct AgentHubMemberTokenVault: Sendable {
    private let backend: any AgentSecretBackend

    public init(backend: any AgentSecretBackend = AgentHubMemberKeychainBackend()) {
        self.backend = backend
    }

    private func account(_ binding: AgentHubMemberBinding) throws -> String {
        try AgentHubMemberBindingStore.validateForVault(binding)
        return "\(binding.hubURL)|\(binding.memberID)|\(binding.profileID.uuidString.lowercased())"
    }

    private func bytes(_ token: String) throws -> Data {
        guard token.hasPrefix("pk-mem-"), token.utf8.count <= 512,
              token.utf8.count >= 16,
              token.unicodeScalars.allSatisfy({ $0.value >= 33 && $0.value <= 126 }) else {
            throw AgentVaultError.invalidSecret
        }
        return Data(token.utf8)
    }

    public func insert(_ token: String, for binding: AgentHubMemberBinding) async throws {
        try await backend.insert(account: account(binding), secret: bytes(token))
    }

    public func read(for binding: AgentHubMemberBinding) async throws -> String {
        let data = try await backend.read(account: account(binding))
        guard let token = String(data: data, encoding: .utf8) else {
            throw AgentVaultError.invalidSecret
        }
        _ = try bytes(token)
        return token
    }

    public func remove(for binding: AgentHubMemberBinding) async throws {
        try await backend.remove(account: account(binding))
    }
}

public extension AgentHubMemberBindingStore {
    static func validateForVault(_ binding: AgentHubMemberBinding) throws {
        try validateMetadata(binding)
    }
}

extension AgentHubBindingError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidHubURL: return "Hub 地址不在 Pack 允许范围内。"
        case .invalidMemberID: return "Hub 成员 ID 无效。"
        case .invalidMemberName: return "Hub 成员名称无效或已被占用。"
        case .unsupportedProfile: return "只有启用聊天能力的官方 API Agent 可以绑定到 Hub。"
        case .duplicateProfile: return "该 Agent 已绑定到此 Hub。"
        case .duplicateMember: return "该 Hub 成员已绑定到另一个 Agent。"
        case .duplicatePendingRegistration: return "该 Agent 在此 Hub 已有一笔待核对登记。"
        case .unknownPendingRegistration: return "找不到待核对的 Hub 登记记录。"
        case .unknownBinding: return "找不到本机 Agent 与 Hub 成员绑定记录。"
        case .unsupportedSchema: return "Agent Hub 绑定文件版本不受支持。"
        case .unsafeStorage: return "Agent Hub 绑定目录或文件权限不安全。"
        }
    }
}
