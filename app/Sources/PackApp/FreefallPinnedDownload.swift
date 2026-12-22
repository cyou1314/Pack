import Foundation

/// Dormant live transport. The shipping UI gate prevents construction; CI
/// exercises the same header and byte policies with an injected fixture I/O.
final class FreefallPinnedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let pin: FreefallDeploymentPin
    private let scope: FreefallNativeInstallScope
    private let cancelled: () -> Bool
    private let condition = NSCondition()
    private let deadline = DispatchTime.now().uptimeNanoseconds + 180_000_000_000
    private var session: URLSession?
    private var redirect: FreefallDeploymentHTTPHead.Redirect?
    private var head: FreefallDeploymentHTTPHead?
    private var buffer = Data()
    private var received = 0
    private var finished = false
    private var failure: FreefallDeploymentError?

    init(pin: FreefallDeploymentPin, scope: FreefallNativeInstallScope, cancelled: @escaping () -> Bool) {
        self.pin = pin
        self.scope = scope
        self.cancelled = cancelled
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("application/x-apple-diskimage, application/octet-stream", forHTTPHeaderField: "Accept")
        return request
    }

    func start() throws -> FreefallDeploymentHTTPHead {
        condition.lock()
        defer { condition.unlock() }
        guard scope.allowsPinnedHTTPS(pin), session == nil else { throw FreefallDeploymentError.badTransport }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let connection = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        session = connection
        connection.dataTask(with: request(pin.url)).resume()
        while head == nil {
            try waitForProgress()
            if finished && head == nil { throw FreefallDeploymentError.badTransport }
        }
        guard let head else { throw FreefallDeploymentError.badTransport }
        return head
    }

    func take(atMost limit: Int) throws -> Data? {
        condition.lock()
        defer { condition.unlock() }
        guard (1...65_536).contains(limit), head != nil else {
            throw FreefallDeploymentError.badTransport
        }
        while buffer.isEmpty && !finished { try waitForProgress() }
        try checkState()
        guard !buffer.isEmpty else { return nil }
        let n = min(limit, buffer.count)
        let result = Data(buffer.prefix(n))
        buffer.removeFirst(n)
        condition.broadcast()
        return result
    }

    func close() {
        condition.lock()
        finished = true
        buffer.removeAll()
        condition.broadcast()
        let connection = session
        session = nil
        condition.unlock()
        connection?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard redirect == nil, head == nil, !finished, failure == nil,
              response.statusCode == 302, response.url?.absoluteString == pin.url.absoluteString,
              let target = newRequest.url, FreefallDeploymentHTTPHead.isAllowedAssetRedirect(target) else {
            fail(.badTransport)
            completionHandler(nil)
            return
        }
        redirect = .init(from: pin.url, to: target, status: response.statusCode)
        // Never forward cookies, credentials, custom headers or a Referer.
        completionHandler(request(target))
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        condition.lock()
        defer { condition.unlock() }
        guard !finished, failure == nil, head == nil, let response = response as? HTTPURLResponse,
              let final = response.url, let length = Int(exactly: response.expectedContentLength) else {
            fail(.badTransport)
            completionHandler(.cancel)
            return
        }
        let headers = FreefallDeploymentHTTPHead(
            requested: pin.url, finalURL: final, redirects: redirect.map { [$0] } ?? [],
            status: response.statusCode, length: length, mime: response.mimeType,
            encoding: response.value(forHTTPHeaderField: "Content-Encoding"),
            bodyIsPartial: response.value(forHTTPHeaderField: "Content-Range") != nil
        )
        do {
            try headers.verify(pin)
            head = headers
            condition.broadcast()
            completionHandler(.allow)
        } catch {
            fail(.badTransport)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        condition.lock()
        defer { condition.unlock() }
        // O(1) pending chunks with backpressure, not a 151 MB in-memory download.
        do {
            while !buffer.isEmpty && !finished { try waitForProgress(fromCaller: false) }
            try checkState(fromCaller: false)
            guard !finished, head != nil, !data.isEmpty, data.count <= 1_048_576,
                  received <= pin.byteCount, data.count <= pin.byteCount - received else {
                throw FreefallDeploymentError.oversize
            }
            received += data.count
            buffer = data
            condition.broadcast()
        } catch {
            if !finished { fail(.badTransport) }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        condition.lock()
        defer { condition.unlock() }
        if !finished && (error != nil || received != pin.byteCount) { fail(.assetMismatch) }
        finished = true
        condition.broadcast()
    }

    // All helpers below require the condition lock.
    private func waitForProgress(fromCaller: Bool = true) throws {
        try checkState(fromCaller: fromCaller)
        _ = condition.wait(until: Date().addingTimeInterval(0.20))
        try checkState(fromCaller: fromCaller)
    }

    private func checkState(fromCaller: Bool = true) throws {
        if fromCaller && cancelled() { throw FreefallDeploymentError.cancelled }
        if let failure { throw failure }
        if DispatchTime.now().uptimeNanoseconds >= deadline { throw FreefallDeploymentError.badTransport }
    }

    private func fail(_ problem: FreefallDeploymentError) {
        failure = problem
        condition.broadcast()
    }
}
