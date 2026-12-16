import Foundation
import XCTest
@testable import PackApp

final class OfficialFreefallInstallationTests: XCTestCase {
    private typealias Inspector = OfficialFreefallInstallation

    private let reference: [String: String] = [
        "CFBundleIdentifier": "ai.freefall.app",
        "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "Freefall",
        "CFBundleShortVersionString": "0.2.0",
        "CFBundleVersion": "1"
    ]

    private func withRoots(_ test: (URL, URL) throws -> Void) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("pack-freefall-metadata-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let system = base.appendingPathComponent("SystemApplications", isDirectory: true)
        let account = base.appendingPathComponent("AccountApplications", isDirectory: true)
        try FileManager.default.createDirectory(at: system, withIntermediateDirectories: false)
        // Leave the user Applications folder absent until the test creates it.
        try test(system, account)
    }

    @discardableResult
    private func fixture(in root: URL, plist: [String: String]? = nil,
                         permissions: Int = 0o755) throws -> URL {
        let contents = root.appendingPathComponent("Freefall.app/Contents", isDirectory: true)
        let binaries = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        // Not a program. The detector can check its file bits, not run or
        // certify it. No real Freefall dependency exists in these tests.
        let candidate = binaries.appendingPathComponent("Freefall")
        try Data("inert fixture".utf8).write(to: candidate)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: candidate.path)
        let data = try PropertyListSerialization.data(fromPropertyList: plist ?? reference, format: .binary, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return contents
    }

    func testAbsentAndEitherStandardFolder() throws {
        try withRoots { system, account in
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .notFoundInStandardFolders)
            // Do not enumerate sibling applications or inspect an independent CLI.
            try FileManager.default.createDirectory(at: system.appendingPathComponent("Other.app"), withIntermediateDirectories: false)
            try Data("ignore".utf8).write(to: system.appendingPathComponent("freefall"))
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .notFoundInStandardFolders)
            try fixture(in: account)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .matchesReviewedMetadata)
        }
        try withRoots { system, account in
            try fixture(in: system)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .matchesReviewedMetadata)
        }
    }

    func testVersionBuildBundleIDExecutableAndPackageMismatchRemainUnverified() throws {
        try withRoots { system, account in
            for field in reference.keys {
                var bad = reference
                bad[field] = "../../untrusted"
                try fixture(in: system, plist: bad)
                XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .versionNotVerified, field)
            }
        }
    }

    func testCopiesAndUninspectableSecondPathDoNotClaimMatch() throws {
        try withRoots { system, account in
            try fixture(in: system)
            try Data("not a directory".utf8).write(to: account)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .ambiguous)
            try FileManager.default.removeItem(at: account)
            try fixture(in: account)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system, account]), .ambiguous)
        }
    }

    func testBadPlistMissingExecutableAndNonExecutableAreNotAMatch() throws {
        try withRoots { system, _ in
            let contents = try fixture(in: system, permissions: 0o644)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .unableToInspect)
            try fixture(in: system)
            let executable = contents.appendingPathComponent("MacOS/Freefall")
            try FileManager.default.removeItem(at: executable)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .unableToInspect)
            try fixture(in: system)
            let plist = contents.appendingPathComponent("Info.plist")
            try Data(repeating: 0, count: Inspector.maxPlistBytes + 1).write(to: plist)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .unableToInspect)
            try Data("invalid plist".utf8).write(to: plist)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .unableToInspect)
        }
    }

    func testRejectsRootBundlePlistAndExecutableLinks() throws {
        try withRoots { system, account in
            let fm = FileManager.default
            let contents = try fixture(in: system)
            try fm.createSymbolicLink(at: account, withDestinationURL: system)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [account]), .unableToInspect)
            try fm.removeItem(at: account)
            try fm.createDirectory(at: account, withIntermediateDirectories: false)
            let other = account.appendingPathComponent("Freefall.app")
            let stock = contents.deletingLastPathComponent()
            try fm.createSymbolicLink(at: other, withDestinationURL: stock)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [account]), .unableToInspect)

            let plist = contents.appendingPathComponent("Info.plist")
            let elsewhere = account.appendingPathComponent("outside.plist")
            try fm.copyItem(at: plist, to: elsewhere)
            try fm.removeItem(at: plist)
            try fm.createSymbolicLink(at: plist, withDestinationURL: elsewhere)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .unableToInspect)
            try fm.removeItem(at: plist)
            try fixture(in: system)
            let executable = contents.appendingPathComponent("MacOS/Freefall")
            let otherExecutable = account.appendingPathComponent("inert")
            try fm.moveItem(at: executable, to: otherExecutable)
            try fm.createSymbolicLink(at: executable, withDestinationURL: otherExecutable)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .unableToInspect)
        }
    }

    func testExistingOrCorruptFileCannotSetDisplayedPublisherOrVersion() throws {
        try withRoots { system, _ in
            var claimed = reference
            claimed["CFBundleShortVersionString"] = "9.9.9\nVerified by someone else"
            try fixture(in: system, plist: claimed)
            XCTAssertEqual(Inspector.inspect(applicationRoots: [system]), .versionNotVerified)
        }
        XCTAssertEqual(Inspector.inspect(applicationRoots: [URL(string: "https://example.invalid/path")!]), .unableToInspect)
    }
}
