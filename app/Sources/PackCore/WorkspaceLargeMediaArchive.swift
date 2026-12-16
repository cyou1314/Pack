import CryptoKit
import Darwin
import Foundation

/// An isolated V3 media lane. Only an authenticated, already-published
/// room/message attachment should be provided here. This is not the Pack
/// chat picker, local media receipt store, or existing V1/V2 workspace codec.
package protocol WorkspacePublishedMediaSource: Sendable {
    /// Return exactly the requested bytes of the immutable publication, after
    /// enforcing the scope, live room/message binding, and asset identity.
    /// A stale, deleted, private or inaccessible publication must throw.
    func readPublished(_ asset: WorkspaceLargeMediaArchive.Asset,
                               scope: WorkspaceLargeMediaArchive.Scope,
                               offset: Int, count: Int) async throws -> Data
}

/// The actual cloud adapter must provide immutable, create-if-absent objects at
/// a stable logical address, even under concurrent retry and lost ACK. The
/// caller must not treat arbitrary duplicate filenames as this guarantee.
package protocol WorkspaceLargeMediaTransport: Sendable {
    func read(_ id: String, limit: Int) async throws -> Data?
    func createIfAbsent(_ data: Data, id: String) async throws
}

/// Optional, restore-only. A checkpoint is not authority to read any object:
/// each hit must be revalidated online and pass the usual AEAD and file hash.
/// Only accepted sealed chunks (never a key, manifest or plaintext) are saved.
package protocol WorkspaceMediaRestoreCheckpoint: Sendable {
    func candidate(_ id: String, count: Int) async throws -> Data?
    func appendAuthenticated(_ sealed: Data) async throws
}

package struct WorkspaceLargeMediaArchive {
    package struct Scope: Equatable, Sendable, Codable {
        package let accountSubject: String
        package let workspace: UUID

        package init(accountSubject: String, workspace: UUID) throws {
            guard (1...256).contains(accountSubject.utf8.count),
                  accountSubject == accountSubject.trimmingCharacters(in: .whitespacesAndNewlines),
                  !accountSubject.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw Issue.invalid }
            self.accountSubject = accountSubject
            self.workspace = workspace
        }
    }

    package enum Kind: String, Codable, Sendable { case jpeg = "jpg", png, mp4 }

    package struct Asset: Codable, Equatable, Sendable {
        package let id: UUID
        package let room: Int
        package let message: Int
        package let kind: Kind
        package let length: Int
        package let sha256: String
        // Only for a local file the user explicitly published to this backup,
        // never a group message or a private Pack draft/reference.
        package let approvedSelection: UUID?

        package init(id: UUID, room: Int, message: Int, kind: Kind, length: Int, sha256: String,
                     approvedSelection: UUID? = nil) {
            self.id = id
            self.room = room
            self.message = message
            self.kind = kind
            self.length = length
            self.sha256 = sha256
            self.approvedSelection = approvedSelection
        }
    }

    /// Preallocate and keep this immutable plan (including its id) across
    /// attempts. Changing the snapshot uses a new plan, not new chunk ids on
    /// every retry. No private paths, prompts or draft text are serialized.
    package struct Plan: Codable, Equatable, Sendable {
        package let id: UUID
        package let assets: [Asset]

        package init(id: UUID, assets: [Asset]) throws {
            self.id = id
            self.assets = assets.sorted { $0.id.uuidString < $1.id.uuidString }
            try validate()
        }

        fileprivate func validate() throws {
            guard (1...WorkspaceLargeMediaArchive.assetLimit).contains(assets.count),
                  assets == assets.sorted(by: { $0.id.uuidString < $1.id.uuidString }),
                  Set(assets.map(\.id)).count == assets.count else { throw Issue.invalid }
            var total = 0
            for asset in assets {
                let roomPublication = asset.room > 0 && asset.message > 0 && asset.approvedSelection == nil
                let directOptIn = asset.room == 0 && asset.message == 0 && asset.approvedSelection == id
                guard roomPublication || directOptIn,
                      (1...WorkspaceLargeMediaArchive.assetBytes).contains(asset.length),
                      asset.sha256.utf8.count == 64, asset.sha256.utf8.allSatisfy({
                          (48...57).contains($0) || (97...102).contains($0)
                      }) else { throw Issue.invalid }
                total += asset.length
                guard total <= WorkspaceLargeMediaArchive.snapshotBytes else { throw Issue.limit }
            }
        }
    }

    package enum Issue: Error, Equatable { case invalid, limit, missing, conflict, sourceChanged }

    /// Only a verified stage is handed back. It is not appended to a live
    /// workspace, adopted by the launcher, or itself a portable V1/V2 backup.
    package struct Stage {
        package let directory: URL
        package let plan: Plan
        fileprivate let recoveryTicket: WorkspaceMediaStageReview.Ticket?

        init(directory: URL, plan: Plan, recoveryTicket: WorkspaceMediaStageReview.Ticket? = nil) {
            self.directory = directory; self.plan = plan; self.recoveryTicket = recoveryTicket
        }

        package func confirmLocalStage() throws {
            try recoveryTicket?.retire()
        }

        package func file(for asset: Asset) -> URL? {
            guard plan.assets.contains(asset) else { return nil }
            return directory.appendingPathComponent(asset.id.uuidString + "." + asset.kind.rawValue)
        }
    }

    package static let chunkBytes = 1 * 1024 * 1024
    package static let assetBytes = 256 * 1024 * 1024
    package static let snapshotBytes = 512 * 1024 * 1024
    package static let assetLimit = 256
    private static let manifestBytes = 128 * 1024
    private static let overhead = 28  // CryptoKit combined: 12-byte nonce + 16-byte tag.

    private struct Manifest: Codable {
        let version: Int
        let plan: Plan
    }

    private struct Address: Codable {
        let archive: UUID
        let purpose: String
        let asset: UUID?
        let index: Int?
    }

    private let scope: Scope
    private let scopeKey: SymmetricKey
    private let nameKey: SymmetricKey
    private let transport: any WorkspaceLargeMediaTransport

    package init(scope: Scope, key: SymmetricKey, transport: any WorkspaceLargeMediaTransport) throws {
        guard key.bitCount == 256 else { throw Issue.invalid }
        // Revalidate even if Scope was constructed by a decoder.
        _ = try Scope(accountSubject: scope.accountSubject, workspace: scope.workspace)
        let salt = try Self.encode(scope)
        self.scope = scope
        scopeKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt,
                                        info: Data("pack-large-media-v3/objects".utf8), outputByteCount: 32)
        nameKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: key, salt: salt,
                                       info: Data("pack-large-media-v3/addresses".utf8), outputByteCount: 32)
        self.transport = transport
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private static func hex<T: Sequence>(_ bytes: T) -> String where T.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func locator(_ address: Address) throws -> (id: String, aad: Data) {
        let aad = try Self.encode(address)
        let id = Self.hex(HMAC<SHA256>.authenticationCode(for: aad, using: nameKey))
        return (id, aad)
    }

    private func archiveKey(_ id: UUID) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: scopeKey, salt: Data(id.uuidString.utf8),
                               info: Data("pack-large-media-v3/archive".utf8), outputByteCount: 32)
    }

    private func read(_ address: Address, limit: Int) async throws -> Data? {
        let result = try await readAuthenticated(address, limit: limit, checkpoint: nil)
        return result?.value
    }

    private func readAuthenticated(_ address: Address, limit: Int,
                                   checkpoint: (any WorkspaceMediaRestoreCheckpoint)?) async throws
        -> (value: Data, reused: Bool)? {
        try Task.checkCancellation()
        let (id, aad) = try locator(address)
        let count = limit + Self.overhead
        let sealed: Data
        let reused = try await checkpoint?.candidate(id, count: count)
        if let reused {
            sealed = reused
        } else {
            guard let remote = try await transport.read(id, limit: count) else { return nil }
            sealed = remote
        }
        try Task.checkCancellation()
        guard (Self.overhead...(limit + Self.overhead)).contains(sealed.count),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let value = try? AES.GCM.open(box, using: archiveKey(address.archive), authenticating: aad),
              value.count <= limit else { throw Issue.invalid }
        if let checkpoint {
            guard value.count == limit else { throw Issue.invalid }
            if reused == nil { try await checkpoint.appendAuthenticated(sealed) }
        }
        return (value, reused != nil)
    }

    /// Verify what actually became durable. A retry after a lost successful
    /// write opens the existing ciphertext at the same address; it does not
    /// overwrite it or rely on reusing a nonce.
    private func commit(_ value: Data, at address: Address, requireExisting: Bool) async throws {
        if let previous = try await read(address, limit: value.count) {
            guard value == previous else { throw Issue.conflict }
            return
        }
        guard !requireExisting else { throw Issue.missing }
        try Task.checkCancellation()
        let (id, aad) = try locator(address)
        guard let sealed = try AES.GCM.seal(value, using: archiveKey(address.archive), authenticating: aad).combined
        else { throw Issue.invalid }
        try await transport.createIfAbsent(sealed, id: id)
        guard let observed = try await read(address, limit: value.count) else { throw Issue.missing }
        guard value == observed else { throw Issue.conflict }
    }

    private func chunks(_ asset: Asset) -> StrideTo<Int> {
        stride(from: 0, to: asset.length, by: Self.chunkBytes)
    }

    private func chunkAddress(for plan: Plan, asset: Asset, offset: Int) -> Address {
        Address(archive: plan.id, purpose: "chunk", asset: asset.id, index: offset / Self.chunkBytes)
    }

    private func manifestAddress(_ id: UUID) -> Address {
        Address(archive: id, purpose: "manifest", asset: nil, index: nil)
    }

    /// Determine every logical address before cloud reservation. A transport
    /// can reserve server-side IDs exactly once and bind the two sets.
    package func logicalObjectIDs(_ plan: Plan) throws -> [String] {
        try plan.validate()
        var result = [String]()
        for asset in plan.assets {
            for offset in chunks(asset) {
                result.append(try locator(chunkAddress(for: plan, asset: asset, offset: offset)).id)
            }
        }
        result.append(try locator(manifestAddress(plan.id)).id)
        return result
    }

    /// The manifest is the only commit record. Unpublished chunks left by an
    /// interruption are not a backup; the same plan can resume without more
    /// objects. Verify the original full-file digest before publication.
    package func publish(_ plan: Plan, source: any WorkspacePublishedMediaSource) async throws {
        try plan.validate()
        let manifest = try Self.encode(Manifest(version: 3, plan: plan))
        guard manifest.count <= Self.manifestBytes else { throw Issue.limit }
        let address = manifestAddress(plan.id)
        let previous = try await read(address, limit: Self.manifestBytes)
        guard previous == nil || previous == manifest else { throw Issue.conflict }
        for asset in plan.assets {
            var hash = SHA256()
            for offset in chunks(asset) {
                try Task.checkCancellation()
                let count = min(Self.chunkBytes, asset.length - offset)
                let bytes = try await source.readPublished(asset, scope: scope, offset: offset, count: count)
                guard bytes.count == count else { throw Issue.sourceChanged }
                hash.update(data: bytes)
                try await commit(bytes, at: chunkAddress(for: plan, asset: asset, offset: offset),
                                 requireExisting: previous != nil)
            }
            guard Self.hex(hash.finalize()) == asset.sha256 else { throw Issue.sourceChanged }
        }
        try await commit(manifest, at: address, requireExisting: previous != nil)
    }

    /// Decrypt and authenticate the published manifest in this exact scope;
    /// no plaintext directory is opened until a bounded manifest is proven.
    package func publishedPlan(_ id: UUID) async throws -> Plan? {
        guard let bytes = try await read(manifestAddress(id), limit: Self.manifestBytes) else { return nil }
        guard let manifest = try? JSONDecoder().decode(Manifest.self, from: bytes),
              manifest.version == 3, manifest.plan.id == id else { throw Issue.invalid }
        try manifest.plan.validate()
        return manifest.plan
    }

    /// Chunk authentication and a successful staging write are not a final
    /// file hash, fsync, account recheck or delivery receipt.
    package struct RestoreProgress: Sendable {
        package let checkedBytes: Int
        package let totalBytes: Int
        package let reused: Int
        package let downloaded: Int
    }

    /// Restore under a private caller-owned scratch parent. Never replace an
    /// existing file or live workspace. Partial stages are discarded on error;
    /// no remote objects or previously staged content are removed.
    package func restore(_ id: UUID, stagingIn root: URL, approvedPlan: Plan? = nil,
                         checkpoint: (any WorkspaceMediaRestoreCheckpoint)? = nil,
                         localReview: WorkspaceMediaStageReview? = nil,
                         progress: (@MainActor @Sendable (RestoreProgress) -> Void)? = nil) async throws -> Stage {
        guard let plan = try await publishedPlan(id) else { throw Issue.missing }
        // Check the second manifest read before consulting a retry file.
        if let approvedPlan {
            guard approvedPlan == plan else { throw Issue.invalid }
        } else if checkpoint != nil {
            throw Issue.invalid
        }
        try Task.checkCancellation()
        let fm = FileManager.default
        let attrs = try fm.attributesOfItem(atPath: root.path)
        guard root.isFileURL, attrs[.type] as? FileAttributeType == .typeDirectory,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == geteuid(),
              let permissions = attrs[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 == 0
        else { throw Issue.invalid }
        let folder = root.appendingPathComponent(".pack-media-stage-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        let total = plan.assets.reduce(0) { $0 + $1.length }
        var checked = 0, reused = 0, downloaded = 0
        var ticket: WorkspaceMediaStageReview.Ticket?
        do {
            // No plaintext writes before the attempt owns its restart marker.
            ticket = try localReview?.start(folder)
            let stage = Stage(directory: folder, plan: plan, recoveryTicket: ticket)
            for asset in plan.assets {
                guard let file = stage.file(for: asset),
                      fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw Issue.invalid }
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                var hash = SHA256()
                for offset in chunks(asset) {
                    let count = min(Self.chunkBytes, asset.length - offset)
                    let address = chunkAddress(for: plan, asset: asset, offset: offset)
                    guard let result = try await readAuthenticated(address, limit: count, checkpoint: checkpoint)
                    else { throw Issue.missing }
                    guard result.value.count == count else { throw Issue.invalid }
                    hash.update(data: result.value)
                    try handle.write(contentsOf: result.value)
                    if let progress {
                        try Task.checkCancellation()
                        checked += result.value.count
                        if result.reused { reused += 1 } else { downloaded += 1 }
                        await progress(RestoreProgress(checkedBytes: checked, totalBytes: total,
                                                       reused: reused, downloaded: downloaded))
                    }
                }
                guard Self.hex(hash.finalize()) == asset.sha256 else { throw Issue.invalid }
                try handle.synchronize()
            }
            try Task.checkCancellation()
            return stage
        } catch {
            do {
                try fm.removeItem(at: folder)
                try ticket?.retire()
            } catch {} // keep uncertain evidence if the original partial stage could not be removed
            throw error
        }
    }
}
