import Foundation
import XCTest
@testable import PackCore

final class NativeDoubaoAccountDetectionTests: XCTestCase {
    private typealias Detection = NativeDoubaoAccountDetection
    private let syntheticPath = "/private/pack-tests/doubao"
    private let syntheticSHA = String(repeating: "a", count: 64)

    private func pin(_ path: String? = nil, sha: String? = nil) throws -> Detection.ExecutablePin {
        try XCTUnwrap(.init(resolvedPath: path ?? syntheticPath, sha256: sha ?? syntheticSHA))
    }

    private func profile(provider: String = "doubao", mode: AgentConnectionMode = .nativeAccount,
                         overrideCredentialID: UUID? = nil) -> AgentProfile {
        let id = UUID()
        return .init(id: id, providerID: provider, displayName: provider, mode: mode,
                     modelID: mode == .officialAPI ? "test-only" : nil,
                     credentialReference: .forProfile(id: overrideCredentialID ?? id, mode: mode),
                     contextBoundary: mode == .officialAPI ? .packWorkspace : .providerAccount,
                     memoryBoundary: mode == .officialAPI ? .packManaged : .providerManaged,
                     enabledCapabilities: [.chat])
    }

    func testBindsExistingNativeDoubaoProfileOnly() throws {
        let pin = try pin()
        let native = profile()
        let detector = try XCTUnwrap(Detection(profile: native, approvedExecutable: pin))
        XCTAssertEqual(detector.profileID, native.id)
        XCTAssertEqual(detector.status, .notChecked)
        XCTAssertFalse(detector.canDispatch)
        XCTAssertNil(Detection(profile: profile(provider: "volcengine", mode: .officialAPI), approvedExecutable: pin))
        XCTAssertNil(Detection(profile: profile(mode: .officialAPI), approvedExecutable: pin))
        XCTAssertNil(Detection(profile: profile(provider: "muse"), approvedExecutable: pin))
        XCTAssertNil(Detection(profile: profile(overrideCredentialID: UUID()), approvedExecutable: pin))
    }

    func testRejectsUnsafeOrNoncanonicalPinSyntax() {
        for path in ["doubao", "/doubao", "/test/../doubao", "/test/./doubao",
                     "/test//doubao", "/test/doubao/", "/test/other", "/te\\st/doubao", "/te\u{0000}st/doubao"] {
            XCTAssertNil(Detection.ExecutablePin(resolvedPath: path, sha256: syntheticSHA), "path fixture unexpectedly accepted")
        }
        for sha in [String(repeating: "A", count: 64), String(repeating: "a", count: 63),
                    String(repeating: "g", count: 64)] {
            XCTAssertNil(Detection.ExecutablePin(resolvedPath: syntheticPath, sha256: sha))
        }
    }

    func testNotFoundRejectedAndUnpinnedNeverOfferAConnection() throws {
        var detector = try XCTUnwrap(Detection(profile: profile(), approvedExecutable: nil))
        detector.record(.unavailable)
        XCTAssertEqual(detector.status, .executableNotFound)
        XCTAssertNil(detector.requestUserDecision())
        detector.record(.rejected)
        XCTAssertEqual(detector.status, .executableChangedOrUntrusted)
        XCTAssertNil(detector.requestUserDecision())
        detector.record(.inspectedExecutable(try pin(), reportedVersion: "2.41.1"))
        XCTAssertEqual(detector.status, .noApprovedExecutable)
        XCTAssertNil(detector.requestUserDecision())
        XCTAssertFalse(detector.canDispatch)
    }

    func testExactPathAndHashMustMatchEvenForARecognizedVersion() throws {
        let expected = try pin("/private/caf\u{00E9}/doubao")
        var detector = try XCTUnwrap(Detection(profile: profile(), approvedExecutable: expected))
        for observed in [try pin("/private/cafe\u{0301}/doubao"),
                         try pin("/private/sibling/doubao"),
                         try pin("/private/caf\u{00E9}/doubao", sha: String(repeating: "b", count: 64))] {
            detector.record(.inspectedExecutable(observed, reportedVersion: "2.41.1"))
            XCTAssertEqual(detector.status, .executableChangedOrUntrusted)
            XCTAssertNil(detector.requestUserDecision())
        }
        XCTAssertFalse(detector.canDispatch)
    }

    func testOnlyReviewedVersionMayOfferUserDecision() throws {
        let pin = try pin()
        var detector = try XCTUnwrap(Detection(profile: profile(), approvedExecutable: pin))
        for version in ["2.41.0", "2.41.2", "2.41.1-beta", "2.41.1\nanything", "logged in", ""] {
            detector.record(.inspectedExecutable(pin, reportedVersion: version))
            XCTAssertEqual(detector.status, .versionNotReviewed)
            XCTAssertNil(detector.requestUserDecision())
        }
        detector.record(.inspectedExecutable(pin, reportedVersion: "2.41.1"))
        XCTAssertEqual(detector.status, .executableDetectedIdentityUnknown)
        XCTAssertFalse(detector.canDispatch)
    }

    func testConsentNeverMeansAnAccountIsVerifiedOrEnablesDispatch() throws {
        let pin = try pin()
        var detector = try XCTUnwrap(Detection(profile: profile(), approvedExecutable: pin))
        detector.record(.inspectedExecutable(pin, reportedVersion: "2.41.1"))
        let once = try XCTUnwrap(detector.requestUserDecision())
        XCTAssertEqual(detector.status, .awaitingUserDecision)
        XCTAssertNil(detector.requestUserDecision())
        XCTAssertTrue(detector.finishUserDecision(id: once, agreed: true))
        XCTAssertEqual(detector.status, .identityUnverifiedAfterConsent)
        XCTAssertFalse(detector.finishUserDecision(id: once, agreed: true))
        XCTAssertNil(detector.requestUserDecision())
        XCTAssertFalse(detector.canDispatch)
    }

    func testCancelAndNewObservationDoNotAcceptAStaleDecision() throws {
        let pin = try pin()
        var detector = try XCTUnwrap(Detection(profile: profile(), approvedExecutable: pin))
        detector.record(.inspectedExecutable(pin, reportedVersion: "2.41.1"))
        let cancelled = try XCTUnwrap(detector.requestUserDecision())
        XCTAssertTrue(detector.finishUserDecision(id: cancelled, agreed: false))
        XCTAssertEqual(detector.status, .executableDetectedIdentityUnknown)
        let invalidated = try XCTUnwrap(detector.requestUserDecision())
        XCTAssertNotEqual(cancelled, invalidated)
        detector.record(.inspectedExecutable(pin, reportedVersion: "2.41.1"))
        let current = try XCTUnwrap(detector.requestUserDecision())
        XCTAssertFalse(detector.finishUserDecision(id: cancelled, agreed: true))
        XCTAssertFalse(detector.finishUserDecision(id: invalidated, agreed: true))
        XCTAssertEqual(detector.status, .awaitingUserDecision)
        XCTAssertTrue(detector.finishUserDecision(id: current, agreed: false))
        XCTAssertEqual(detector.status, .executableDetectedIdentityUnknown)
        XCTAssertFalse(detector.canDispatch)
    }
}
