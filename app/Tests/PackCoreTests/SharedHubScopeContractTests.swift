#if DEBUG
import CryptoKit
import Foundation
import XCTest
@testable import PackApp
@testable import PackCore

/// Test-target contract only. Compare an operator's independent local snapshot
/// around the existing diagnostic. The Ed25519 proof covers its nonce, ledger,
/// TLS leaf, device identity and workspace identity, NOT the owner, authority
/// or any capability to run anything.
/// No endpoint is discovered; no production integration or capability exists.
private struct FixtureScope: Equatable {
    var owner = UUID()
    var workspace = UUID()
    var authority = UUID()
    var authorityEpoch = UUID()
    var installation = UUID()
    var deviceEpoch = UUID()
    var installationKey = P256.Signing.PrivateKey().publicKey.x963Representation
    var session = UUID()
    var revision = UUID() // independent installation observer; rotate even on A -> B -> A
    var ledger = Data(repeating: 0x18, count: 32)
    var leaf = Data(repeating: 0x29, count: 32)
    var deviceIdentity = Data(repeating: 0x5a, count: 32)
    var workspaceIdentity = Data(repeating: 0xa5, count: 32)
    var signer: Data
}

private enum ScopeReport: Equatable {
    case noBinding, changed, notVerified, diagnosticOnly
}

@MainActor
private func reviewFixture(
    expected: FixtureScope?,
    snapshot: () -> FixtureScope?,
    probe: (SharedHubReadiness.Request) async throws -> SharedHubReadiness.Answer
) async -> ScopeReport {
    guard let expected else { return .noBinding }
    guard snapshot() == expected, !Task.isCancelled else { return .changed }
    let config = SharedHubReadiness.Provisioning(
        port: 12345, tlsFingerprint: expected.leaf, ledgerIdentity: expected.ledger,
        deviceIdentity: expected.deviceIdentity, workspaceIdentity: expected.workspaceIdentity,
        signingKey: expected.signer)
    let result = await SharedHubReadiness.check(
        provisioning: config, context: expected.revision,
        currentContext: { snapshot() == expected ? expected.revision : nil },
        exchange: probe)
    guard snapshot() == expected, !Task.isCancelled, result != .contextChanged else { return .changed }
    return result == .isolatedFixtureVerified ? .diagnosticOnly : .notVerified
}

/// One in-memory diagnostic exchange. The actual Pack side-effect interfaces
/// are tripwires, never used as dependencies of the capability-free contract.
@MainActor
private final class ScopeHarness: AgentSecretBackend, AgentDispatchStagingTransport {
    enum Fault: Equatable { case none, disconnect, oldNonce, wrongLedger, wrongLeaf, wrongDevice, wrongWorkspace }
    let signer = Curve25519.Signing.PrivateKey()
    private(set) var active: FixtureScope?
    private(set) var calls = 0
    private(set) var staged = 0
    private(set) var credentials = 0
    private(set) var http = 0

    func capture() -> FixtureScope {
        let value = FixtureScope(signer: signer.publicKey.rawRepresentation)
        active = value
        return value
    }

    func set(_ value: FixtureScope?) { active = value }

    func reopen() {
        let original = active
        active = nil
        active = original
        active?.revision = UUID()
    }

    func inspect(_ expected: FixtureScope?, fault: Fault = .none,
                 pending: () -> Void = {}) async -> ScopeReport {
        await reviewFixture(expected: expected, snapshot: { self.active }) { request in
            self.calls += 1
            guard self.calls == 1,
                  request.url.absoluteString == "https://127.0.0.1:12345/fixture/readiness/v1",
                  UUID(uuidString: request.nonce) != nil, let before = self.active else {
                XCTFail("unexpected route, second attempt or missing scope")
                throw URLError(.badURL)
            }
            let message = SharedHubReadiness.proofMessage(
                nonce: fault == .oldNonce ? UUID().uuidString : request.nonce,
                ledger: fault == .wrongLedger ? before.leaf : before.ledger,
                certificate: before.leaf,
                device: fault == .wrongDevice ? Data(repeating: 0x5b, count: 32) : before.deviceIdentity,
                workspace: fault == .wrongWorkspace ? Data(repeating: 0xa6, count: 32) : before.workspaceIdentity)
            let signature = try self.signer.signature(for: message)
            let data = try JSONEncoder().encode(["signature": signature.base64EncodedString()])
            // The reply is already signed. Change only the independently
            // observed local state after suspension, never the proof.
            await Task.yield()
            pending()
            if fault == .disconnect { throw URLError(.networkConnectionLost) }
            return .init(verifiedTLSFingerprint: fault == .wrongLeaf ? before.ledger : before.leaf,
                         body: data)
        }
    }

    func stage(_ intent: AgentDispatchStagingIntent) async -> AgentDispatchStagingOutcome {
        staged += 1
        XCTFail("diagnostics must not stage an intent")
        return .blocked
    }
    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        http += 1
        XCTFail("diagnostics must not fall back to HTTP")
        throw URLError(.unsupportedURL)
    }
    func read(account: String) async throws -> Data {
        credentials += 1
        XCTFail("diagnostics must not read a credential")
        throw AgentVaultError.missing
    }
    func insert(account: String, secret: Data) async throws { XCTFail("unexpected insertion") }
    func replace(account: String, secret: Data) async throws { XCTFail("unexpected replacement") }
    func remove(account: String) async throws { XCTFail("unexpected removal") }

    func check(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(calls, count, file: file, line: line)
        XCTAssertEqual(staged, 0, file: file, line: line)
        XCTAssertEqual(credentials, 0, file: file, line: line)
        XCTAssertEqual(http, 0, file: file, line: line)
    }
}

final class SharedHubScopeContractTests: XCTestCase {
    @MainActor
    func testMissingAndRevokedBindingsNeverProbeOrGrantPresence() async {
        let harness = ScopeHarness()
        let approved = harness.capture()
        let missing = await harness.inspect(nil)
        XCTAssertEqual(missing, .noBinding)
        harness.set(nil)
        let revoked = await harness.inspect(approved)
        XCTAssertEqual(revoked, .changed)
        harness.check(0)
        XCTAssertFalse(SharedHubPreflight.Report.offlineProofOnly.permitsLocalPresence)
    }

    @MainActor
    func testOnlyStableScopeAndVerifiedReplyGiveADiagnostic() async {
        for fault in [ScopeHarness.Fault.none, .disconnect, .oldNonce, .wrongLedger, .wrongLeaf,
                      .wrongDevice, .wrongWorkspace] {
            let harness = ScopeHarness()
            let approved = harness.capture()
            let report = await harness.inspect(approved, fault: fault)
            XCTAssertEqual(report, fault == .none ? .diagnosticOnly : .notVerified)
            harness.check(1)
        }
        print("PASS scoped readiness: diagnostic only, no credential reads, staged intents or HTTP fallback")
    }

    @MainActor
    func testIndependentSnapshotChangesBeforeAndDuringSignedAnswer() async {
        let mutations: [(inout FixtureScope) -> Void] = [
            { $0.owner = UUID() }, { $0.workspace = UUID() },
            { $0.authority = UUID() }, { $0.authorityEpoch = UUID() },
            { $0.installation = UUID() }, { $0.deviceEpoch = UUID() },
            { $0.installationKey = P256.Signing.PrivateKey().publicKey.x963Representation },
            { $0.session = UUID() }, { $0.ledger = Data(repeating: 1, count: 32) },
            { $0.leaf = Data(repeating: 2, count: 32) },
            { $0.deviceIdentity = Data(repeating: 3, count: 32) },
            { $0.workspaceIdentity = Data(repeating: 4, count: 32) },
            { $0.signer = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation }
        ]
        for (index, mutate) in mutations.enumerated() {
            let harness = ScopeHarness()
            let approved = harness.capture()
            var changed = approved
            mutate(&changed)
            harness.set(changed)
            let mismatch = await harness.inspect(approved)
            XCTAssertEqual(mismatch, .changed, "before: \(index)")
            harness.check(0)
            harness.set(approved)
            let late = await harness.inspect(approved) { harness.set(changed) }
            XCTAssertEqual(late, .changed, "pending: \(index)")
            harness.check(1)
        }
        print("PASS scoped readiness: \(mutations.count) independent binding changes before and after suspension")
    }

    @MainActor
    func testRemovalAndReturnToSameScopeInvalidateOldObservation() async {
        for reopen in [false, true] {
            let harness = ScopeHarness()
            let approved = harness.capture()
            let late = await harness.inspect(approved) {
                if reopen { harness.reopen() } else { harness.set(nil) }
            }
            XCTAssertEqual(late, .changed)
            let retry = await harness.inspect(approved)
            XCTAssertEqual(retry, .changed)
            harness.check(1)
        }
    }
}
#endif
