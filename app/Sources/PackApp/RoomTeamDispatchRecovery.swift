import Foundation
import Darwin
import PackCore

/// A stop marker, not a job. No task title, prompt, token, endpoint or API
/// selection goes on disk. One marker fences the whole local trial.
struct RoomTeamPendingDispatch: Codable, Equatable {
    let version: Int
    let operationID: UUID
    let scope: Scope
    let stage: Stage

    enum Stage: String, Codable { case prepared, possiblySent }

    struct Scope: Codable, Equatable {
        let hubID: String
        let actorID: Int
        let roomID: Int

        var valid: Bool {
            actorID > 0 && roomID > 0 && hubID.utf8.count == 32
                && hubID.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    var operationKey: String {
        operationID.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    var valid: Bool { version == 1 && scope.valid }

    func pin(_ arguments: [String: Any]) -> [String: Any] {
        var pinned = arguments
        pinned["expected_hub_id"] = scope.hubID
        pinned["expected_actor_id"] = scope.actorID
        return pinned
    }

    func dispatchArguments(_ arguments: [String: Any]) throws -> [String: Any] {
        guard stage == .possiblySent, arguments["operation_id"] as? String == operationKey,
              optIntVal(arguments["room_id"]) == scope.roomID else { throw RoomTeamDispatchRecovery.Problem.stale }
        return pin(arguments)
    }
}

/// Local proof of an already confirmed original batch, never permission to
/// dispatch again. No replies, credentials, operator names or prompts.
struct RoomTeamBatchProof: Codable, Equatable {
    let operationID: UUID
    let scope: RoomTeamPendingDispatch.Scope
    let taskIDs: [Int]

    var operationKey: String {
        operationID.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    var valid: Bool {
        scope.valid && (1...6).contains(taskIDs.count)
            && taskIDs.allSatisfy { $0 > 0 } && taskIDs.count == Set(taskIDs).count
    }
}

struct RoomTeamDispatchRecovery {
    enum Problem: Error { case unavailable, stale, unresolved }

    let session: PackTrialLaunch.Session
    private let file = ".room-team-pending-v1"
    private let proofFile = ".room-team-batch-proofs-v1"
    private static let maxProofs = 64
    private var folder: URL { session.workspace.appendingPathComponent("Agents", isDirectory: true) }

    private func privateDirectory(_ url: URL) throws {
        var attrs = stat()
        guard lstat(url.path, &attrs) == 0, attrs.st_uid == geteuid(),
              attrs.st_mode & 0o170000 == 0o040000, attrs.st_mode & 0o077 == 0 else {
            throw Problem.unavailable
        }
    }

    private func locked<T>(create: Bool, _ action: (Int32) throws -> T) throws -> T {
        try privateDirectory(session.workspace)
        let fm = FileManager.default
        if create && !fm.fileExists(atPath: folder.path) {
            do {
                try fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])
            } catch {
                // Another surface may have created Agents at the same time.
                try privateDirectory(folder)
            }
        }
        try privateDirectory(folder)
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Problem.unavailable }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem.unavailable }
        defer { flock(fd, LOCK_UN) }
        return try action(fd)
    }

    private func bytes(_ dir: Int32, name: String, limit: Int) throws -> Data? {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw Problem.unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var attrs = stat()
        guard fstat(fd, &attrs) == 0, attrs.st_uid == geteuid(), attrs.st_nlink == 1,
              attrs.st_mode & 0o170000 == 0o100000, attrs.st_mode & 0o077 == 0,
              attrs.st_size > 0, attrs.st_size <= limit,
              let bytes = try handle.read(upToCount: limit + 1), bytes.count == attrs.st_size else {
            throw Problem.unavailable
        }
        return bytes
    }

    private func read(_ dir: Int32) throws -> RoomTeamPendingDispatch? {
        guard let data = try bytes(dir, name: file, limit: 1024) else { return nil }
        let pending = try JSONDecoder().decode(RoomTeamPendingDispatch.self, from: data)
        guard pending.valid else { throw Problem.unavailable }
        return pending
    }

    private func readProofs(_ dir: Int32) throws -> [RoomTeamBatchProof] {
        guard let data = try bytes(dir, name: proofFile, limit: 32_768) else { return [] }
        let proofs = try JSONDecoder().decode([RoomTeamBatchProof].self, from: data)
        guard proofs.count <= Self.maxProofs, proofs.allSatisfy(\.valid) else { throw Problem.unavailable }
        return proofs
    }

    func pending() throws -> RoomTeamPendingDispatch? {
        try privateDirectory(session.workspace)
        var attrs = stat()
        if lstat(folder.path, &attrs) != 0 && errno == ENOENT { return nil }
        return try locked(create: false) { try read($0) }
    }

    private func write(_ pending: RoomTeamPendingDispatch, dir: Int32) throws {
        guard pending.valid else { throw Problem.unavailable }
        try overwrite(JSONEncoder().encode(pending), dir: dir, name: file)
    }

    private func overwrite(_ bytes: Data, dir: Int32, name: String) throws {
        let scratch = ".room-team-hold-" + UUID().uuidString
        let fd = openat(dir, scratch, O_WRONLY | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw Problem.unavailable }
        defer { unlinkat(dir, scratch, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        try handle.close()
        guard renameat(dir, scratch, dir, name) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
    }

    func hold(_ pending: RoomTeamPendingDispatch) throws {
        guard pending.stage == .prepared else { throw Problem.stale }
        try locked(create: true) { dir in
            guard try read(dir) == nil else { throw Problem.unresolved }
            try write(pending, dir: dir)
        }
    }

    /// Mark before starting any transport. A crash after this point is
    /// intentionally uncertain, even if the transport had not started yet.
    func markAttempt(_ pending: RoomTeamPendingDispatch) throws -> RoomTeamPendingDispatch {
        guard pending.stage == .prepared else { throw Problem.stale }
        return try locked(create: false) { dir in
            guard try read(dir) == pending else { throw Problem.stale }
            let next = RoomTeamPendingDispatch(version: 1, operationID: pending.operationID,
                                               scope: pending.scope, stage: .possiblySent)
            try write(next, dir: dir)
            return next
        }
    }

    func cancelPrepared(_ pending: RoomTeamPendingDispatch) throws {
        guard pending.stage == .prepared else { throw Problem.unresolved }
        // The same lock also guards markAttempt: a racing sender cannot use
        // a prepared marker erased here, and cannot be erased after marking.
        try clear(pending)
    }

    /// Called only after a validated receipt, or upon explicit acknowledgment
    /// of the same original recorded batch. May not erase a newer marker.
    func clear(_ expected: RoomTeamPendingDispatch) throws {
        try locked(create: false) { dir in
            guard try read(dir) == expected else { throw Problem.stale }
            guard unlinkat(dir, file, 0) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
        }
    }

    func proof(roomID: Int, taskID: Int) throws -> RoomTeamBatchProof? {
        try privateDirectory(session.workspace)
        var attrs = stat()
        if lstat(folder.path, &attrs) != 0 && errno == ENOENT { return nil }
        return try locked(create: false) { dir in
            let matches = try readProofs(dir).filter { $0.scope.roomID == roomID && $0.taskIDs.contains(taskID) }
            return matches.count == 1 ? matches[0] : nil
        }
    }

    /// The caller has verified a positive, scope-pinned Hub receipt. Publish
    /// its note before removing the stop marker, under the same local lock.
    func finish(_ expected: RoomTeamPendingDispatch, taskIDs: [Int]) throws {
        guard expected.stage == .possiblySent else { throw Problem.stale }
        let proof = RoomTeamBatchProof(operationID: expected.operationID, scope: expected.scope, taskIDs: taskIDs)
        guard proof.valid else { throw Problem.unavailable }
        try locked(create: false) { dir in
            guard try read(dir) == expected else { throw Problem.stale }
            var known = try readProofs(dir)
            let matches = known.filter { $0.scope == proof.scope && $0.operationID == proof.operationID }
            guard matches.isEmpty || matches == [proof] else { throw Problem.stale }
            if matches.isEmpty {
                known.append(proof)
                let data = try JSONEncoder().encode(Array(known.suffix(Self.maxProofs)))
                try overwrite(data, dir: dir, name: proofFile)
            }
            guard unlinkat(dir, file, 0) == 0, fsync(dir) == 0 else { throw Problem.unavailable }
        }
    }

    /// Version-specific tool name is the compatibility fence. Older Hubs
    /// cannot apply this request to their legacy permissive schema.
    static func dispatch(client: HubClient, pending: RoomTeamPendingDispatch,
                         arguments: [String: Any]) async throws -> [String: Any] {
        let scoped = try pending.dispatchArguments(arguments)
        let receipt = try await client.roomWorkerCall("room_team_launch_v1", scoped)
        guard optIntVal(receipt["version"]) == 1,
              (receipt["hub_id"] as? String) == pending.scope.hubID,
              optIntVal(receipt["actor_id"]) == pending.scope.actorID,
              optIntVal(receipt["room_id"]) == pending.scope.roomID,
              (receipt["operation_id"] as? String) == pending.operationKey else { throw Problem.stale }
        return receipt
    }

    struct Observation {
        let pending: RoomTeamPendingDispatch
        let taskIDs: [Int] // empty is inconclusive, not proof of no dispatch
    }

    static func lookup(client: HubClient, roomID: Int, operationID: UUID,
                       pin: RoomTeamPendingDispatch? = nil) async throws -> Observation {
        let key = operationID.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        if let pin {
            guard pin.valid, pin.operationID == operationID, pin.scope.roomID == roomID else {
                throw Problem.stale
            }
        }
        let args: [String: Any] = ["room_id": roomID, "operation_id": key]
        let response = try await client.roomWorkerCall("room_team_launch_status", pin?.pin(args) ?? args)
        guard optIntVal(response["version"]) == 1, optIntVal(response["room_id"]) == roomID,
              (response["operation_id"] as? String) == key, let hubID = response["hub_id"] as? String,
              let actorID = optIntVal(response["actor_id"]), let ids = response["task_ids"] as? [Int],
              ids.count <= 6, ids.allSatisfy({ $0 > 0 }), ids.count == Set(ids).count,
              (response["observed"] as? String) == (ids.isEmpty ? "not_found" : "recorded") else {
            throw Problem.unavailable
        }
        let marker = RoomTeamPendingDispatch(version: 1, operationID: operationID,
                        scope: .init(hubID: hubID, actorID: actorID, roomID: roomID), stage: pin?.stage ?? .prepared)
        guard marker.valid, pin.map({ $0 == marker }) ?? true else { throw Problem.stale }
        return Observation(pending: marker, taskIDs: ids)
    }

    func reserve(client: HubClient, roomID: Int, operationID: UUID,
                 stillCurrent: @MainActor () -> Bool) async throws -> RoomTeamPendingDispatch {
        guard try pending() == nil else { throw Problem.unresolved }
        let check = try await Self.lookup(client: client, roomID: roomID, operationID: operationID)
        guard check.taskIDs.isEmpty, await stillCurrent() else { throw Problem.stale }
        try hold(check.pending)
        return check.pending
    }
}
