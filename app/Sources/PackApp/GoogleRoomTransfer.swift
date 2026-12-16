import Foundation
import CryptoKit

struct RoomTransfer: Codable, Identifiable {
    struct Item: Codable {
        let source: Int
        let work: String
        let checkpoint: String
        let review: Bool
    }
    let id: String
    let version: Int
    let title: String
    let brief: String
    let memory: String
    let items: [Item]

    var operation: UUID? {
        guard id.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else { return nil }
        var formatted = id
        for offset in [20, 16, 12, 8] {
            formatted.insert("-", at: formatted.index(formatted.startIndex, offsetBy: offset))
        }
        return UUID(uuidString: formatted)
    }

    func validate() throws {
        guard operation != nil, version == 1, (1...6).contains(items.count),
              !title.isEmpty, title.utf8.count <= 180, !brief.isEmpty, brief.utf8.count <= 6000,
              !memory.isEmpty, memory.utf8.count <= 65536, items.first?.review == false,
              items.dropLast().allSatisfy({ !$0.review }),
              Set(items.map(\.source)).count == items.count,
              items.allSatisfy({ $0.source > 0 && !$0.work.isEmpty && $0.work.utf8.count <= 3000
                  && $0.checkpoint.utf8.count <= 4096 }) else { throw GoogleConnectionError.invalid }
    }
}

struct GoogleRoomReceipt: Decodable {
    struct HandoffProof: Decodable {
        let instance: String
        let actor: Int
        let room: Int
        let task: Int
        let recipient: String
        let freshStop: Bool

        enum CodingKeys: String, CodingKey {
            case instance, actor, room, task, recipient
            case freshStop = "fresh_stop"
        }

        func matches(room: Int, task: Int, recipient: String) -> Bool {
            self.room == room && self.task == task && self.recipient == recipient
                && actor > 0 && instance.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil
        }

        func sameOrigin(_ comparator: Self) -> Bool {
            matches(room: comparator.room, task: comparator.task, recipient: comparator.recipient)
                && instance == comparator.instance && actor == comparator.actor
        }
    }

    let snapshot: RoomTransfer
    let digest: String
    let moved: Bool
    let handoff: HandoffProof?
}

struct PackMac: Identifiable, Equatable {
    let name: String
    let key: Data

    var id: String { SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined() }
    var label: String { name + " · " + String(id.prefix(6)) }
}

struct GoogleRoomCipher {
    let subject: String
    let secret: Curve25519.KeyAgreement.PrivateKey

    var publicKey: Data { secret.publicKey.rawRepresentation }

    static func current(subject: String) throws -> Self {
        let account = "mac-v1." + GoogleOAuth.base64URL(Data(SHA256.hash(data: Data(subject.utf8))))
        if let value = try GoogleDeviceVault.read(account) {
            return Self(subject: subject, secret: try .init(rawRepresentation: value))
        }
        let secret = Curve25519.KeyAgreement.PrivateKey()
        try GoogleDeviceVault.insert(secret.rawRepresentation, account: account)
        return Self(subject: subject, secret: secret)
    }

    private func key(peer: Data, sender: Data, receiver: Data) throws -> SymmetricKey {
        guard peer != publicKey else { throw GoogleConnectionError.invalid }
        let other = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer)
        let shared = try secret.sharedSecretFromKeyAgreement(with: other)
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(subject.utf8),
            sharedInfo: Data("pack-room-v1".utf8) + sender + receiver, outputByteCount: 32)
    }

    func seal(_ batch: RoomTransfer, to mac: PackMac) throws -> Data {
        try batch.validate()
        let encryptionKey = try key(peer: mac.key, sender: publicKey, receiver: mac.key)
        let data = try JSONEncoder().encode(batch)
        let box = try AES.GCM.seal(data, using: encryptionKey)
        guard let combined = box.combined, combined.count <= 500_000 else { throw GoogleConnectionError.invalid }
        return combined
    }

    func open(_ data: Data, sender: Data) throws -> RoomTransfer {
        let decryptionKey = try key(peer: sender, sender: sender, receiver: publicKey)
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: decryptionKey)
        let batch = try JSONDecoder().decode(RoomTransfer.self, from: plain)
        try batch.validate()
        return batch
    }
}

struct PackDrive {
    struct File: Codable, Identifiable {
        let id: String
        let name: String
        let appProperties: [String: String]?
        let createdTime: String?

        var device: PackMac? {
            guard appProperties?["kind"] == "mac-v1", let value = appProperties?["key"],
                  let key = Data(base64Encoded: value), key.count == 32 else { return nil }
            return PackMac(name: String(name.prefix(40)), key: key)
        }
    }

    let identity: GoogleIdentity
    let cipher: GoogleRoomCipher
    let renewal: GoogleLoginRenewal
    private let transport: GoogleLoginRenewal.Transport
    private let handoffTransport: GoogleLoginRenewal.Transport

    init(identity: GoogleIdentity, cipher: GoogleRoomCipher, renewal: GoogleLoginRenewal,
         transport: GoogleLoginRenewal.Transport? = nil) {
        self.identity = identity.accountLabel
        self.cipher = cipher
        self.renewal = renewal
        self.transport = transport ?? { request, limit in try await GoogleHTTP.data(request, limit: limit) }
        self.handoffTransport = transport ?? { request, limit in
            try await GoogleHTTP.data(request, limit: limit, strictHandoff: true)
        }
    }

    func call(_ url: String, body: Data? = nil, boundary: String = "", limit: Int = 524_288,
              handoffWrite: Bool = false) async throws -> Data {
        guard let endpoint = URL(string: url), endpoint.host == "www.googleapis.com",
              endpoint.scheme == "https", endpoint.user == nil, endpoint.password == nil,
              endpoint.port == nil,
              endpoint.path == "/drive/v3/files" || endpoint.path.hasPrefix("/drive/v3/files/") ||
                endpoint.path == "/upload/drive/v3/files" else { throw GoogleConnectionError.invalid }
        var request = URLRequest(url: endpoint)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("multipart/related; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        }
        return try await renewal.send(request, limit: limit, transport: handoffWrite ? handoffTransport : transport)
    }

    func list(namespace: String = "pack-room-v1") async throws -> [File] {
        guard Self.validDriveID(namespace) else { throw WorkspaceIssue.invalid }
        // Keep read-only headroom for concurrently appended journal entries.
        let fileLimit = namespace.hasPrefix("pack-versions-") ? HistoryGraph.readLimit : 5000
        struct Page: Decodable {
            let files: [File]
            let nextPageToken: String?
            let incompleteSearch: Bool?
        }
        // Cursors and physical IDs are scoped to this traversal. A logical
        // version can legitimately have several different Drive records.
        var seenTokens = Set<String>(), seenIDs = Set<String>()
        var files = [File]()
        var token: String?
        // Empty/short pages are legal. Bound progress independently of file
        // count even when every page returns a different continuation token.
        let maxPages = 4 * ((fileLimit + 99) / 100)
        repeat {
            try Task.checkCancellation()
            guard seenTokens.count < maxPages else { throw GoogleConnectionError.drive }
            var query = ["spaces": "appDataFolder", "pageSize": "100", "orderBy": "createdTime desc",
                         "fields": "nextPageToken,incompleteSearch,files(id,name,appProperties,createdTime)",
                         "q": "appProperties has { key='app' and value='\(namespace)' } and trashed=false"]
            query["pageToken"] = token
            let data = try await call("https://www.googleapis.com/drive/v3/files?" + GoogleHTTP.form(query))
            let page = try JSONDecoder().decode(Page.self, from: data)
            guard page.incompleteSearch != true, page.files.count <= fileLimit - files.count,
                  page.files.allSatisfy({ !$0.id.isEmpty && seenIDs.insert($0.id).inserted })
            else { throw GoogleConnectionError.drive }
            if let next = page.nextPageToken {
                guard !next.isEmpty, seenTokens.insert(next).inserted else { throw GoogleConnectionError.drive }
            }
            files.append(contentsOf: page.files)
            token = page.nextPageToken
        } while token != nil
        return files
    }

    @discardableResult
    func upload(name: String, properties: [String: String], data: Data, namespace: String = "pack-room-v1",
                handoffWrite: Bool = false) async throws -> String {
        let boundary = UUID().uuidString
        var tags = properties
        tags["app"] = namespace
        let metadata: [String: Any] = ["name": name, "parents": ["appDataFolder"], "appProperties": tags]
        var body = Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
        body.append(try JSONSerialization.data(withJSONObject: metadata))
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let result = try await call("https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id",
                                    body: body, boundary: boundary, handoffWrite: handoffWrite)
        guard let record = try JSONSerialization.jsonObject(with: result) as? [String: String],
              let id = record["id"], Self.validDriveID(id) else { throw GoogleConnectionError.drive }
        return id
    }

    func register(name: String) async throws {
        try await upload(name: name, properties: ["kind": "mac-v1", "key": cipher.publicKey.base64EncodedString()],
                         data: Data("Pack Mac".utf8))
    }

    func send(_ batch: RoomTransfer, to mac: PackMac, sealed: Data) async throws {
        try await upload(name: "pack-" + batch.id, properties: [
            "kind": "transfer-v1", "receiver": mac.id, "sender": cipher.publicKey.base64EncodedString()
        ], data: sealed, handoffWrite: true)
    }

    func receive(_ file: File) async throws -> RoomTransfer {
        guard file.id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil,
              file.appProperties?["receiver"] == PackMac(name: "", key: cipher.publicKey).id,
              let encoded = file.appProperties?["sender"], let sender = Data(base64Encoded: encoded) else {
            throw GoogleConnectionError.invalid
        }
        let data = try await call("https://www.googleapis.com/drive/v3/files/" + file.id + "?alt=media")
        let result = try cipher.open(data, sender: sender)
        guard file.name == "pack-" + result.id else { throw GoogleConnectionError.invalid }
        return result
    }
}
