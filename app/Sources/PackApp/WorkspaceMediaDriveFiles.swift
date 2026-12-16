import CryptoKit
import Foundation
import PackCore

protocol WorkspaceMediaCloudFiles: Sendable {
    var subject: String { get }
    var clientID: String { get }
    func reserve(_ count: Int) async throws -> [String]
    func read(id: String, limit: Int) async throws -> Data?
    func create(id: String, data: Data, properties: [String: String]) async throws
    func roots() async throws -> [PackDrive.File]
}

/// Google pre-generated *server* IDs: https://developers.google.com/workspace/drive/api/reference/rest/v3/files/generateIds
/// Recreating a used binary ID returns 409. The caller must still read back
/// and authenticate that object's bytes. Filenames are never identity.
@MainActor
final class WorkspaceMediaDriveFiles: WorkspaceMediaCloudFiles {
    nonisolated let subject: String
    nonisolated let clientID: String
    static let catalog = "pack-media-v3"
    enum Response: Error { case missing, exists }
    typealias Exchange = @MainActor (URLRequest, Int) async throws -> Data
    private let authorize: @MainActor () throws -> Void
    private let exchange: Exchange
    private let listFiles: @MainActor () async throws -> [PackDrive.File]

    convenience init(drive: PackDrive, currentTrial: @escaping @MainActor () -> Bool = { true }) {
        self.init(drive: drive, currentTrial: currentTrial, currentDrive: { PackGoogleAccount.shared.drive },
                  transport: { request, limit in try await Self.http(request, limit: limit) })
    }

    /// The production and fixture paths share broker, epoch and active trial
    /// checks. Only the session source and final HTTP exchange are injectable.
    convenience init(drive: PackDrive, currentTrial: @escaping @MainActor () -> Bool,
                     currentDrive: @escaping @MainActor () -> PackDrive?, transport: @escaping Exchange) {
        self.init(subject: drive.identity.subject, clientID: drive.identity.clientID, authorize: {
            guard currentTrial(), let active = currentDrive(), drive.renewal.active,
                  drive.identity.matchesSession(active.identity),
                  active.renewal === drive.renewal else { throw WorkspaceIssue.unavailable }
        }, exchange: { request, limit in
            try await drive.renewal.send(request, limit: limit, transport: transport)
        }, list: { try await drive.list(namespace: Self.catalog) })
    }

    /// The integration fixture exercises the same request builder and status
    /// semantics without constructing a broker or contacting Google.
    init(subject: String, clientID: String, authorize: @escaping @MainActor () throws -> Void,
         exchange: @escaping Exchange, list: @escaping @MainActor () async throws -> [PackDrive.File]) {
        self.subject = subject
        self.clientID = clientID
        self.authorize = authorize
        self.exchange = exchange
        self.listFiles = list
    }

    /// Controller calls this synchronously at the final handoff too, not
    /// only from inside the last network request.
    func requireCurrentSession() throws { try check() }

    private func check() throws {
        try Task.checkCancellation()
        try authorize()
    }

    private func request(_ path: String, body: Data? = nil, boundary: String? = nil,
                         limit: Int) async throws -> Data {
        try check()
        guard let url = URL(string: "https://www.googleapis.com" + path) else { throw WorkspaceIssue.invalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        if let body, let boundary {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("multipart/related; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        }
        let result = try await exchange(request, limit)
        try check()
        guard result.count <= limit else { throw WorkspaceIssue.size }
        return result
    }

    private static func http(_ request: URLRequest, limit: Int) async throws -> Data {
        let (bytes, response) = try await GoogleHTTP.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw WorkspaceIssue.invalid }
        switch http.statusCode {
        case 401: throw GoogleConnectionError.expired
        case 404: throw Response.missing
        case 409: throw Response.exists
        case 200..<300: break
        default: throw GoogleConnectionError.drive
        }
        var output = Data()
        for try await byte in bytes {
            guard output.count < limit else { throw WorkspaceIssue.size }
            output.append(byte)
        }
        return output
    }

    func reserve(_ count: Int) async throws -> [String] {
        struct Result: Decodable { let ids: [String]; let space: String; let kind: String }
        guard (1...1000).contains(count) else { throw WorkspaceIssue.invalid }
        let result = try await request("/drive/v3/files/generateIds?space=appDataFolder&type=files&count=" + String(count),
                                       limit: 300_000)
        let record = try JSONDecoder().decode(Result.self, from: result)
        guard record.space == "appDataFolder", record.kind == "drive#generatedIds", record.ids.count == count,
              Set(record.ids).count == count, record.ids.allSatisfy(PackDrive.validDriveID)
        else { throw WorkspaceIssue.invalid }
        return record.ids
    }

    func read(id: String, limit: Int) async throws -> Data? {
        guard PackDrive.validDriveID(id), (1...(WorkspaceLargeMediaArchive.chunkBytes + 28)).contains(limit)
        else { throw WorkspaceIssue.invalid }
        do { return try await request("/drive/v3/files/" + id + "?alt=media", limit: limit) }
        catch Response.missing { return nil }
    }

    /// A retry buffer must never turn a removed object or revoked login into
    /// a successful restore. Ask the live session about this exact Drive ID.
    /// If SHA-256 is unavailable, use a fresh, authenticated media download.
    func confirmsChunk(id: String, size: Int, sha256: String) async throws -> Bool {
        struct Access: Decodable { let canDownload: Bool? }
        struct Metadata: Decodable {
            let id: String
            let trashed: Bool?
            let capabilities: Access?
            let size: String?
            let sha256Checksum: String?
        }
        guard PackDrive.validDriveID(id) else { throw WorkspaceIssue.invalid }
        let fields = "?fields=id,trashed,capabilities(canDownload),size,sha256Checksum"
        let raw = try await request("/drive/v3/files/" + id + fields, limit: 4096)
        let row = try JSONDecoder().decode(Metadata.self, from: raw)
        guard row.id == id, row.trashed != true, row.capabilities?.canDownload != false
        else { throw WorkspaceIssue.unavailable }
        return row.trashed == false && row.capabilities?.canDownload == true
            && row.size == String(size) && row.sha256Checksum?.lowercased() == sha256
    }

    func create(id: String, data: Data, properties: [String: String]) async throws {
        guard PackDrive.validDriveID(id), (1...(WorkspaceLargeMediaArchive.chunkBytes + 28)).contains(data.count)
        else { throw WorkspaceIssue.invalid }
        let marker = UUID().uuidString
        let metadata: [String: Any] = ["id": id, "parents": ["appDataFolder"], "name": "pack-media-" + id,
                                        "mimeType": "application/octet-stream", "appProperties": properties]
        var body = Data("--\(marker)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body.append(try JSONSerialization.data(withJSONObject: metadata))
        body.append(Data("\r\n--\(marker)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(marker)--\r\n".utf8))
        do {
            let reply = try await request("/upload/drive/v3/files?uploadType=multipart&fields=id",
                                          body: body, boundary: marker, limit: 4096)
            let row = try JSONSerialization.jsonObject(with: reply) as? [String: String]
            guard row?["id"] == id else { throw WorkspaceIssue.invalid }
        } catch Response.exists {
            // Recheck authorization after swallowing the Drive conflict.
            try check()
        }
    }

    func roots() async throws -> [PackDrive.File] {
        try check()
        let files = try await listFiles()
        try check()
        return files
    }
}

struct WorkspaceMediaMappedTransport: WorkspaceLargeMediaTransport {
    let mapping: [String: String]
    let files: any WorkspaceMediaCloudFiles
    var beforeCreate: @Sendable () throws -> Void = {}

    func read(_ id: String, limit: Int) async throws -> Data? {
        guard let remote = mapping[id] else { throw WorkspaceIssue.invalid }
        return try await files.read(id: remote, limit: limit)
    }

    func createIfAbsent(_ data: Data, id: String) async throws {
        guard let remote = mapping[id] else { throw WorkspaceIssue.invalid }
        try beforeCreate()
        try await files.create(id: remote, data: data, properties: [:])
    }
}
