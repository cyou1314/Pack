import CryptoKit
import Foundation
import Security

// No live App call site. The XCTest operator supplies a fresh CA and all
// expected identities independently of the response. There is no URL input.
extension SharedHubReadiness {
    static func checkLoopbackFixture(provisioning: Provisioning?, rootDER: Data, context: UUID,
                                     currentContext: () -> UUID?) async -> Result {
        await check(provisioning: provisioning, context: context, currentContext: currentContext) { request in
            guard let config = provisioning, !rootDER.isEmpty, rootDER.count <= 8192,
                  request.url.absoluteString == "https://127.0.0.1:\(config.port)/fixture/readiness/v1"
            else { throw URLError(.badURL) }
            let peer = FixturePeer(root: rootDER, pin: config.tlsFingerprint, port: config.port)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.urlCredentialStorage = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.connectionProxyDictionary = [:]
            configuration.waitsForConnectivity = false
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
            // Resource timeout also covers a peer that never completes the body.
            // The verifier independently applies its five-second monotonic deadline.
            configuration.timeoutIntervalForRequest = 3
            configuration.timeoutIntervalForResource = 3
            let session = URLSession(configuration: configuration, delegate: peer, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            var post = URLRequest(url: request.url)
            post.httpMethod = "POST"
            post.setValue("application/json", forHTTPHeaderField: "Content-Type")
            post.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            post.httpBody = try JSONEncoder().encode(["nonce": request.nonce])
            try Task.checkCancellation()
            let (stream, received) = try await session.bytes(for: post)
            guard let fingerprint = peer.verified,
                  let reply = received as? HTTPURLResponse, reply.url == request.url,
                  reply.statusCode == 200, reply.mimeType == "application/json",
                  reply.value(forHTTPHeaderField: "Content-Encoding") == nil,
                  reply.value(forHTTPHeaderField: "Transfer-Encoding") == nil,
                  (1...512).contains(reply.expectedContentLength)
            else { throw URLError(.badServerResponse) }
            var body = Data()
            for try await byte in stream {
                try Task.checkCancellation()
                guard body.count < 512 else { throw URLError(.dataLengthExceedsMaximum) }
                body.append(byte)
            }
            // The fixture emits exactly one compact base64 signature. Reject
            // duplicate keys, extra fields and any attempt to return capabilities.
            guard body.count == reply.expectedContentLength,
                  let object = try JSONSerialization.jsonObject(with: body) as? [String: String],
                  let signature = object["signature"],
                  body == Data("{\"signature\":\"\(signature)\"}".utf8)
            else { throw URLError(.cannotParseResponse) }
            return Answer(verifiedTLSFingerprint: fingerprint, body: body)
        }
    }
}

// Per-probe trust only. Never install a root or write a credential to Keychain.
// The only shared mutable state is the verified leaf, guarded by lock.
private final class FixturePeer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let root: Data
    private let pin: Data
    private let port: UInt16
    private let lock = NSLock()
    private var fingerprint: Data?

    init(root: Data, pin: Data, port: UInt16) {
        self.root = root
        self.pin = pin
        self.port = port
    }

    var verified: Data? { lock.withLock { fingerprint } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard challenge.previousFailureCount == 0, space.host == "127.0.0.1", space.port == Int(port),
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust, let anchor = SecCertificateCreateWithData(nil, root as CFData),
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, "127.0.0.1" as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], chain.count == 2,
              SecCertificateCopyData(chain[1]) as Data == root
        else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        let actual = Data(SHA256.hash(data: SecCertificateCopyData(chain[0]) as Data))
        guard actual == pin else { completionHandler(.cancelAuthenticationChallenge, nil); return }
        lock.withLock { fingerprint = actual }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
