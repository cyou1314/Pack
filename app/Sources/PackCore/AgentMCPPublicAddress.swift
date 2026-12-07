import Darwin
import Foundation

/// A preflight check for public-only MCP endpoints. TLS and the fixed origin
/// remain enforced by URLSession, which performs its own connection lookup.
enum AgentMCPPublicAddress {
    static func validate(_ url: URL) async throws {
        guard let host = url.host else { throw AgentMCPResourceError.invalidScope }
        let lookup = Lookup()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard lookup.install(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                DispatchQueue.global(qos: .utility).async {
                    lookup.complete(Result { try checkResolvedAddresses(host) })
                }
            }
        } onCancel: {
            lookup.cancel()
        }
    }

    private static func checkResolvedAddresses(_ host: String) throws {
        var start: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, nil, &start) == 0, let start else {
            throw AgentMCPResourceError.unavailable
        }
        defer { freeaddrinfo(start) }
        var next: UnsafeMutablePointer<addrinfo>? = start
        var foundIP = false
        while let item = next {
            let address = item.pointee
            next = address.ai_next
            guard let socket = address.ai_addr else { continue }
            switch address.ai_family {
            case AF_INET:
                guard Int(address.ai_addrlen) >= MemoryLayout<sockaddr_in>.size else {
                    throw AgentMCPResourceError.addressNotPublic
                }
                let value = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                guard isPublic(withUnsafeBytes(of: value) { Array($0) }) else {
                    throw AgentMCPResourceError.addressNotPublic
                }
            case AF_INET6:
                guard Int(address.ai_addrlen) >= MemoryLayout<sockaddr_in6>.size else {
                    throw AgentMCPResourceError.addressNotPublic
                }
                let value = socket.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                guard isPublic(withUnsafeBytes(of: value) { Array($0) }) else {
                    throw AgentMCPResourceError.addressNotPublic
                }
            default:
                continue
            }
            foundIP = true
        }
        guard foundIP else { throw AgentMCPResourceError.addressNotPublic }
    }

    static func isPublic(_ bytes: [UInt8]) -> Bool {
        if bytes.count == 4 {
            let (a, b, c) = (bytes[0], bytes[1], bytes[2])
            switch a {
            case 0, 10, 127, 224...255: return false
            case 100: return !(64...127).contains(b)
            case 169: return b != 254
            case 172: return !(16...31).contains(b)
            case 192: return b != 168 && !(b == 0 && (c == 0 || c == 2)) && !(b == 88 && c == 99)
            case 198: return b != 18 && b != 19 && !(b == 51 && c == 100)
            case 203: return !(b == 0 && c == 113)
            default: return true
            }
        }
        guard bytes.count == 16 else { return false }
        let ipv4Mapped: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff]
        let nat64: [UInt8] = [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]
        if bytes.starts(with: ipv4Mapped) || bytes.starts(with: nat64) {
            return isPublic(Array(bytes.suffix(4)))
        }
        guard (bytes[0] & 0xe0) == 0x20 else { return false }
        if bytes.starts(with: [0x20, 0x02]) || bytes.starts(with: [0x20, 0x01, 0x0d, 0xb8]) { return false }
        if bytes.starts(with: [0x20, 0x01]) && bytes[2] < 2 { return false }
        return !(bytes[0] == 0x3f && bytes[1] == 0xff && bytes[2] < 16)
    }

    private final class Lookup: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var cancelled = false

        func install(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            lock.withLock {
                guard !cancelled else { return false }
                self.continuation = continuation
                return true
            }
        }

        func complete(_ result: Result<Void, Error>) {
            let waiting = lock.withLock {
                let waiting = continuation
                continuation = nil
                return waiting
            }
            waiting?.resume(with: result)
        }

        func cancel() {
            let waiting = lock.withLock {
                cancelled = true
                let waiting = continuation
                continuation = nil
                return waiting
            }
            waiting?.resume(throwing: CancellationError())
        }
    }
}
