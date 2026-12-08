import Foundation
import XCTest
@testable import PackCore

final class AgentMCPHTTPSIntegrationTests: XCTestCase {
    func testTLSResourceReadAndTransportBoundaries() async throws {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("pack-mcp-tls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests-fixtures/mcp_tls_server.py")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        server.arguments = ["python3", script.path, work.path]
        server.currentDirectoryURL = work
        server.standardInput = FileHandle.nullDevice
        let log = work.appendingPathComponent("fixture.log")
        XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        server.standardOutput = output
        server.standardError = output
        try server.run()
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        let ready = work.appendingPathComponent("port")
        var port: Int?
        for _ in 0..<400 {
            if let text = try? String(contentsOf: ready, encoding: .utf8), let number = Int(text) {
                port = number
                break
            }
            if !server.isRunning { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let progress = (try? String(contentsOf: work.appendingPathComponent("fixture-progress"), encoding: .utf8)) ?? "(no startup progress)"
        let diagnostics = (try? String(contentsOf: log, encoding: .utf8)) ?? "(no fixture log)"
        let listeningPort = try XCTUnwrap(port, "TLS fixture did not start: \(progress) \(diagnostics)")
        let anchor = work.appendingPathComponent("ca.pem").path
        let loopback: [UInt8] = [127, 0, 0, 1]
        let host = "mcp-fixture.test"
        let fixture = AgentMCPResourceClient.TLSFixture(resolve: "\(host):\(listeningPort):127.0.0.1",
                                                         caPath: anchor, allowedAddress: loopback)
        let scope = AgentMCPResourceScope(endpoint: "https://docs.example.com/mcp",
                                          resourceURI: "pack://test/evidence")

        func makeClient(_ path: String) -> AgentMCPResourceClient {
            AgentMCPResourceClient(transport: { request, id in
                var request = request
                request.url = URL(string: "https://\(host):\(listeningPort)/\(path)")
                return try await AgentMCPResourceClient.send(request, messageID: id, fixture: fixture)
            })
        }
        let evidence = try await makeClient("mcp").read(scope, token: "synthetic-test")
        XCTAssertTrue(evidence.contains("Verified over fixture HTTPS"))
        do {
            _ = try await makeClient("incomplete").read(scope, token: "synthetic-test")
            XCTFail("An unfinished TLS SSE event is not a complete response")
        } catch AgentMCPResourceError.incompleteEvent {}

        do {
            _ = try await makeClient("mcp").read(scope, token: "invalid-test")
            XCTFail("A forbidden response must not be treated as resource data")
        } catch AgentMCPResourceError.unauthorized {}

        var request = URLRequest(url: try XCTUnwrap(URL(string: "https://\(host):\(listeningPort)/redirect")))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let redirected = try await AgentMCPResourceClient.send(request, messageID: 1, fixture: fixture)
        XCTAssertEqual(redirected.status, 302, "The transport must not follow a redirect")

        let denied = AgentMCPResourceClient.TLSFixture(resolve: fixture.resolve, caPath: anchor,
                                                        allowedAddress: [])
        do {
            _ = try await AgentMCPResourceClient.send(request, messageID: 1, fixture: denied)
            XCTFail("A rejected socket address must never be dialed")
        } catch AgentMCPResourceError.addressNotPublic {}

        let wrongHost = "different.test"
        let wrongOrigin = AgentMCPResourceClient.TLSFixture(resolve: "\(wrongHost):\(listeningPort):127.0.0.1",
                                                             caPath: anchor, allowedAddress: loopback)
        request.url = URL(string: "https://\(wrongHost):\(listeningPort)/mcp")
        do {
            _ = try await AgentMCPResourceClient.send(request, messageID: 1, fixture: wrongOrigin)
            XCTFail("A trusted issuer does not authorize the wrong hostname")
        } catch AgentMCPResourceError.unavailable {}
    }
}
