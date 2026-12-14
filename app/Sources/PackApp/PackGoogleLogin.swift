import AppKit
import CryptoKit
import Foundation
import Network
import Security
import PackCore

enum GoogleConnectionError: LocalizedError {
    case configuration, login, expired, drive, invalid, keychain, unavailable

    var errorDescription: String? {
        switch self {
        case .configuration: return "请先导入 Google Cloud 桌面应用的 OAuth 客户端 JSON。两台 Mac 需使用同一个客户端。"
        case .login: return "Google 登录未完成或已超时，请重新登录并允许访问 Pack 应用数据。"
        case .expired: return "Google 授权已失效，请重新登录。"
        case .drive: return "无法访问 Pack 的 Google Drive 应用数据。请核对授权、网络和 Drive API 配置。"
        case .invalid: return "交接资料无效、已损坏或属于另一台设备。"
        case .keychain: return "无法使用本机钥匙串，请解锁后重试。"
        case .unavailable: return "当前群或 Hub 已变化，请重新打开群内分工。"
        }
    }
}

struct GoogleDesktopClient: Codable {
    let client_id: String
    let client_secret: String?

    static func read(_ data: Data) throws -> Self {
        struct Download: Decodable { let installed: GoogleDesktopClient }
        guard data.count <= 32_768, let value = try? JSONDecoder().decode(Download.self, from: data).installed,
              value.client_id.range(of: #"^[A-Za-z0-9_-]{5,200}\.apps\.googleusercontent\.com$"#,
                                    options: .regularExpression) != nil,
              (value.client_secret?.utf8.count ?? 0) <= 512 else { throw GoogleConnectionError.configuration }
        return value
    }
}

enum GoogleDeviceVault {
    static let service = PackTrialLaunch.current.service("google", regular: "com.cyou.pack.google.v1")

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrSynchronizable as String: false]
    }

    static func read(_ account: String) throws -> Data? {
        var fields = query(account)
        fields[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(fields as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw GoogleConnectionError.keychain }
        return data
    }

    static func insert(_ data: Data, account: String, replace: Bool = false) throws {
        var fields = query(account)
        fields[kSecValueData as String] = data
        fields[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(fields as CFDictionary, nil)
        if status == errSecSuccess { return }
        if replace, status == errSecDuplicateItem,
           SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess {
            return
        }
        throw GoogleConnectionError.keychain
    }
}

private final class GoogleNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum GoogleHTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 25
        return URLSession(configuration: configuration, delegate: GoogleNoRedirect(), delegateQueue: nil)
    }()

    static func data(_ request: URLRequest, limit: Int = 524_288) async throws -> Data {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw GoogleConnectionError.drive }
        if http.statusCode == 401 { throw GoogleConnectionError.expired }
        guard (200..<300).contains(http.statusCode) else { throw GoogleConnectionError.drive }
        var result = Data()
        for try await byte in bytes {
            guard result.count < limit else { throw GoogleConnectionError.invalid }
            result.append(byte)
        }
        return result
    }

    static func form(_ fields: [String: String]) -> String {
        var url = URLComponents()
        url.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        return (url.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
    }
}

struct GoogleIdentity {
    let subject: String
    let email: String
    let token: String
    let expires: Date
}

enum GoogleOAuth {
    static let driveScope = "https://www.googleapis.com/auth/drive.appdata"

    static func base64URL(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func challenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func callback(_ raw: String, state: String, port: UInt16) -> String? {
        let lines = raw.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix("/?"),
              lines.filter({ $0.lowercased().hasPrefix("host:") }).map({ $0.lowercased() }) == ["host: 127.0.0.1:\(port)"],
              let items = URLComponents(string: String(parts[1]))?.queryItems,
              items.filter({ $0.name == "state" }).map(\.value) == [state],
              !items.contains(where: { $0.name == "error" }) else { return nil }
        let codes = items.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty else { return nil }
        return code
    }

    static func exchange(client: GoogleDesktopClient, code: String, verifier: String, redirect: String) async throws -> GoogleIdentity {
        struct Tokens: Decodable { let access_token: String; let expires_in: Int; let scope: String }
        struct User: Decodable { let sub: String; let email: String; let email_verified: Bool }
        var fields = ["client_id": client.client_id, "code": code, "redirect_uri": redirect,
                      "code_verifier": verifier, "grant_type": "authorization_code"]
        fields["client_secret"] = client.client_secret
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(GoogleHTTP.form(fields).utf8)
        let tokenData = try await GoogleHTTP.data(request)
        let result = try JSONDecoder().decode(Tokens.self, from: tokenData)
        guard result.scope.components(separatedBy: " ").contains(driveScope),
              !result.access_token.isEmpty, result.expires_in > 0 else { throw GoogleConnectionError.login }
        var userInfo = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        userInfo.setValue("Bearer " + result.access_token, forHTTPHeaderField: "Authorization")
        let userData = try await GoogleHTTP.data(userInfo)
        let user = try JSONDecoder().decode(User.self, from: userData)
        guard !user.sub.isEmpty, user.email_verified else { throw GoogleConnectionError.login }
        return GoogleIdentity(subject: user.sub, email: user.email, token: result.access_token,
                              expires: Date().addingTimeInterval(Double(result.expires_in)))
    }
}

/// Desktop OAuth uses a short-lived IPv4 loopback listener and the system browser.
@MainActor
final class GoogleBrowserLogin {
    private var listener: NWListener?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?
    private var redirect = ""
    private let state = UUID().uuidString
    private let verifier = GoogleOAuth.base64URL(Curve25519.KeyAgreement.PrivateKey().rawRepresentation)

    func login(_ client: GoogleDesktopClient) async throws -> GoogleIdentity {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let server = try NWListener(using: parameters)
        listener = server
        let code: String = try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            server.stateUpdateHandler = { [weak self] status in
                Task { @MainActor in
                    guard let self, self.continuation != nil else { return }
                    switch status {
                    case .ready:
                        guard let port = self.listener?.port else { self.finish(nil); return }
                        self.openBrowser(port.rawValue, client: client)
                    case .failed, .cancelled: self.finish(nil)
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, let port = self.listener?.port else { connection.cancel(); return }
                    connection.start(queue: .main)
                    self.receive(connection, port: port.rawValue, buffer: Data())
                }
            }
            timeout = Task {
                try? await Task.sleep(for: .seconds(180))
                if !Task.isCancelled { self.finish(nil) }
            }
            server.start(queue: .main)
        }
        return try await GoogleOAuth.exchange(client: client, code: code, verifier: verifier, redirect: redirect)
    }

    private func openBrowser(_ port: UInt16, client: GoogleDesktopClient) {
        redirect = "http://127.0.0.1:\(port)/"
        let query = GoogleHTTP.form(["client_id": client.client_id, "redirect_uri": redirect,
            "response_type": "code", "scope": "openid email " + GoogleOAuth.driveScope,
            "state": state, "prompt": "select_account", "code_challenge": GoogleOAuth.challenge(verifier),
            "code_challenge_method": "S256"])
        guard let url = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?" + query),
              NSWorkspace.shared.open(url) else { finish(nil); return }
    }

    private func receive(_ connection: NWConnection, port: UInt16, buffer: Data) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { connection.cancel() }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] bytes, _, ended, error in
            Task { @MainActor in
                guard let self, self.continuation != nil, let bytes, error == nil,
                      buffer.count + bytes.count <= 16384 else { connection.cancel(); return }
                let data = buffer + bytes
                let raw = String(decoding: data, as: UTF8.self)
                if !raw.contains("\r\n\r\n") && !ended {
                    self.receive(connection, port: port, buffer: data)
                    return
                }
                guard let code = GoogleOAuth.callback(raw, state: self.state, port: port) else {
                    connection.cancel()
                    return
                }
                let response = "HTTP/1.1 200 OK\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n请回到 Pack 查看登录结果。"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                self.finish(code)
            }
        }
    }

    func finish(_ code: String?) {
        let pending = continuation
        continuation = nil
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        if let code { pending?.resume(returning: code) }
        else { pending?.resume(throwing: GoogleConnectionError.login) }
    }
}
