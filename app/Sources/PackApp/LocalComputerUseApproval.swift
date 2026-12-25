import Foundation
import Darwin
import CoreFoundation

private let localComputerUseApprovalProtocol = "pack.computer-use.local-owner-approval.v1"
private let localComputerUseMaxActionBytes = 16 * 1024
private let localComputerUseMaxRequestBytes = 24 * 1024
private let localComputerUseMaxApprovalMilliseconds: Int64 = 5 * 60 * 1000

struct LocalComputerUseApprovalPreview: Identifiable {
    let requestID: String
    let runID: String
    let profileID: String
    let policyRevision: String
    let targetIdentity: String
    let windowID: String
    let actionHash: String
    let expiresAt: Int64
    let actionJSON: String

    var id: String { requestID }
    var isExpired: Bool { Int64(Date().timeIntervalSince1970 * 1000) >= expiresAt }

    fileprivate var responseBinding: [String: Any] {
        ["protocol": localComputerUseApprovalProtocol,
         "type": "approval_decision",
         "requestId": requestID,
         "actionHash": actionHash]
    }

    fileprivate static func decode(_ data: Data) -> LocalComputerUseApprovalPreview? {
        guard data.count <= localComputerUseMaxRequestBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              hasExactKeys(root, ["protocol", "type", "requestId", "binding", "target", "action"]),
              root["protocol"] as? String == localComputerUseApprovalProtocol,
              root["type"] as? String == "approval_request",
              let requestID = safeIdentifier(root["requestId"]),
              let binding = root["binding"] as? [String: Any],
              hasExactKeys(binding, ["runId", "profileId", "policyRevision", "targetIdentity", "windowId", "actionHash", "expiresAt"]),
              let target = root["target"] as? [String: Any],
              hasExactKeys(target, ["identity", "windowId"]),
              let runID = safeIdentifier(binding["runId"]),
              let profileID = safeIdentifier(binding["profileId"]),
              let policyRevision = safeIdentifier(binding["policyRevision"]),
              let targetIdentity = safeIdentifier(binding["targetIdentity"]),
              let windowID = safeIdentifier(binding["windowId"]),
              targetIdentity == safeIdentifier(target["identity"]),
              windowID == safeIdentifier(target["windowId"]),
              let actionHash = binding["actionHash"] as? String,
              actionHash.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let expiresAt = safeInteger(binding["expiresAt"]),
              let action = root["action"] as? [String: Any],
              let kind = safeIdentifier(action["kind"]),
              !kind.isEmpty,
              let actionData = try? JSONSerialization.data(withJSONObject: action, options: [.sortedKeys, .fragmentsAllowed]),
              actionData.count <= localComputerUseMaxActionBytes,
              let prettyAction = try? JSONSerialization.data(withJSONObject: action, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
              let actionJSON = String(data: prettyAction, encoding: .utf8) else {
            return nil
        }
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard expiresAt > now, expiresAt - now <= localComputerUseMaxApprovalMilliseconds else { return nil }
        return LocalComputerUseApprovalPreview(requestID: requestID, runID: runID,
                                               profileID: profileID, policyRevision: policyRevision,
                                               targetIdentity: targetIdentity, windowID: windowID,
                                               actionHash: actionHash, expiresAt: expiresAt,
                                               actionJSON: actionJSON)
    }
}

private func hasExactKeys(_ value: [String: Any], _ keys: [String]) -> Bool {
    Set(value.keys) == Set(keys)
}

private func safeIdentifier(_ value: Any?) -> String? {
    guard let string = value as? String, !string.isEmpty, string.count <= 256,
          string == string.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
    return string
}

private func safeInteger(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber,
          CFGetTypeID(number) != CFBooleanGetTypeID(),
          number.doubleValue.isFinite,
          number.doubleValue.rounded(.towardZero) == number.doubleValue,
          abs(number.doubleValue) <= 9_007_199_254_740_991 else { return nil }
    return number.int64Value
}

private enum LocalComputerUseApprovalServerError: Error {
    case unsafeDirectory
    case pathTooLong
    case socketUnavailable
    case alreadyRunning
}

/// Same-user, local-only request/response bridge from the Node authorization
/// gate to the Pack owner's native review sheet. This service never calls Hub.
final class LocalComputerUseApprovalServer {
    typealias ApprovalHandler = (LocalComputerUseApprovalPreview, @escaping (Bool) -> Void) -> Void

    private struct Pending {
        let preview: LocalComputerUseApprovalPreview
        let clientFD: Int32
    }

    private let queue = DispatchQueue(label: "com.cyou.pack.computer-use-owner-approval")
    private let lock = NSLock()
    private let onApproval: ApprovalHandler
    private let onFinished: (String) -> Void
    private var listenerFD: Int32 = -1
    private var source: DispatchSourceRead?
    private var socketPath: String?
    private var pending: Pending?

    init(onApproval: @escaping ApprovalHandler, onFinished: @escaping (String) -> Void) {
        self.onApproval = onApproval
        self.onFinished = onFinished
    }

    func start() throws {
        guard listenerFD < 0 else { return }
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".pack", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var directoryInfo = stat()
        guard lstat(directory.path, &directoryInfo) == 0,
              (directoryInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              directoryInfo.st_uid == getuid(),
              (directoryInfo.st_mode & mode_t(0o022)) == 0 else {
            throw LocalComputerUseApprovalServerError.unsafeDirectory
        }
        let path = directory.appendingPathComponent("computer-use-owner.sock").path
        guard path.utf8.count < MemoryLayout<sockaddr_un>.size - MemoryLayout<sa_family_t>.size else {
            throw LocalComputerUseApprovalServerError.pathTooLong
        }
        try removeStaleSocketIfSafe(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw LocalComputerUseApprovalServerError.socketUnavailable }
        var flags = fcntl(fd, F_GETFD)
        if flags >= 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        var address = makeAddress(path)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0, chmod(path, mode_t(0o600)) == 0, listen(fd, 8) == 0 else {
            _ = close(fd)
            _ = unlink(path)
            throw LocalComputerUseApprovalServerError.socketUnavailable
        }
        flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        listenerFD = fd
        socketPath = path
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        readSource.setEventHandler { [weak self] in self?.acceptAvailableClients() }
        readSource.setCancelHandler { _ = close(fd) }
        source = readSource
        readSource.resume()
    }

    func respond(requestID: String, approved: Bool) {
        lock.lock()
        guard let current = pending, current.preview.requestID == requestID else {
            lock.unlock()
            return
        }
        pending = nil
        lock.unlock()

        let stillCurrent = Int64(Date().timeIntervalSince1970 * 1000) < current.preview.expiresAt
        let response = current.preview.responseBinding.merging(["approved": approved && stillCurrent]) { _, new in new }
        if let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) {
            writeLine(data, to: current.clientFD)
        }
        _ = shutdown(current.clientFD, SHUT_RDWR)
        _ = close(current.clientFD)
        DispatchQueue.main.async { [onFinished = self.onFinished] in onFinished(requestID) }
    }

    func stop() {
        source?.cancel()
        source = nil
        listenerFD = -1
        if let path = socketPath { _ = unlink(path) }
        socketPath = nil
        lock.lock()
        let current = pending
        pending = nil
        lock.unlock()
        if let current {
            _ = shutdown(current.clientFD, SHUT_RDWR)
            _ = close(current.clientFD)
            DispatchQueue.main.async { [onFinished = self.onFinished] in onFinished(current.preview.requestID) }
        }
    }

    deinit { stop() }

    private func acceptAvailableClients() {
        guard listenerFD >= 0 else { return }
        while true {
            let client = accept(listenerFD, nil, nil)
            if client < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
                return
            }
            var noPipe: Int32 = 1
            _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.readApprovalRequest(from: client)
            }
        }
    }

    private func readApprovalRequest(from client: Int32) {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var bytes = Data()
        var chunk = [UInt8](repeating: 0, count: 2048)
        var requestData: Data?
        while bytes.count <= localComputerUseMaxRequestBytes {
            let count = chunk.withUnsafeMutableBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return -1 }
                return recv(client, base, rawBuffer.count, 0)
            }
            if count <= 0 { break }
            if let newline = chunk[..<count].firstIndex(of: 0x0A) {
                bytes.append(contentsOf: chunk[..<newline])
                requestData = bytes
                break
            }
            bytes.append(contentsOf: chunk[..<count])
        }
        guard let requestData, let preview = LocalComputerUseApprovalPreview.decode(requestData) else {
            _ = shutdown(client, SHUT_RDWR)
            _ = close(client)
            return
        }

        lock.lock()
        guard pending == nil else {
            lock.unlock()
            sendDecision(preview, approved: false, to: client)
            return
        }
        pending = Pending(preview: preview, clientFD: client)
        lock.unlock()

        let delay = max(0, Double(preview.expiresAt - Int64(Date().timeIntervalSince1970 * 1000)) / 1000.0)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.respond(requestID: preview.requestID, approved: false)
        }
        let reply: (Bool) -> Void = { [weak self] approved in
            self?.respond(requestID: preview.requestID, approved: approved)
        }
        DispatchQueue.main.async { [onApproval = self.onApproval] in onApproval(preview, reply) }
    }

    private func sendDecision(_ preview: LocalComputerUseApprovalPreview, approved: Bool, to fd: Int32) {
        let response = preview.responseBinding.merging(["approved": approved]) { _, new in new }
        if let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) {
            writeLine(data, to: fd)
        }
        _ = shutdown(fd, SHUT_RDWR)
        _ = close(fd)
    }

    private func writeLine(_ data: Data, to fd: Int32) {
        var bytes = Array(data)
        bytes.append(0x0A)
        bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = send(fd, base.advanced(by: offset), bytes.count - offset, 0)
                if count <= 0 { return }
                offset += count
            }
        }
    }

    private func removeStaleSocketIfSafe(_ path: String) throws {
        var existing = stat()
        guard lstat(path, &existing) == 0 else {
            if errno == ENOENT { return }
            throw LocalComputerUseApprovalServerError.socketUnavailable
        }
        guard (existing.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK), existing.st_uid == getuid() else {
            throw LocalComputerUseApprovalServerError.unsafeDirectory
        }
        let probe = socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw LocalComputerUseApprovalServerError.socketUnavailable }
        var address = makeAddress(path)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let connectError = errno
        _ = close(probe)
        if result == 0 { throw LocalComputerUseApprovalServerError.alreadyRunning }
        guard connectError == ECONNREFUSED else { throw LocalComputerUseApprovalServerError.socketUnavailable }
        var current = stat()
        guard lstat(path, &current) == 0, current.st_ino == existing.st_ino,
              current.st_uid == getuid(), (current.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK),
              unlink(path) == 0 else { throw LocalComputerUseApprovalServerError.socketUnavailable }
    }

    private func makeAddress(_ path: String) -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: address.sun_path)) { destination in
                for (index, byte) in pathBytes.enumerated() { destination[index] = CChar(bitPattern: byte) }
                destination[pathBytes.count] = 0
            }
        }
        return address
    }
}
