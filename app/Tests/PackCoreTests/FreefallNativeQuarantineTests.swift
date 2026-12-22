import Darwin
import Foundation
import XCTest
@testable import PackApp

/// Real local attributes and same-volume rename, on test-owned files only.
/// No official DMG, runnable bundle, system Applications folder or network
/// is involved. The URL below is metadata passed to Launch Services, not a request.
final class FreefallNativeQuarantineTests: XCTestCase {
    func testProductionAddsMissingQuarantineWithoutChangingExistingTarget() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("PackQuarantineFixture-" + UUID().uuidString)
        let source = base.appendingPathComponent("inert-source/Freefall.app", isDirectory: true)
        let stage = base.appendingPathComponent("fake-home/private-stage", isDirectory: true)
        let previousApplications = base.appendingPathComponent("other-fake-home/Applications", isDirectory: true)
        let freeApplications = base.appendingPathComponent("fake-home/Applications", isDirectory: true)
        let candidate = stage.appendingPathComponent("Freefall.app", isDirectory: true)
        let preexisting = previousApplications.appendingPathComponent("Freefall.app", isDirectory: true)
        let fresh = freeApplications.appendingPathComponent("Freefall.app", isDirectory: true)
        try fm.createDirectory(at: source.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        for root in [stage, preexisting, freeApplications] {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let payload = Data("inert synthetic text. This is not an executable.\n".utf8)
        let resourcePath = "Contents/Resources/fixture.txt"
        try payload.write(to: source.appendingPathComponent(resourcePath))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: source.appendingPathComponent(resourcePath).path)
        let old = preexisting.appendingPathComponent("old.txt")
        let oldBytes = Data("previous synthetic app, left untouched".utf8)
        try oldBytes.write(to: old)
        try fm.copyItem(at: source, to: candidate)
        XCTAssertNil(try FreefallNativeBundleAudit.quarantineMark(at: source))
        XCTAssertNil(try FreefallNativeBundleAudit.quarantineMark(at: candidate))
        XCTAssertNil(try FreefallNativeBundleAudit.quarantineMark(at: preexisting))

        // Call the exact production setter on a fresh package directory.
        try FreefallNativeBundleAudit.ensureQuarantineIfAbsent(at: candidate, source: FreefallDeploymentPin.auditedRelease.url)
        let applied = try XCTUnwrap(FreefallNativeBundleAudit.quarantineMark(at: candidate))
        XCTAssertFalse(applied.isEmpty)
        XCTAssertNil(try FreefallNativeBundleAudit.quarantineMark(at: source))
        // Existing marks must be preserved byte for byte even when presented
        // with a different origin value (this URL is never fetched).
        let otherOrigin = try XCTUnwrap(URL(string: "https://example.invalid/must-not-overwrite"))
        try FreefallNativeBundleAudit.ensureQuarantineIfAbsent(at: candidate, source: otherOrigin)
        XCTAssertEqual(try FreefallNativeBundleAudit.quarantineMark(at: candidate), applied)

        let s = open(stage.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let occupied = open(previousApplications.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let empty = open(freeApplications.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer { for fd in [s, occupied, empty] where fd >= 0 { _ = close(fd) } }
        guard [s, occupied, empty].allSatisfy({ $0 >= 0 }) else { return XCTFail("Could not open fake application directories") }

        XCTAssertThrowsError(try FreefallDeploymentMacPrimitives.promoteFreefallBundleExclusively(stageFD: s, applicationsFD: occupied)) {
            XCTAssertEqual($0 as? FreefallDeploymentError, .targetExists)
        }
        XCTAssertEqual(try Data(contentsOf: old), oldBytes)
        XCTAssertNil(try FreefallNativeBundleAudit.quarantineMark(at: preexisting))
        XCTAssertEqual(try FreefallNativeBundleAudit.quarantineMark(at: candidate), applied)

        try FreefallDeploymentMacPrimitives.promoteFreefallBundleExclusively(stageFD: s, applicationsFD: empty)
        XCTAssertFalse(fm.fileExists(atPath: candidate.path))
        XCTAssertEqual(try FreefallNativeBundleAudit.quarantineMark(at: fresh), applied)
        XCTAssertEqual(try Data(contentsOf: fresh.appendingPathComponent(resourcePath)), payload)
        XCTAssertFalse(fm.fileExists(atPath: fresh.appendingPathComponent("Contents/MacOS/Freefall").path))
        XCTAssertFalse(FreefallDeploymentPin.ReleaseGate.isEnabled)
    }
}
