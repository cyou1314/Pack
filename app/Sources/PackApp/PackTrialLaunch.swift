import Foundation
import Darwin

/// Resolves the trial only for the distinctly identified, stamped App bundle.
enum PackTrialLaunch: Equatable {
    static let bundleID = "com.cyou.pack.trial"
    static let hubURL = "http://127.0.0.1:8794/mcp"
    static let argument = "--pack-trial-workspace"

    struct Session: Equatable {
        let workspace: URL
        let id: String

        var config: URL { workspace.appendingPathComponent("config.json") }

        func service(_ kind: String) -> String {
            "\(PackTrialLaunch.bundleID).\(id).\(kind)"
        }
    }

    case regular
    case trial(Session)
    case blocked

    static let current = resolve(bundleID: Bundle.main.bundleIdentifier,
        revision: Bundle.main.object(forInfoDictionaryKey: "PackTrialRevision") as? String,
        arguments: Array(CommandLine.arguments.dropFirst()))

    var session: Session? {
        guard case .trial(let session) = self else { return nil }
        return session
    }

    var isCandidate: Bool { self != .regular }

    func service(_ kind: String, regular: String) -> String {
        session?.service(kind) ?? regular
    }

    /// No state is created and no Keychain or network access is attempted here.
    static func resolve(bundleID: String?, revision: String?, arguments: [String]) -> Self {
        guard bundleID == Self.bundleID else { return .regular }
        guard let revision, validHex(revision, length: 40),
              let index = arguments.firstIndex(of: argument),
              arguments.lastIndex(of: argument) == index,
              arguments.indices.contains(index + 1),
              arguments[index + 1].hasPrefix("/") else { return .blocked }
        let root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true).standardizedFileURL
        guard privateItem(root, directory: true),
              let savedRevision = marker(root.appendingPathComponent(".pack-trial-revision")),
              savedRevision == revision,
              let id = marker(root.appendingPathComponent(".pack-trial-id")),
              validHex(id, length: 32),
              privateItem(root.appendingPathComponent("config.json"), directory: false)
        else { return .blocked }
        return .trial(Session(workspace: root, id: id))
    }

    private static func validHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private static func marker(_ url: URL) -> String? {
        guard privateItem(url, directory: false),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 128,
              let value = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func privateItem(_ url: URL, directory: Bool) -> Bool {
        guard let files = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]),
              files.isSymbolicLink == false,
              directory ? files.isDirectory == true : files.isRegularFile == true,
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let permissions = attrs[.posixPermissions] as? NSNumber,
              let owner = attrs[.ownerAccountID] as? NSNumber else { return false }
        return permissions.intValue & 0o077 == 0 && owner.uint32Value == getuid()
    }
}

/// Each trial workspace gets its own keys even when it shares the trial App bundle ID.
/// Regular Pack keeps its existing preference keys. Invalid trial launches read/write nothing.
struct PackPreferences {
    static var current: Self { .init(launch: .current, store: .standard) }

    let launch: PackTrialLaunch
    let store: UserDefaults

    private func scoped(_ key: String) -> String? {
        switch launch {
        case .regular: return key
        case .trial(let session): return "pack.trial.\(session.id).\(key)"
        case .blocked: return nil
        }
    }

    func dictionary(forKey key: String) -> [String: Any]? {
        scoped(key).flatMap { store.dictionary(forKey: $0) }
    }

    func array(forKey key: String) -> [Any]? {
        scoped(key).flatMap { store.array(forKey: $0) }
    }

    func string(forKey key: String) -> String? {
        scoped(key).flatMap { store.string(forKey: $0) }
    }

    func stringArray(forKey key: String) -> [String]? {
        scoped(key).flatMap { store.stringArray(forKey: $0) }
    }

    func bool(forKey key: String) -> Bool {
        scoped(key).map { store.bool(forKey: $0) } ?? false
    }

    func integer(forKey key: String) -> Int {
        scoped(key).map { store.integer(forKey: $0) } ?? 0
    }

    func set(_ value: Any?, forKey key: String) {
        if let scopedKey = scoped(key) { store.set(value, forKey: scopedKey) }
    }

    func removeObject(forKey key: String) {
        if let scopedKey = scoped(key) { store.removeObject(forKey: scopedKey) }
    }
}
