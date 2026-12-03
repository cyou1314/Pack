import Foundation
import XCTest
@testable import PackCore

final class AgentWorkspaceLeaseTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    func testSecondWorkspaceCannotReadOrRecoverWhileLeaseIsHeld() throws {
        let url = try directory()
        defer { try? FileManager.default.removeItem(at: url) }
        var first: AgentWorkspaceLease? = try AgentWorkspaceLease(directory: url)
        XCTAssertNotNil(first)
        let lock = url.appendingPathComponent(".agent-workspace.lock")
        let attributes = try FileManager.default.attributesOfItem(atPath: lock.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertThrowsError(try AgentWorkspaceLease(directory: url)) { error in
            XCTAssertEqual(error as? AgentWorkspaceLeaseError, .alreadyOpen)
        }
        first = nil
        let next = try AgentWorkspaceLease(directory: url)
        try withExtendedLifetime(next) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: lock.path))
            XCTAssertThrowsError(try AgentWorkspaceLease(directory: url))
        }
    }

    func testUnsafeLockFileAndDirectoryAreRejectedWithoutReplacingData() throws {
        let url = try directory()
        defer { try? FileManager.default.removeItem(at: url) }
        let lock = url.appendingPathComponent(".agent-workspace.lock")
        let target = url.appendingPathComponent("existing.txt")
        let bytes = Data("keep original".utf8)
        try bytes.write(to: target)
        try FileManager.default.createSymbolicLink(at: lock, withDestinationURL: target)
        XCTAssertThrowsError(try AgentWorkspaceLease(directory: url))
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        XCTAssertThrowsError(try AgentWorkspaceLease(directory: url)) { error in
            XCTAssertEqual(error as? AgentWorkspaceLeaseError, .unsafeStorage)
        }
    }
}
