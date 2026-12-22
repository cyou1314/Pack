import CryptoKit
import Foundation
import XCTest
@testable import PackApp

final class SharedHubLoopbackTests: XCTestCase {
    private struct Provision: Decodable {
        let port: UInt16
        let ca, leaf, ledger, device, workspace, key: Data
    }

    private struct Witness: Decodable {
        let attempts, requests, proofs, sent, devices, tasks, unexpected: Int
        let digest: String
    }

    private enum Scenario: String {
        case valid, badPin, wrongCA, wrongSAN, wrongLedger, wrongSigner
        case wrongDevice, wrongWorkspace
        case switched = "switch"
        case disconnect, stall, redirect, extra, oversize
    }

    @MainActor
    private final class Session {
        var id = UUID()
    }

    @MainActor
    private func probe(_ scenario: Scenario) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("PackReadiness-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("runtime/shared-coordination/swift_readiness_fixture.py")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        child.arguments = ["python3", "-B", "-E", "-s", script.path, scenario.rawValue, root.path]
        child.currentDirectoryURL = root
        child.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin",
                             "HOME": root.path, "TMPDIR": root.path, "NO_PROXY": "*"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.standardError
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let clock = ContinuousClock()
        let started = clock.now
        while !fm.fileExists(atPath: file("provision.json").path), child.isRunning,
              started.duration(to: clock.now) < .seconds(15) {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard fm.fileExists(atPath: file("provision.json").path) else {
            let state = child.isRunning ? "timeout" : "exit \(child.terminationStatus)"
            let ledger = fm.fileExists(atPath: file("ledger.db").path)
            return XCTFail("Missing fixture provision: \(scenario.rawValue) \(state), ledger=\(ledger)")
        }
        let value = try JSONDecoder().decode(Provision.self, from: Data(contentsOf: file("provision.json")))
        let before = try Data(contentsOf: file("ledger.db"))
        let config = SharedHubReadiness.Provisioning(port: value.port,
            tlsFingerprint: scenario == .badPin ? Data(repeating: 0, count: 32) : value.leaf,
            ledgerIdentity: scenario == .wrongLedger ? Data(repeating: 0, count: 32) : value.ledger,
            deviceIdentity: scenario == .wrongDevice ? Data(repeating: 0, count: 32) : value.device,
            workspaceIdentity: scenario == .wrongWorkspace ? Data(repeating: 0, count: 32) : value.workspace,
            signingKey: scenario == .wrongSigner ? Curve25519.Signing.PrivateKey().publicKey.rawRepresentation : value.key)
        let session = Session()
        let original = session.id
        let start = clock.now
        let check = Task { @MainActor in
            await SharedHubReadiness.checkLoopbackFixture(provisioning: config, rootDER: value.ca,
                context: original, currentContext: { session.id })
        }
        defer { check.cancel() }
        if scenario == .switched {
            // Change context after the actual POST and before releasing the valid signature.
            while !fm.fileExists(atPath: file("received").path), child.isRunning,
                  start.duration(to: clock.now) < .seconds(2) {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(fm.fileExists(atPath: file("received").path))
            session.id = UUID()
            try Data().write(to: file("resume"))
        }
        let result = await check.value
        let elapsed = start.duration(to: clock.now)
        try Data().write(to: file("stop"))
        switch scenario {
        case .valid: XCTAssertEqual(result, .isolatedFixtureVerified)
        case .switched: XCTAssertEqual(result, .contextChanged)
        default: XCTAssertEqual(result, .unavailable, scenario.rawValue)
        }
        if scenario == .stall {
            XCTAssertTrue(fm.fileExists(atPath: file("received").path))
            XCTAssertGreaterThan(elapsed, .seconds(1))
            XCTAssertLessThan(elapsed, .seconds(5))
        }
        let stop = clock.now
        while child.isRunning, stop.duration(to: clock.now) < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard !child.isRunning else { return XCTFail("Loopback fixture did not stop") }
        XCTAssertEqual(child.terminationStatus, 0, scenario.rawValue)
        let witness = try JSONDecoder().decode(Witness.self, from: Data(contentsOf: file("witness.json")))
        let deniedTLS = [Scenario.badPin, .wrongSAN, .wrongCA].contains(scenario)
        XCTAssertGreaterThan(witness.attempts, 0, scenario.rawValue)
        XCTAssertEqual(witness.requests, deniedTLS ? 0 : 1, scenario.rawValue)
        XCTAssertEqual(witness.proofs, witness.requests)
        if [Scenario.valid, .wrongLedger, .wrongSigner, .wrongDevice, .wrongWorkspace,
            .switched, .extra, .oversize].contains(scenario) {
            XCTAssertEqual(witness.sent, 1, scenario.rawValue)
        }
        XCTAssertEqual(witness.unexpected, 0)
        XCTAssertEqual(witness.devices, 0)
        XCTAssertEqual(witness.tasks, 0)
        XCTAssertEqual(try Data(contentsOf: file("ledger.db")), before)
        XCTAssertEqual(witness.digest, SHA256.hash(data: before).map { String(format: "%02x", $0) }.joined())
        print("Readiness \(scenario.rawValue) result=\(result) POST=\(witness.requests) proofs=\(witness.proofs) devices=\(witness.devices) tasks=\(witness.tasks)")
    }

    @MainActor
    func testRealReadinessOverPinnedHTTPS() async throws { try await probe(.valid) }

    @MainActor
    func testRejectCertificateBeforePosting() async throws {
        try await probe(.badPin)
        try await probe(.wrongCA)
        try await probe(.wrongSAN)
    }

    @MainActor
    func testRejectOtherLedgerAndSigningKeyOverValidTLS() async throws {
        try await probe(.wrongLedger)
        try await probe(.wrongSigner)
    }

    @MainActor
    func testRejectOtherDeviceAndWorkspaceOverValidTLS() async throws {
        try await probe(.wrongDevice)
        try await probe(.wrongWorkspace)
    }

    @MainActor
    func testSessionChangedWhileResponseWasPending() async throws { try await probe(.switched) }

    @MainActor
    func testDisconnectAndStalledBodyCannotVerify() async throws {
        try await probe(.disconnect)
        try await probe(.stall)
    }

    @MainActor
    func testNoRedirectOrExtraCapabilities() async throws {
        try await probe(.redirect)
        try await probe(.extra)
        try await probe(.oversize)
    }
}
