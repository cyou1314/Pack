import Foundation
import PackMCPHTTPS

package enum AgentMCPResourceError: Error, Equatable {
    case invalidScope
    case invalidToken
    case unauthorized
    case unavailable
    case unsupportedProtocol
    case invalidResponse
    case responseTooLarge
    case timedOut
    case incompleteEvent
    case addressNotPublic
}

/// Supports explicit text resource reads on a user-selected HTTPS MCP server.
struct AgentMCPResourceClient: Sendable {
    struct Reply: Sendable {
        let status: Int
        let sessionID: String?
        let body: Data
    }

    typealias Transport = @Sendable (URLRequest, Int?) async throws -> Reply
    typealias Resolve = @Sendable (URL) async throws -> Void
    private let transport: Transport
    private let validateAddress: Resolve
    private let deadline: Duration
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26"]
    private static let limit = 96 * 1024

    init() {
        self.init(transport: { try await Self.send($0, messageID: $1) })
    }

    init(transport: @escaping Transport, validateAddress: @escaping Resolve = { _ in },
         deadline: Duration = .seconds(30)) {
        self.transport = transport
        self.validateAddress = validateAddress
        self.deadline = deadline
    }

    private struct RPC<Value: Decodable>: Decodable {
        let jsonrpc: String
        let id: Int
        let result: Value?
    }

    private struct Initialized: Decodable {
        let protocolVersion: String
        let capabilities: Capabilities
        struct Capabilities: Decodable {
            let resources: ResourceCapability?
        }
        struct ResourceCapability: Decodable {}
    }

    private struct ReadResult: Decodable {
        let contents: [Content]
        struct Content: Decodable {
            let uri: String
            let text: String?
        }
    }

    func read(_ scope: AgentMCPResourceScope, token: String = "") async throws -> String {
        guard scope.isValid, let endpoint = scope.endpointURL else { throw AgentMCPResourceError.invalidScope }
        let access = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard access.utf8.count <= 2048, access.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw AgentMCPResourceError.invalidToken
        }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await read(scope, endpoint: endpoint, access: access)
            }
            group.addTask {
                try await Task.sleep(for: deadline)
                throw AgentMCPResourceError.timedOut
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw AgentMCPResourceError.unavailable }
            return value
        }
    }

    private func read(_ scope: AgentMCPResourceScope, endpoint: URL, access: String) async throws -> String {
        let first = try await request(endpoint, method: "initialize", id: 1, parameters: [
            "protocolVersion": Self.versions[0], "capabilities": [:],
            "clientInfo": ["name": "Pack", "version": "1"]
        ], token: access)
        let initialized: Initialized = try decode(first, id: 1)
        guard Self.versions.contains(initialized.protocolVersion), initialized.capabilities.resources != nil else {
            throw AgentMCPResourceError.unsupportedProtocol
        }
        let session = first.sessionID
        if let session {
            guard !session.isEmpty, session.utf8.count <= 256,
                  session.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw AgentMCPResourceError.invalidResponse
            }
        }
        let version = initialized.protocolVersion
        let acknowledged = try await request(endpoint, method: "notifications/initialized", id: nil,
                                             parameters: nil, token: access, version: version, session: session)
        guard acknowledged.status == 202 else { throw AgentMCPResourceError.invalidResponse }
        let read = try await request(endpoint, method: "resources/read", id: 2, parameters: ["uri": scope.resourceURI],
                                     token: access, version: version, session: session)
        let result: ReadResult = try decode(read, id: 2)
        guard (1...4).contains(result.contents.count),
              result.contents.allSatisfy({ $0.uri == scope.resourceURI && $0.text?.isEmpty == false }) else {
            throw AgentMCPResourceError.invalidResponse
        }
        let text = result.contents.compactMap(\.text).joined(separator: "\n\n")
        let clipped = String(decoding: text.utf8.prefix(1600), as: UTF8.self)
        let display = clipped.replacingOccurrences(of: "【技能：", with: "［技能：")
        return "MCP \(scope.endpoint)\n资源 \(scope.resourceURI)\n\n\(display)"
            + (text.utf8.count > 1600 ? "\n（预览截取前 1600 字节）" : "")
    }

    private func request(_ endpoint: URL, method: String, id: Int?, parameters: [String: Any]?,
                         token: String, version: String? = nil, session: String? = nil) async throws -> Reply {
        try await validateAddress(endpoint)
        try Task.checkCancellation()
        var message: [String: Any] = ["jsonrpc": "2.0", "method": method]
        if let id { message["id"] = id }
        if let parameters { message["params"] = parameters }
        var request = URLRequest(url: endpoint, timeoutInterval: 12)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        let result = try await transport(request, id)
        if result.status == 401 || result.status == 403 { throw AgentMCPResourceError.unauthorized }
        guard (200..<300).contains(result.status) else { throw AgentMCPResourceError.unavailable }
        guard result.body.count <= Self.limit else { throw AgentMCPResourceError.responseTooLarge }
        if let returned = result.sessionID, let session, returned != session {
            throw AgentMCPResourceError.invalidResponse
        }
        return result
    }

    private func decode<T: Decodable>(_ reply: Reply, id: Int) throws -> T {
        guard reply.status == 200, let rpc = try? JSONDecoder().decode(RPC<T>.self, from: reply.body),
              rpc.jsonrpc == "2.0", rpc.id == id, let result = rpc.result else {
            throw AgentMCPResourceError.invalidResponse
        }
        return result
    }

    // The fixture can supply a private CA and address only through an internal
    // test seam. User settings cannot set transport options or trust overrides.
    struct TLSFixture: Sendable {
        let resolve: String
        let caPath: String
        let allowedAddress: [UInt8]
    }

    static func send(_ request: URLRequest, messageID: Int?, fixture: TLSFixture? = nil) async throws -> Reply {
        guard let url = request.url, url.scheme == "https", request.httpMethod == "POST",
              let body = request.httpBody, !body.isEmpty else { throw AgentMCPResourceError.invalidScope }
        let state = HTTPSResponse(messageID: messageID, fixtureAddress: fixture?.allowedAddress)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    if state.isCancelled { continuation.resume(throwing: CancellationError()); return }
                    let context = Unmanaged.passUnretained(state).toOpaque()
                    let code = body.withUnsafeBytes { bytes in
                        pack_mcp_https_post(
                            url.absoluteString, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count,
                            request.value(forHTTPHeaderField: "Authorization") ?? "",
                            request.value(forHTTPHeaderField: "MCP-Protocol-Version") ?? "",
                            request.value(forHTTPHeaderField: "Mcp-Session-Id") ?? "",
                            fixture?.resolve ?? "", fixture?.caPath ?? "", context,
                            { context, address, count in
                                guard let context, let address else { return 0 }
                                let state = Unmanaged<HTTPSResponse>.fromOpaque(context).takeUnretainedValue()
                                let bytes = Array(UnsafeBufferPointer(start: address, count: count))
                                return state.accepts(bytes) ? 1 : 0
                            }, { context, buffer, count, headers in
                                guard let context, let buffer else { return 0 }
                                let state = Unmanaged<HTTPSResponse>.fromOpaque(context).takeUnretainedValue()
                                let bytes = UnsafeBufferPointer(start: buffer, count: count)
                                return state.consume(bytes, headers: headers != 0) ? 1 : 0
                            }, { context in
                                guard let context else { return 1 }
                                let state = Unmanaged<HTTPSResponse>.fromOpaque(context).takeUnretainedValue()
                                return state.isCancelled ? 1 : 0
                            })
                    }
                    continuation.resume(with: Result { try state.result(Int(code)) })
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    /// Transfer callbacks and result collection run serially on one worker.
    /// Only cancellation may arrive concurrently.
    private final class HTTPSResponse: @unchecked Sendable {
        let messageID: Int?
        let fixtureAddress: [UInt8]?
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }

        private var headerBytes = 0
        private var bodyBytes = 0
        private var status: Int?
        private var sessionID: String?
        private var mime: String?
        private var headersClosed = false
        private var data = Data()
        private var events = EventFrames()
        private var done: Result<Reply, Error>?

        init(messageID: Int?, fixtureAddress: [UInt8]?) {
            self.messageID = messageID
            self.fixtureAddress = fixtureAddress
        }

        func accepts(_ bytes: [UInt8]) -> Bool {
            if let fixtureAddress { return bytes == fixtureAddress }
            return AgentMCPPublicAddress.isPublic(bytes)
        }

        func consume(_ bytes: UnsafeBufferPointer<UInt8>, headers: Bool) -> Bool {
            guard !isCancelled, done == nil else { return false }
            if headers { return consumeHeader(bytes) }
            guard headersClosed else { return fail(.invalidResponse) }
            bodyBytes += bytes.count
            guard bodyBytes <= AgentMCPResourceClient.limit else { return fail(.responseTooLarge) }
            if mime == "text/event-stream", let messageID {
                for byte in bytes {
                    if let frame = events.append(byte), let matched = matchingEvent(frame, id: messageID) {
                        done = .success(.init(status: 200, sessionID: sessionID, body: matched))
                        return false
                    }
                }
            } else {
                data.append(contentsOf: bytes)
            }
            return true
        }

        private func consumeHeader(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            headerBytes += bytes.count
            guard headerBytes <= 16 * 1024 else { return fail(.responseTooLarge) }
            if headersClosed { return true } // Ignore trailers; they cannot change the origin or session.
            let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
            if line.hasPrefix("HTTP/") {
                guard status == nil, let code = line.split(separator: " ").dropFirst().first.flatMap({ Int($0) }),
                      (100...599).contains(code) else { return fail(.invalidResponse) }
                status = code
            } else if line.isEmpty {
                guard let status else { return fail(.invalidResponse) }
                if (100..<200).contains(status) {
                    guard status != 101 else { return fail(.invalidResponse) }
                    self.status = nil
                    mime = nil
                    sessionID = nil
                    return true
                }
                headersClosed = true
                // Do not consume irrelevant response bodies or follow redirects.
                if status != 200 || messageID == nil {
                    done = .success(.init(status: status, sessionID: sessionID, body: Data()))
                    return false
                }
                guard mime == "application/json" || mime == "text/event-stream" else {
                    return fail(.invalidResponse)
                }
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if name == "mcp-session-id" {
                    guard sessionID == nil else { return fail(.invalidResponse) }
                    sessionID = value
                } else if name == "content-type" {
                    guard mime == nil else { return fail(.invalidResponse) }
                    mime = value.split(separator: ";", omittingEmptySubsequences: false).first?
                        .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                }
            }
            return true
        }

        private func fail(_ error: AgentMCPResourceError) -> Bool {
            done = .failure(error)
            return false
        }

        func result(_ code: Int) throws -> Reply {
            if isCancelled { throw CancellationError() }
            if let done { return try done.get() }
            switch code {
            case Int(PACK_MCP_HTTPS_ADDRESS_DENIED): throw AgentMCPResourceError.addressNotPublic
            case Int(PACK_MCP_HTTPS_TIMEOUT): throw AgentMCPResourceError.timedOut
            case Int(PACK_MCP_HTTPS_OK):
                guard headersClosed, let status else { throw AgentMCPResourceError.invalidResponse }
                if mime == "text/event-stream" {
                    throw events.hasPendingFrame ? AgentMCPResourceError.incompleteEvent : .invalidResponse
                }
                return .init(status: status, sessionID: sessionID, body: data)
            default: throw AgentMCPResourceError.unavailable
            }
        }
    }

    /// SSE recognizes CR, LF and CRLF. EOF alone never dispatches a frame.
    struct EventFrames {
        private var frame = Data()
        private var lastWasCR = false

        var hasPendingFrame: Bool { !frame.isEmpty }

        mutating func append(_ byte: UInt8) -> Data? {
            if lastWasCR && byte == 10 {
                lastWasCR = false
                return nil
            }
            lastWasCR = byte == 13
            frame.append(lastWasCR ? 10 : byte)
            guard frame.suffix(2).elementsEqual([10, 10]) else { return nil }
            let completed = frame
            frame.removeAll(keepingCapacity: true)
            return completed
        }
    }

    static func matchingEvent(_ data: Data, id: Int) -> Data? {
        var text = String(decoding: data, as: UTF8.self)
        if text.first == "\u{feff}" { text.removeFirst() }
        let lines = text.split(separator: "\n")
        let payload = lines.compactMap { line -> Substring? in
            guard line.hasPrefix("data:") else { return nil }
            let value = line.dropFirst(5)
            return value.first == " " ? value.dropFirst() : value
        }.joined(separator: "\n")
        let bytes = Data(payload.utf8)
        guard let message = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              message["id"] as? Int == id,
              message["result"] != nil || message["error"] != nil else { return nil }
        return bytes
    }
}
