import CryptoKit
import Darwin
import Foundation

enum HistoryCatalogPinIssue: LocalizedError {
    case unavailable, damaged, incomplete, capacity

    var errorDescription: String? {
        switch self {
        case .unavailable: return "暂不能核对本机目录记录，历史完整性未知。请检查本机存储和原登录后再核对。"
        case .damaged: return "本机目录记录未通过校验，保留原记录。只能看当前可见目录，历史完整性未知。"
        case .incomplete: return "本机曾见的云端记录缺少或不一致，历史完整性未知。请用原账号重新核对。"
        case .capacity: return "本机目录对照已达上限。本次未记住清单，旧记录保留，不会自动清理。"
        }
    }
}

/// A local observation, not a backup, authorization or proof that every chunk can
/// be read. A pin deliberately cannot recover a Drive ID or workspace content.
struct WorkspaceHistoryCatalogPin {
    static let directory = ".pack-history-catalog-v1"
    private static let format = Data([0x50, 0x43, 0x50, 1]) // format marker
    private static let maxPins = 32
    private static let maxBytes = 8 + 32 * HistoryGraph.readLimit + 32

    let session: PackTrialLaunch.Session
    private let slot: String
    private let sealKey: SymmetricKey
    private let rowKey: SymmetricKey

    init(session: PackTrialLaunch.Session, originalRoot: String, subject: String, client: String,
         journalKey: SymmetricKey) throws {
        guard !subject.isEmpty, subject.utf8.count <= 255, !client.isEmpty, client.utf8.count <= 512
        else { throw HistoryCatalogPinIssue.unavailable }
        self.session = session
        let scope = Self.frame(["pack-local-catalog-v1", session.id,
            session.workspace.standardizedFileURL.path, originalRoot, subject, client])
        slot = WorkspaceHistory.hexDigest(scope) + ".pin"
        let salt = Data(SHA256.hash(data: scope))
        sealKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: journalKey, salt: salt,
            info: Data("pack-local-catalog-auth-v1".utf8), outputByteCount: 32)
        rowKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: journalKey, salt: salt,
            info: Data("pack-local-catalog-row-v1".utf8), outputByteCount: 32)
    }

    static func frame(_ fields: [String]) -> Data {
        var frame = Data()
        for field in fields {
            var length = UInt32(field.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(contentsOf: field.utf8)
        }
        return frame
    }

    enum Comparison: Equatable {
        case noReference
        case preserved(prior: Int, added: Int)
    }

    /// A diagnostic is read-only unless the user explicitly remembers just
    /// this visible catalog. It cannot authorize any other product operation.
    func compare(_ graph: HistoryGraph, recordVisible: Bool = false) throws -> Comparison {
        let root = open(session.workspace.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw HistoryCatalogPinIssue.unavailable }
        defer { close(root) }
        try Self.requirePrivateDirectory(root)
        if recordVisible {
            let created = mkdirat(root, Self.directory, 0o700) == 0
            guard created || errno == EEXIST else { throw HistoryCatalogPinIssue.unavailable }
        }
        let directory = openat(root, Self.directory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if directory < 0 {
            if !recordVisible && errno == ENOENT { return .noReference }
            throw HistoryCatalogPinIssue.unavailable
        }
        defer { close(directory) }
        try Self.requirePrivateDirectory(directory)
        // Also covers a previous process which created the directory and exited
        // before synchronizing its parent entry.
        if recordVisible && fsync(root) != 0 { throw HistoryCatalogPinIssue.unavailable }

        let access = recordVisible ? O_RDWR | O_CREAT : O_RDONLY
        let lock = openat(directory, ".lock", access | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw HistoryCatalogPinIssue.unavailable }
        defer { close(lock) }
        _ = try Self.privateFile(lock, failure: .unavailable)
        let kind = recordVisible ? LOCK_EX : LOCK_SH
        guard flock(lock, kind | LOCK_NB) == 0 else { throw HistoryCatalogPinIssue.unavailable }

        let rows = graph.catalogDigests(using: rowKey)
        guard rows.count == graph.recordCount else { throw HistoryCatalogPinIssue.damaged }
        if let old = try read(in: directory) {
            guard old.isSubset(of: rows) else { throw HistoryCatalogPinIssue.incomplete }
            if recordVisible && old != rows { try replace(rows, in: directory) }
            return .preserved(prior: old.count, added: rows.count - old.count)
        }
        guard recordVisible else { return .noReference }
        let container = session.workspace.appendingPathComponent(Self.directory, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: container.path)
        else { throw HistoryCatalogPinIssue.unavailable }
        guard entries.lazy.filter({ $0.hasSuffix(".pin") }).prefix(Self.maxPins).count < Self.maxPins
        else { throw HistoryCatalogPinIssue.capacity }
        try replace(rows, in: directory)
        return .noReference
    }

    private static func requirePrivateDirectory(_ fd: Int32) throws {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o170000 == 0o040000,
              st.st_mode & 0o077 == 0 else { throw HistoryCatalogPinIssue.unavailable }
    }

    private static func privateFile(_ fd: Int32, failure: HistoryCatalogPinIssue) throws -> Int {
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_nlink == 1,
              st.st_mode & 0o170000 == 0o100000, st.st_mode & 0o077 == 0,
              (0...Int64(Self.maxBytes)).contains(st.st_size) else { throw failure }
        return Int(st.st_size)
    }

    private func read(in directory: Int32) throws -> Set<Data>? {
        let fd = openat(directory, slot, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw HistoryCatalogPinIssue.unavailable
        }
        let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? input.close() }
        let length = try Self.privateFile(fd, failure: .damaged)
        guard length >= 40, let data = try? input.read(upToCount: Self.maxBytes + 1), data.count == length,
              data.prefix(4) == Self.format else { throw HistoryCatalogPinIssue.damaged }
        let payload = data.dropLast(32)
        guard HMAC<SHA256>.isValidAuthenticationCode(data.suffix(32), authenticating: payload, using: sealKey)
        else { throw HistoryCatalogPinIssue.damaged }
        let count = data[4..<8].reduce(0) { ($0 << 8) | Int($1) }
        guard count <= HistoryGraph.readLimit, length == 40 + 32 * count
        else { throw HistoryCatalogPinIssue.damaged }
        let rows = Set(stride(from: 8, to: 8 + 32 * count, by: 32).map { Data(data[$0..<($0 + 32)]) })
        guard rows.count == count else { throw HistoryCatalogPinIssue.damaged }
        return rows
    }

    private func replace(_ rows: Set<Data>, in directory: Int32) throws {
        var bytes = Self.format
        var count = UInt32(rows.count).bigEndian
        withUnsafeBytes(of: &count) { bytes.append(contentsOf: $0) }
        for row in rows.sorted(by: { $0.lexicographicallyPrecedes($1) }) { bytes.append(row) }
        let seal = HMAC<SHA256>.authenticationCode(for: bytes, using: sealKey)
        bytes.append(contentsOf: seal)
        // Only this private staging filename, under the same lock. A killed
        // writer may leave it behind; it was never adopted as the valid record.
        let temporary = ".pending"
        var info = stat()
        if fstatat(directory, temporary, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_uid == geteuid(), info.st_nlink == 1,
                  info.st_mode & 0o170000 == 0o100000, info.st_mode & 0o077 == 0,
                  unlinkat(directory, temporary, 0) == 0 else { throw HistoryCatalogPinIssue.unavailable }
        } else if errno != ENOENT {
            throw HistoryCatalogPinIssue.unavailable
        }
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HistoryCatalogPinIssue.unavailable }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? output.close()
            _ = unlinkat(directory, temporary, 0)
        }
        do {
            try output.write(contentsOf: bytes)
            try output.synchronize()
            try output.close()
        } catch { throw HistoryCatalogPinIssue.unavailable }
        guard renameat(directory, temporary, directory, slot) == 0, fsync(directory) == 0
        else { throw HistoryCatalogPinIssue.unavailable }
    }
}
