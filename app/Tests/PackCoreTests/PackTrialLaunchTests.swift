import Foundation
import XCTest
@testable import PackApp

final class PackTrialLaunchTests: XCTestCase {
    private let revision = String(repeating: "a", count: 40)

    private func withDirectory(_ test: (URL) throws -> Void) throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("pack trial " + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: path) }
        try test(path)
    }

    private func write(_ text: String, to url: URL, mode: Int = 0o600) throws {
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path,
            contents: Data(text.utf8), attributes: [.posixPermissions: mode]))
    }

    private func setup(_ folder: URL, id: String) throws {
        try write(revision, to: folder.appendingPathComponent(".pack-trial-revision"))
        try write(id, to: folder.appendingPathComponent(".pack-trial-id"))
        try write(#"{"hubUrl":"http://127.0.0.1:8794/mcp"}"#,
                  to: folder.appendingPathComponent("config.json"))
    }

    private func resolve(in folder: URL, revision: String? = nil) -> PackTrialLaunch {
        PackTrialLaunch.resolve(bundleID: PackTrialLaunch.bundleID, revision: revision ?? self.revision,
                                arguments: [PackTrialLaunch.argument, folder.path])
    }

    func testOrdinaryAppKeepsItsOriginalCredentialService() {
        let result = PackTrialLaunch.resolve(bundleID: "com.cyou.pack", revision: revision,
                                             arguments: [PackTrialLaunch.argument, "/ignored"])
        XCTAssertEqual(result, .regular)
        XCTAssertEqual(result.service("hub", regular: "com.cyou.pack"), "com.cyou.pack")
    }

    func testCandidateRequiresAnOwnedPrivateMatchingWorkspace() throws {
        try withDirectory { folder in
            try setup(folder, id: String(repeating: "b", count: 32))
            XCTAssertEqual(PackTrialLaunch.resolve(bundleID: PackTrialLaunch.bundleID,
                                                   revision: revision, arguments: []), .blocked)
            XCTAssertEqual(resolve(in: folder, revision: String(repeating: "c", count: 40)), .blocked)
            let good = try XCTUnwrap(resolve(in: folder).session)
            XCTAssertEqual(good.config.path, folder.appendingPathComponent("config.json").path)
            XCTAssertNotEqual(good.service("hub"), good.service("api"))
            XCTAssertNotEqual(good.service("hub"), "com.cyou.pack")
            let config = good.config
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: config.path)
            XCTAssertEqual(resolve(in: folder), .blocked)
        }
    }

    func testTrialCredentialsCannotLeaveTheExpectedLoopbackHub() throws {
        try withDirectory { folder in
            let config = folder.appendingPathComponent("config.json")
            try write(#"{"hubUrl":"https://different.pinggy-free.link/mcp"}"#, to: config)
            let result = PackConfig.load(path: config, service: "pack.fixture." + UUID().uuidString,
                                         requiredHubURL: PackTrialLaunch.hubURL)
            XCTAssertNil(result.config)
            XCTAssertTrue(result.credentialStatus.contains("Hub 地址"))
        }
    }

    func testTwoTrialWorkspacesHaveSeparateCredentialNamespaces() throws {
        try withDirectory { first in
            try withDirectory { second in
                try setup(first, id: String(repeating: "d", count: 32))
                try setup(second, id: String(repeating: "e", count: 32))
                let a = try XCTUnwrap(resolve(in: first).session)
                let b = try XCTUnwrap(resolve(in: second).session)
                XCTAssertNotEqual(a.service("hub"), b.service("hub"))
                XCTAssertNotEqual(a.service("api"), b.service("api"))
                XCTAssertNotEqual(a.service("executor"), b.service("executor"))
            }
        }
    }
}
