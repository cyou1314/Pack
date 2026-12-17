import CryptoKit
import Foundation

/// A journal lives alongside, not inside, the v1 manual-backup catalogue. Publication
/// is append-only. A Drive listing is not a lock: simultaneous writers become siblings.
protocol HistoryTransport {
    var historySubject: String { get }
    var historyClientID: String? { get }
    func versions(in namespace: String) async throws -> [PackDrive.File]
    func readHistory(_ id: String, limit: Int) async throws -> Data
    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String
}

extension PackDrive: HistoryTransport {
    var historySubject: String { identity.subject }
    var historyClientID: String? { identity.clientID }

    func versions(in namespace: String) async throws -> [File] {
        try await list(namespace: namespace)
    }

    func readHistory(_ id: String, limit: Int) async throws -> Data {
        try await media(id, limit: limit)
    }

    func appendHistory(name: String, tags: [String: String], bytes: Data, in namespace: String) async throws -> String {
        try Task.checkCancellation()
        return try await upload(name: name, properties: tags, data: bytes, namespace: namespace)
    }

}

extension HistoryTransport {
    var historyClientID: String? { nil }

    func createHistory() async throws -> PackDrive.File {
        let id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let name = "journal-" + id
        let tags = ["kind": "journal-v2"]
        let key = SymmetricKey(size: .bits256)
        let file = try await appendHistory(name: name, tags: tags, bytes: key.withUnsafeBytes { Data($0) },
                                           in: "pack-room-v1")
        return PackDrive.File(id: file, name: name, appProperties: tags, createdTime: nil)
    }
}

enum HistoryIssue: LocalizedError {
    case changed, missing, limit, invalid

    var errorDescription: String? {
        switch self {
        case .changed: return "本机内容或云端分支已变化。没有覆盖，请刷新后重新核对。"
        case .missing: return "历史版本缺失，已停止同步。请检查账号与云端文件。"
        case .limit: return "同步空间版本过多，请新建空间。旧版本仍保留。"
        case .invalid: return "同步记录校验失败，原有工作区未被替换。"
        }
    }
}

struct HistoryContent {
    let header: WorkspaceHeader
    let body: Data

    init(export: Data) throws {
        guard export.count <= WorkspaceArchive.limit, let line = export.firstIndex(of: 10),
              let prefs = try? JSONDecoder().decode(WorkspaceHeader.self, from: export.prefix(upTo: line))
        else { throw HistoryIssue.invalid }
        _ = try WorkspaceArchive.summary(export, id: prefs.id)
        header = prefs
        body = Data(export.suffix(from: line + 1))
    }

    // A post-restore baseline uses the sanitized Hub projection, not pre-import
    // capabilities. A fresh transport operation is required on every application.
    static func baseline(_ prefs: WorkspaceHeader, bodyHash: String) throws -> String {
        let normalized = WorkspaceHeader(id: "", drafts: prefs.drafts, seen: prefs.seen,
                                         room: prefs.room, repository: prefs.repository)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return WorkspaceHistory.hexDigest(try encoder.encode(normalized) + Data(bodyHash.utf8))
    }

    func baseline() throws -> String {
        try Self.baseline(header, bodyHash: WorkspaceHistory.hexDigest(body))
    }

    private static let framing = Data(#"{"journal":true,"#.utf8)
    static let portableLimit = WorkspaceArchive.limit - (framing.count - 1)

    static func checkPortableSize(_ bytes: Int) throws {
        guard (1...portableLimit).contains(bytes) else { throw WorkspaceIssue.size }
    }

    func stageData(ticket: String) throws -> Data {
        let data = try encode(ticket: ticket)
        let prefix = Self.framing
        guard data.first == 123, data.count + prefix.count - 1 <= WorkspaceArchive.limit
        else { throw WorkspaceIssue.size }
        return prefix + data.dropFirst()
    }

    // The export ticket is random. It is neither logical data nor a change.
    func encode(ticket: String = String(repeating: "0", count: 32)) throws -> Data {
        let prefs = WorkspaceHeader(id: ticket, drafts: header.drafts, seen: header.seen,
                                    room: header.room, repository: header.repository)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(prefs)
        data.append(10)
        data.append(body)
        try Self.checkPortableSize(data.count)
        return data
    }

    // Header edits (including drafts) never invalidate a body block. The Hub emits
    // the body using canonical object keys; arrays and opaque agent bytes keep order.
    func blocks() throws -> [Data] {
        let normalized = try encode()
        let prefix = normalized.count - body.count
        var parts = [Data]()
        for span in [0..<prefix, prefix..<normalized.count] {
            for start in stride(from: span.lowerBound, to: span.upperBound, by: WorkspaceArchive.chunkSize) {
                parts.append(normalized.subdata(in: start..<min(start + WorkspaceArchive.chunkSize, span.upperBound)))
            }
        }
        return parts
    }

    /// Only fast-forward draft text when every non-draft byte is identical.
    /// Never splice independently allocated relational IDs, tasks or usage ledgers.
    func canPullDrafts(from remote: Self) -> Bool {
        body == remote.body && header.repository == remote.header.repository
            && header.seen == remote.header.seen && header.room == remote.header.room
    }
}

struct HistoryVersion: Identifiable {
    let id: String
    let parents: [String]
    let file: PackDrive.File

    var label: String {
        let timestamp = file.createdTime ?? ""
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp)
        return (date?.formatted(date: .abbreviated, time: .standard) ?? timestamp)
            + " · " + String(id.prefix(10))
    }
}

struct HistoryGraph {
    static let writeLimit = 5000
    static let readLimit = 10000
    private struct Physical: Equatable {
        let logicalID: String
        let parents: [String]
    }

    private let physical: [String: Physical]
    let recordCount: Int
    let versions: [HistoryVersion]
    let byID: [String: HistoryVersion]
    let tips: Set<String>

    init(_ versions: [HistoryVersion]) throws {
        guard versions.count <= Self.readLimit else { throw HistoryIssue.limit }
        recordCount = versions.count
        var records = [String: Physical]()
        var index = [String: HistoryVersion]()
        var links = Set<String>()
        for item in versions {
            let row = Physical(logicalID: item.id, parents: item.parents)
            if let existing = records[item.file.id], existing != row { throw HistoryIssue.invalid }
            records[item.file.id] = row
            // A lost HTTP response can produce an identical immutable publication.
            if let existing = index[item.id] {
                guard existing.parents == item.parents else { throw HistoryIssue.invalid }
                continue
            }
            index[item.id] = item
            links.formUnion(item.parents)
        }
        guard links.isSubset(of: Set(index.keys)) else { throw HistoryIssue.missing }
        var remaining = index.mapValues { $0.parents.count }
        var children = [String: [String]]()
        for entry in index.values {
            for parent in entry.parents { children[parent, default: []].append(entry.id) }
        }
        var queue = index.keys.filter { remaining[$0] == 0 }
        var visited = 0
        while let next = queue.popLast() {
            visited += 1
            for child in children[next] ?? [] {
                remaining[child, default: 0] -= 1
                if remaining[child] == 0 { queue.append(child) }
            }
        }
        guard visited == index.count else { throw HistoryIssue.invalid }
        physical = records
        byID = index
        self.versions = index.values.sorted {
            ($0.file.createdTime ?? "", $0.id) > ($1.file.createdTime ?? "", $1.id)
        }
        tips = Set(index.keys).subtracting(links)
    }

    /// An append-only observation must keep every previously seen remote
    /// file bound to the same logical revision and parent set. Reordering
    /// rows, newer timestamps and additional immutable copies are harmless.
    func preservesCatalog(_ prior: Self) -> Bool {
        recordCount >= prior.recordCount
            && prior.physical.allSatisfy { physical[$0.key] == $0.value }
    }

    func catalogDigests(using key: SymmetricKey) -> Set<Data> {
        Set(physical.map { file, row in
            // Length framing binds the exact physical file, logical ID and
            // parent set without storing any of these identifiers on disk.
            let bytes = WorkspaceHistoryCatalogPin.frame([file, row.logicalID] + row.parents)
            return Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key))
        })
    }

    func containsRecord(_ version: HistoryVersion) -> Bool {
        physical[version.file.id] == Physical(logicalID: version.id, parents: version.parents)
    }

    func includes(_ earlier: String, in later: String) -> Bool {
        var pending = [later]
        var visited = Set<String>()
        while let next = pending.popLast() {
            guard visited.insert(next).inserted, let item = byID[next] else { continue }
            if next == earlier { return true }
            pending.append(contentsOf: item.parents)
        }
        return false
    }
}

struct WorkspaceHistory {
    /// Only the catalog write-cap guard below emits this proof. Neither a
    /// transport error nor a failed post-publication listing can produce it.
    struct CapacityRefusedBeforeWrite: Error {
        fileprivate init() {}
    }

    struct Part: Codable {
        let hash: String
        let file: String
        let count: Int
    }

    struct Manifest: Codable {
        let schema: Int
        let fingerprint: String
        let parents: [String]
        let parts: [Part]
    }

    let drive: any HistoryTransport
    let space: String
    private let key: SymmetricKey
    private let domain: String
    private let namespace: String

    init(drive: any HistoryTransport, root: PackDrive.File) async throws {
        guard root.appProperties?["kind"] == "journal-v2", PackDrive.validDriveID(root.id),
              root.name.hasPrefix("journal-"), Self.hex(String(root.name.dropFirst(8)), length: 32),
              !drive.historySubject.isEmpty else { throw HistoryIssue.invalid }
        let secret = try await drive.readHistory(root.id, limit: 32)
        guard secret.count == 32 else { throw HistoryIssue.invalid }
        self.drive = drive
        space = root.id
        let scope = "pack-history-v2|\(drive.historySubject)|\(root.id)|\(root.name)"
        domain = scope
        key = Self.journalKey(secret, domain: scope)
        namespace = "pack-versions-" + Self.hexDigest(Data(root.id.utf8))
    }

    private static func journalKey(_ secret: Data, domain: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret),
                              salt: Data(domain.utf8), info: Data("pack-history".utf8), outputByteCount: 32)
    }

    static func hexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func hex(_ s: String, length: Int = 64) -> Bool {
        s.utf8.count == length && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func tag(_ value: String) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    private func seal(_ data: Data, scope: String) throws -> Data {
        guard let result = try AES.GCM.seal(data, using: key, authenticating: Data((domain + "|" + scope).utf8)).combined
        else { throw HistoryIssue.invalid }
        return result
    }

    private func open(_ data: Data, scope: String) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                         authenticating: Data((domain + "|" + scope).utf8))
    }

    private func versionID(_ hash: String, _ parents: [String]) -> String {
        tag("revision|" + hash + "|" + parents.joined(separator: ","))
    }

    func list() async throws -> HistoryGraph {
        let files = try await drive.versions(in: namespace)
        // The same Drive ID repeated within this read is not a second copy.
        // A duplicated page can hide a missing record. Reject the listing.
        guard Set(files.map(\.id)).count == files.count else { throw HistoryIssue.invalid }
        let entries = try files.map { file -> HistoryVersion in
            guard let tags = file.appProperties, tags["kind"] == "revision-v2",
                  PackDrive.validDriveID(file.id), Self.hex(file.name),
                  let count = Int(tags["count"] ?? ""), (0...16).contains(count) else { throw HistoryIssue.invalid }
            let parents = (0..<count).compactMap { tags["p\($0)"] }
            guard parents.count == count, parents.allSatisfy({ Self.hex($0) }),
                  parents == Set(parents).sorted(),
                  tags["auth"] == tag("parents|" + file.name + "|" + parents.joined(separator: ","))
            else { throw HistoryIssue.invalid }
            return HistoryVersion(id: file.name, parents: parents, file: file)
        }
        return try HistoryGraph(entries)
    }

    /// Only metadata reads and, after explicit review, a local hashed receipt.
    /// The live identity gate is called again after the last suspension.
    @MainActor
    func auditCatalog(in session: PackTrialLaunch.Session, recording reviewed: HistoryGraph? = nil,
                      validate: @MainActor () throws -> Void) async throws
        -> (graph: HistoryGraph, observation: WorkspaceHistoryCatalogPin.Comparison) {
        try validate()
        guard let clientID = drive.historyClientID else { throw HistoryCatalogPinIssue.unavailable }
        let listed = try await list()
        try validate()
        // A still-open window can hold yesterday's key. Confirm the same
        // original root again under the active session before reading or
        // remembering its local receipt. Never try an alternate key or root.
        let currentSecret = try await drive.readHistory(space, limit: 32)
        try Task.checkCancellation()
        try validate()
        let challenge = Data("pack-local-catalog-live-root-v1".utf8)
        guard currentSecret.count == 32,
              HMAC<SHA256>.isValidAuthenticationCode(
                Data(HMAC<SHA256>.authenticationCode(for: challenge,
                    using: Self.journalKey(currentSecret, domain: domain))),
                authenticating: challenge, using: key)
        else { throw HistoryCatalogPinIssue.damaged }
        if let reviewed, !listed.preservesCatalog(reviewed) || !reviewed.preservesCatalog(listed) {
            throw HistoryIssue.changed
        }
        let pin = try WorkspaceHistoryCatalogPin(session: session, originalRoot: space,
            subject: drive.historySubject, client: clientID, journalKey: key)
        let result = try pin.compare(listed, recordVisible: reviewed != nil)
        return (listed, result)
    }

    func manifest(_ version: HistoryVersion) async throws -> Manifest {
        let data = try await drive.readHistory(version.file.id, limit: 32_768)
        let plain = try open(data, scope: "manifest|" + version.id)
        let m = try JSONDecoder().decode(Manifest.self, from: plain)
        guard m.schema == 2, m.parents == version.parents, Self.hex(m.fingerprint),
              versionID(m.fingerprint, m.parents) == version.id,
              (2...24).contains(m.parts.count) else { throw HistoryIssue.invalid }
        var bytes = 0
        for p in m.parts {
            guard Self.hex(p.hash), PackDrive.validDriveID(p.file),
                  (1...WorkspaceArchive.chunkSize).contains(p.count) else { throw HistoryIssue.invalid }
            bytes += p.count
        }
        try HistoryContent.checkPortableSize(bytes)
        return m
    }

    func content(_ version: HistoryVersion) async throws -> HistoryContent {
        let m = try await manifest(version)
        var bytes = Data()
        for part in m.parts {
            try Task.checkCancellation()
            let box = try await drive.readHistory(part.file, limit: part.count + WorkspaceArchive.overhead)
            let plain = try open(box, scope: "block|" + part.hash)
            guard plain.count == part.count, Self.hexDigest(plain) == part.hash else { throw HistoryIssue.invalid }
            bytes.append(plain)
        }
        guard Self.hexDigest(bytes) == m.fingerprint else { throw HistoryIssue.invalid }
        let result = try HistoryContent(export: bytes)
        guard try result.encode() == bytes else { throw HistoryIssue.invalid }
        return result
    }

    /// Each manifest is a complete recipe: recovery never needs to replay deltas.
    /// A pre-existing tip that appeared during upload survives as a sibling.
    func publish(_ content: HistoryContent, parents: Set<String>, graph: HistoryGraph,
                 reuse: HistoryVersion? = nil, expectedTips: Set<String>? = nil) async throws -> String {
        guard parents.count <= 16 else { throw HistoryIssue.limit }
        guard parents.isSubset(of: Set(graph.byID.keys)) else { throw HistoryIssue.missing }
        let ordered = parents.sorted()
        let digest = Self.hexDigest(try content.encode())
        let id = versionID(digest, ordered)
        if let existing = graph.byID[id] {
            _ = try await self.content(existing)
            return id
        }
        guard graph.recordCount < HistoryGraph.writeLimit else { throw CapacityRefusedBeforeWrite() }
        var pool = [String: Part]()
        if let base = reuse ?? ordered.first.flatMap({ graph.byID[$0] }) {
            let prior = try await manifest(base)
            for p in prior.parts { pool[p.hash] = p }
        }
        var entries = [Part]()
        for block in try content.blocks() {
            try Task.checkCancellation()
            let hash = Self.hexDigest(block)
            if let old = pool[hash], old.count == block.count {
                entries.append(old)
                continue
            }
            let name = UUID().uuidString
            let file = try await drive.appendHistory(name: name, tags: ["kind": "block-v2"],
                bytes: seal(block, scope: "block|" + hash), in: "pack-blocks-v2")
            guard PackDrive.validDriveID(file) else { throw HistoryIssue.invalid }
            let part = Part(hash: hash, file: file, count: block.count)
            pool[hash] = part
            entries.append(part)
        }
        // Do not make a broken recipe discoverable. Verify availability and
        // authentication of reused and new blocks before publishing the manifest.
        for part in entries {
            try Task.checkCancellation()
            let box = try await drive.readHistory(part.file, limit: part.count + WorkspaceArchive.overhead)
            let plain = try open(box, scope: "block|" + part.hash)
            guard plain.count == part.count, Self.hexDigest(plain) == part.hash else { throw HistoryIssue.invalid }
        }
        let m = Manifest(schema: 2, fingerprint: digest, parents: ordered, parts: entries)
        let bytes = try seal(JSONEncoder().encode(m), scope: "manifest|" + id)
        var tags = ["kind": "revision-v2", "count": String(ordered.count),
                    "auth": tag("parents|" + id + "|" + ordered.joined(separator: ","))]
        for (index, parent) in ordered.enumerated() { tags["p\(index)"] = parent }
        try Task.checkCancellation()
        // A concurrent write after this last read is still a sibling, never
        // overwritten. A write observed during verification invalidates review.
        if let expectedTips {
            let fresh = try await list()
            guard fresh.tips == expectedTips, fresh.preservesCatalog(graph) else { throw HistoryIssue.changed }
        }
        try Task.checkCancellation()
        let file = try await drive.appendHistory(name: id, tags: tags, bytes: bytes, in: namespace)
        guard PackDrive.validDriveID(file) else { throw HistoryIssue.invalid }
        let remote = PackDrive.File(id: file, name: id, appProperties: tags, createdTime: nil)
        let verified = try await manifest(HistoryVersion(id: id, parents: ordered, file: remote))
        guard verified.fingerprint == digest else { throw HistoryIssue.invalid }
        return id
    }
}

// Never infer a parent by wall-clock ordering or use another device's current
// head as our base. A lost acknowledgment can be retried from the old cursor.
struct HistoryCursor: Equatable {
    let id: String
    let baseline: String

    let imported: Bool

    init(id: String, baseline: String, imported: Bool = false) {
        self.id = id
        self.baseline = baseline
        self.imported = imported
    }

    static func restored(receipt: Data, applied: String, pending: [String: String]) throws -> Self {
        struct Receipt: Decodable { let journalBody: String }
        let prefs = try JSONDecoder().decode(WorkspaceHeader.self, from: receipt)
        let hash = try JSONDecoder().decode(Receipt.self, from: receipt).journalBody
        guard applied == prefs.id, pending["ticket"] == applied, let id = pending["version"],
              hash.utf8.count == 64 else { throw HistoryIssue.invalid }
        return Self(id: id, baseline: try HistoryContent.baseline(prefs, bodyHash: hash), imported: true)
    }
}

struct HistoryReview {
    let operation = UUID()
    let version: HistoryVersion
    let content: HistoryContent
    let local: String
    let tips: Set<String>
    let cursor: HistoryCursor?
    let summary: String
    let draftOnly: Bool

    let safetyVerified: Bool
    var protected: Bool { safetyVerified && cursor?.baseline == local }

    func validate(graph: HistoryGraph, current: HistoryContent, cursor: HistoryCursor?) throws {
        guard self.cursor == cursor, tips == graph.tips, graph.containsRecord(version),
              try current.baseline() == local else { throw HistoryIssue.changed }
    }
}

extension WorkspaceHistory {
    func checkpointKey() -> String {
        "history.v2." + Self.hexDigest(Data((drive.historySubject + "|" + space).utf8))
    }

    func backup(_ local: HistoryContent, cursor: HistoryCursor?, graph: HistoryGraph,
                verifyUnchanged: Bool = true) async throws -> HistoryCursor {
        let fingerprint = try local.baseline()
        if let cursor {
            guard graph.byID[cursor.id] != nil else { throw HistoryIssue.missing }
            if cursor.baseline == fingerprint {
                if verifyUnchanged { try await verifySafety(cursor, local: local, graph: graph) }
                return cursor
            }
        }
        let id = try await publish(local, parents: cursor.map { Set([$0.id]) } ?? [], graph: graph)
        return HistoryCursor(id: id, baseline: fingerprint)
    }

    /// An authenticated catalog entry is not a usable safety copy. Check the
    /// recipe AND each block before allowing any replacement. Imported DB bodies
    /// were sanitized by the launcher; their full header must still match.
    func verifySafety(_ cursor: HistoryCursor?, local: HistoryContent, graph: HistoryGraph) async throws {
        guard let cursor, let saved = graph.byID[cursor.id], try local.baseline() == cursor.baseline
        else { throw HistoryIssue.changed }
        let original = try await content(saved)
        guard try HistoryContent.baseline(original.header, bodyHash: "") ==
            HistoryContent.baseline(local.header, bodyHash: ""),
            cursor.imported || original.body == local.body else { throw HistoryIssue.invalid }
    }

    func review(_ id: String, graph: HistoryGraph, local: HistoryContent, cursor: HistoryCursor?) async throws -> HistoryReview {
        guard let version = graph.byID[id] else { throw HistoryIssue.missing }
        let remote = try await content(version)
        let baseline = try local.baseline()
        var verified = false
        if cursor?.baseline == baseline {
            // Permit viewing an intact branch even when the old version is gone.
            do {
                try await verifySafety(cursor, local: local, graph: graph)
                verified = true
            } catch { try Task.checkCancellation() }
        }
        let changed = remote.header.drafts.filter { local.header.drafts[$0.key] != $0.value }.count
        let removed = local.header.drafts.keys.filter { remote.header.drafts[$0] == nil }.count
        let summary = try WorkspaceArchive.summary(remote.encode(), id: remote.header.id)
            + " · 相对本机草稿新增或更改 \(changed)，删除 \(removed)"
        let draftOnly = verified && graph.tips == [id] && cursor?.baseline == baseline
            && cursor.map { graph.includes($0.id, in: id) } == true
            && local.canPullDrafts(from: remote) && local.header.drafts != remote.header.drafts
        return HistoryReview(version: version, content: remote, local: baseline, tips: graph.tips,
                             cursor: cursor, summary: summary, draftOnly: draftOnly, safetyVerified: verified)
    }

    func resolve(_ review: HistoryReview, graph: HistoryGraph, current: HistoryContent,
                 cursor: HistoryCursor?) async throws -> String {
        try review.validate(graph: graph, current: current, cursor: cursor)
        guard review.protected, let cursor, graph.byID[cursor.id] != nil,
              let selected = graph.byID[review.version.id] else { throw HistoryIssue.changed }
        try await verifySafety(cursor, local: current, graph: graph)
        if graph.tips == [selected.id] { return selected.id }
        if graph.tips.count == 1, let tip = graph.tips.first, let existing = graph.byID[tip],
           try await manifest(existing).fingerprint == Self.hexDigest(review.content.encode()) {
            _ = try await content(existing)
            return tip
        }
        do {
            return try await publish(review.content, parents: graph.tips, graph: graph, reuse: selected,
                                     expectedTips: graph.tips)
        } catch is CapacityRefusedBeforeWrite {
            // Keep the existing resolution contract; only backup orchestration
            // consumes the pre-write proof to change its own status.
            throw HistoryIssue.limit
        }
    }
}
