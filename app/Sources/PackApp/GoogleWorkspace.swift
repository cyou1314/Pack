import CryptoKit
import Foundation
import PackCore

enum WorkspaceIssue: LocalizedError {
    case invalid, occupied, unavailable, size

    var errorDescription: String? {
        switch self {
        case .invalid: return "备份不完整、版本不兼容或账号不匹配。请重新下载或选择较早的版本。"
        case .occupied: return "此工作区已有内容或恢复请求。请在新解压的空白试用工作区恢复。"
        case .unavailable: return "请连接本次试用的内置 Hub，再登录 Google。"
        case .size: return "快照超过 64 MiB，本次未保存。"
        }
    }
}

struct WorkspaceHeader: Codable {
    let id: String
    let drafts: [String: String]
    let seen: [String: Int]
    let room: String
    let repository: String?

    static func takeReceipt(from store: PackPreferences = .current) -> Self? {
        guard let url = store.launch.session?.workspace.appendingPathComponent(".pack-restore-receipt"),
              let data = try? Data(contentsOf: url), let header = try? JSONDecoder().decode(Self.self, from: data),
              header.id != store.string(forKey: "workspace.applied") else { return nil }
        store.set(header.drafts, forKey: "pack.roomDrafts")
        store.set(header.seen, forKey: "pack.lastSeen")
        store.set(header.repository, forKey: "workspace.repository")
        store.set(header.room, forKey: "workspace.currentRoom")
        store.set(header.id, forKey: "workspace.applied")
        return header
    }
}

struct WorkspaceArchive {
    static let limit = 64 * 1024 * 1024
    static let chunkSize = 3 * 1024 * 1024
    static let overhead = 28

    static func pack(file: URL, bytes: Int, prefs: WorkspaceHeader) async throws -> Data {
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let mode = attrs[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0,
              (attrs[.size] as? NSNumber)?.intValue == bytes, bytes <= limit else { throw WorkspaceIssue.invalid }
        var data = try JSONEncoder().encode(prefs)
        data.append(10)
        guard bytes <= limit - data.count else { throw WorkspaceIssue.size }
        let payload = try Data(contentsOf: file)
        guard payload.count == bytes else { throw WorkspaceIssue.invalid }
        data.append(payload)
        return data
    }

    static func summary(_ contents: Data, id: String) throws -> String {
        guard contents.count <= limit, let offset = contents.firstIndex(of: 10),
              let header = try? JSONDecoder().decode(WorkspaceHeader.self, from: contents.prefix(upTo: offset)),
              header.id == id,
              let data = try JSONSerialization.jsonObject(with: contents.suffix(from: offset + 1)) as? [String: Any],
              data["schema"] as? Int == 1, let tables = data["tables"] as? [String: [Any]],
              let agents = data["agents"] as? [String: String] else { throw WorkspaceIssue.invalid }
        try AgentExecutionJournal.validateWorkspace(agents)
        let labels = [("rooms", "群聊"), ("messages", "消息"), ("tasks", "任务卡"),
                      ("skills", "技能"), ("collaboration_room_extensions", "扩展配置"),
                      ("member_memory", "记忆"), ("attachments", "附件")]
        var parts = try labels.map { key, label -> String in
            guard let rows = tables[key] else { throw WorkspaceIssue.invalid }
            return "\(label) \(rows.count)"
        }
        parts.append("长任务 \(agents.keys.filter { $0.hasPrefix("LongTasks/") }.count)")
        return parts.joined(separator: " · ")
    }

    static func stage(_ data: Data, in root: URL) throws {
        let target = root.appendingPathComponent(".pack-restore-request")
        let temporary = root.appendingPathComponent(".pack-prepare-" + UUID().uuidString)
        let fs = FileManager.default
        guard !fs.fileExists(atPath: target.path),
              !fs.fileExists(atPath: root.appendingPathComponent(".pack-restore-receipt").path) else {
            throw WorkspaceIssue.occupied
        }
        guard data.count <= limit,
              fs.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw WorkspaceIssue.invalid
        }
        defer { try? fs.removeItem(at: temporary) }
        let out = try FileHandle(forWritingTo: temporary)
        do {
            try out.write(contentsOf: data)
            try out.synchronize()
            try out.close()
        } catch {
            try? out.close()
            throw error
        }
        try fs.moveItem(at: temporary, to: target)
    }

    // This account-recoverable key is intentionally independent of Mac-to-Mac handoff keys.
    struct Manifest: Codable {
        let version: Int
        let id: String
        let keyFile: String
        let parts: [String]
        let bytes: Int

        func validate(name: String) throws {
            guard version == 1, id.utf8.count == 32, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  name == "workspace-" + id, bytes > overhead, bytes <= limit + overhead,
                  parts.count == (bytes + chunkSize - 1) / chunkSize,
                  Set(parts + [keyFile]).count == parts.count + 1,
                  (parts + [keyFile]).allSatisfy(PackDrive.validDriveID) else { throw WorkspaceIssue.invalid }
        }
    }

    static func seal(_ data: Data, key: SymmetricKey, subject: String, id: String) throws -> Data {
        guard data.count <= limit, !data.isEmpty,
              let sealed = try AES.GCM.seal(data, using: key,
                authenticating: Data("pack-workspace-v1|\(subject)|\(id)".utf8)).combined else {
            throw WorkspaceIssue.invalid
        }
        return sealed
    }

    static func open(_ sealed: Data, key: Data, subject: String, id: String) throws -> Data {
        guard key.count == 32, sealed.count <= limit + overhead,
              let data = try? AES.GCM.open(AES.GCM.SealedBox(combined: sealed),
                using: SymmetricKey(data: key), authenticating: Data("pack-workspace-v1|\(subject)|\(id)".utf8))
        else { throw WorkspaceIssue.invalid }
        return data
    }
}

extension PackDrive {
    static func validDriveID(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45
        }
    }

    func media(_ id: String, limit: Int) async throws -> Data {
        try Task.checkCancellation()
        guard Self.validDriveID(id) else { throw WorkspaceIssue.invalid }
        return try await call("https://www.googleapis.com/drive/v3/files/" + id + "?alt=media", limit: limit)
    }

    func saveWorkspace(_ contents: Data, id: String) async throws {
        _ = try WorkspaceArchive.summary(contents, id: id)
        let key = SymmetricKey(size: .bits256)
        let data = try WorkspaceArchive.seal(contents, key: key, subject: identity.subject, id: id)
        var parts = [String]()
        for start in stride(from: 0, to: data.count, by: WorkspaceArchive.chunkSize) {
            try Task.checkCancellation()
            let end = min(start + WorkspaceArchive.chunkSize, data.count)
            let file = try await upload(name: id + "-\(parts.count)", properties: ["kind": "part"],
                                        data: data.subdata(in: start..<end), namespace: "pack-content-v1")
            parts.append(file)
        }
        try Task.checkCancellation()
        let reference = try await upload(name: id + "-key", properties: ["kind": "key"],
                                         data: key.withUnsafeBytes { Data($0) }, namespace: "pack-content-v1")
        let index = WorkspaceArchive.Manifest(version: 1, id: id, keyFile: reference, parts: parts, bytes: data.count)
        try index.validate(name: "workspace-" + id)
        try Task.checkCancellation()
        // Only complete snapshots have a discoverable entry.
        try await upload(name: "workspace-" + id, properties: ["kind": "workspace-v1"],
                         data: JSONEncoder().encode(index))
    }

    func loadWorkspace(_ file: File) async throws -> (Data, String) {
        guard file.appProperties?["kind"] == "workspace-v1" else { throw WorkspaceIssue.invalid }
        let metadata = try await media(file.id, limit: 16_384)
        let index = try JSONDecoder().decode(WorkspaceArchive.Manifest.self, from: metadata)
        try index.validate(name: file.name)
        let key = try await media(index.keyFile, limit: 32)
        var data = Data()
        for part in index.parts {
            let expected = min(WorkspaceArchive.chunkSize, index.bytes - data.count)
            let chunk = try await media(part, limit: expected)
            guard chunk.count == expected else { throw WorkspaceIssue.invalid }
            data.append(chunk)
        }
        let restored = try WorkspaceArchive.open(data, key: key, subject: identity.subject, id: index.id)
        return (restored, try WorkspaceArchive.summary(restored, id: index.id))
    }
}
