#if DEBUG
import Foundation
import XCTest
@testable import PackCore

private struct NoStagingSecrets: AgentSecretBackend {
    // Satisfy profile provisioning without retaining a secret. Any read is a bug.
    func insert(account: String, secret: Data) {}
    func read(account: String) throws -> Data {
        XCTFail("Staging must never resolve a provider credential")
        throw AgentVaultError.missing
    }
    func replace(account: String, secret: Data) { XCTFail("Unexpected replacement") }
    func remove(account: String) {}
}

private struct DispatchHost: Sendable {
    let root: URL

    func invoke(_ slot: String, intent: AgentDispatchStagingIntent? = nil) async throws -> String {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = repo.appendingPathComponent("runtime/dispatch-authority/test_staging.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        process.arguments = ["python3", "-I", "-B", script.path, "--swift-fixture", root.path, slot]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        let bytes = try intent.map { try JSONEncoder().encode($0) } ?? Data()
        guard bytes.count <= 512 else { throw AgentProviderError.invalidRequest }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try input.fileHandleForWriting.write(contentsOf: bytes)
        try input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while process.isRunning {
            guard ContinuousClock.now < deadline else { throw AgentProviderError.requestTimedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard process.terminationStatus == 0 else { throw AgentProviderError.invalidHTTPResponse }
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }
}

private actor StagedClient: AgentDispatchStagingTransport {
    private let host: DispatchHost
    private let slot: String
    private(set) var outcomes: [String] = []

    init(host: DispatchHost, slot: String) {
        self.host = host
        self.slot = slot
    }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        XCTFail("No real or simulated HTTP fallback is permitted")
        throw AgentProviderError.invalidRequest
    }

    func stage(_ intent: AgentDispatchStagingIntent) async -> AgentDispatchStagingOutcome {
        do {
            let outcome = try await host.invoke(slot, intent: intent)
            outcomes.append(outcome)
            return AgentDispatchStagingOutcome(rawValue: outcome) ?? .unavailable
        } catch {
            XCTFail("Local dispatch host failed: \(error)")
            return .unavailable
        }
    }
}

final class WorkspaceAuthorityDispatchTests: XCTestCase {
    private func directory(_ prefix: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func open(_ directory: URL, transport: StagedClient, seed: UUID? = nil) async throws
        -> AgentLongTaskQueue {
        let registry = try AgentRegistryStore(directory: directory)
        let vault = AgentCredentialVault(backend: NoStagingSecrets())
        if let id = seed {
            let profile = AgentProfile(id: id, providerID: "openai", displayName: "Offline fixture",
                mode: .officialAPI, modelID: "gpt-6.2-sol",
                credentialReference: .forProfile(id: id, mode: .officialAPI),
                contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
            try await registry.provisionAPIProfile(profile, apiKey: "placeholder-never-stored", vault: vault)
        }
        let journal = try AgentExecutionJournal(directory: directory)
        let ledger = try AgentCostLedger(directory: directory)
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal,
                                         costLedger: ledger, transport: transport)
        let queue = try AgentLongTaskQueue(directory: directory, registry: registry, journal: journal,
                                           client: client)
        await queue.restore()
        return queue
    }

    func testActualQueueUsesSingleStagedEgressAndReopenCannotPromoteUnknown() async throws {
        let host = DispatchHost(root: try directory("PackDispatchHost-"))
        let profile = UUID()
        let a = StagedClient(host: host, slot: "a"), b = StagedClient(host: host, slot: "b")
        let first = try directory("PackStagedA-"), second = try directory("PackStagedB-")
        let left = try await open(first, transport: a, seed: profile)
        let right = try await open(second, transport: b, seed: profile)
        let review = try await left.review(title: "Offline twin", instruction: "Summarize.",
            inputs: [.init(name: "fixture", text: "PRIVATE-FIXTURE-BODY")],
            profileID: profile, budgetMicrosUSD: 5_000_000, hours: 2)
        let step = try XCTUnwrap(review.job.steps.first)
        let id = review.job.id
        // Trusted preparation happens once, before either queue is set online.
        let approved = AgentDispatchStagingIntent(origin: step.id, operation: id, profile: profile,
            fingerprint: step.approval.fingerprint, micros: step.reservedMicrosUSD)
        let ready = try await host.invoke("prepare", intent: approved)
        XCTAssertEqual(ready, "ready")
        // Deliberately collide two fresh queues on the same reviewed origin.
        // Not a restored job: the real import hard stop remains unconditional.
        _ = try await left.approve(review)
        _ = try await right.approve(review)
        await left.setOnline(true)
        await right.setOnline(true)
        await left.waitForWorker()
        await right.waitForWorker()

        for (root, wire) in [(first, a), (second, b)] {
            let queue = try await open(root, transport: wire)
            await queue.setOnline(true)
            await queue.waitForWorker()
            let delivery = try await queue.delivery(id)
            XCTAssertEqual(delivery.snapshot.phase, .needsReview)
            XCTAssertEqual(delivery.items.map(\.evidence), [.uncertain])
            XCTAssertEqual(delivery.items.first?.id, step.id)
            let rows = await queue.costs(jobID: id)
            XCTAssertEqual(rows.count, 1)
            XCTAssertEqual(rows.first?.state, .unknown)
            XCTAssertEqual(rows.first?.reservedMicrosUSD, step.reservedMicrosUSD)
            try await queue.finishPartial(id)
            let report = try await queue.report(id)
            XCTAssertTrue(report.contains("可能已提交"))
            XCTAssertFalse(report.contains("PRIVATE-FIXTURE-BODY"))
        }
        let leftOutcomes = await a.outcomes
        let rightOutcomes = await b.outcomes
        XCTAssertEqual((leftOutcomes + rightOutcomes).sorted(), ["blocked", "possible"])
        let proof = try await host.invoke("inspect")
        XCTAssertEqual(proof, "unknown-held-once")
        print("PASS staged queue: two clients, one host witness, unknown retained after reopen; no HTTP")
    }
}
#endif
