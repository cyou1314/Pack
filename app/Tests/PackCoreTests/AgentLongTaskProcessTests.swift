import Darwin
import Foundation
import XCTest
@testable import PackCore

// Disposable secrets only. No Keychain, network, App window or external provider.
private actor RestartSecrets: AgentSecretBackend {
    var values: [String: Data] = [:]
    func insert(account: String, secret: Data) { values[account] = secret }
    func replace(account: String, secret: Data) { values[account] = secret }
    func remove(account: String) { values[account] = nil }
    func read(account: String) throws -> Data {
        guard let data = values[account] else { throw AgentVaultError.missing }
        return data
    }
}

private enum RestartCase: String, CaseIterable {
    // Keep the in-flight SIGKILL case last so all other seed states reach disk.
    case committed, stale, rejected, failedCheckpoint, preparedOnly, missingRecord, rolledBack, interrupted

    var recoveredCopy: Bool { self == .missingRecord || self == .rolledBack }
}

private struct RestartTransport: AgentHTTPTransport {
    let directory: URL
    let scenario: RestartCase
    let seed: Bool

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        let payload = String(decoding: request.body, as: UTF8.self)
        let item = (1...3).first { payload.contains("SYNTHETIC-RESTART-\($0)") } ?? 0
        // Each invocation gets a new witness, even if the same request is replayed.
        let entry = directory.appendingPathComponent("call-\(UUID())")
        try Data(String(item).utf8).write(to: entry, options: .withoutOverwriting)
        guard item != 0 else { throw AgentProviderError.invalidHTTPResponse }
        if scenario == .rejected {
            return .init(statusCode: 401, headers: [:], body: Data("{}".utf8))
        }
        if seed && scenario == .failedCheckpoint && item == 1 {
            // The first real queue request reached the mock. Make only its checkpoint
            // directory unavailable: the journal, result store and ledger remain writable.
            let queue = directory.appendingPathComponent("LongTasks")
            try FileManager.default.moveItem(at: queue, to: directory.appendingPathComponent("saved-queue"))
            try Data("offline".utf8).write(to: queue, options: .withoutOverwriting)
        }
        if seed && scenario == .interrupted && item == 2 {
            // The journal and hold have been persisted. No response will reach Pack.
            try Data(String(getpid()).utf8).write(to: directory.appendingPathComponent("in-flight"),
                                                  options: .atomic)
            try await Task.sleep(for: .seconds(60))
            throw AgentProviderError.requestTimedOut
        }
        let body = """
        {"id":"mock-\(item)","status":"completed","model":"gpt-6.2-sol","service_tier":"default",
         "usage":{"input_tokens":10,"output_tokens":8},
         "output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Result \(item)"}]}]}
        """
        return .init(statusCode: 200, headers: ["x-request-id": "mock-\(item)"], body: Data(body.utf8))
    }
}

final class AgentLongTaskProcessTests: XCTestCase {
    private let fm = FileManager.default
    private let variable = "PACK_TEST_LONG_TASK_PROCESS"
    private let key = "synthetic-restart-token"

    private func directory(_ id: UUID) -> URL {
        fm.temporaryDirectory.appendingPathComponent("PackQueueRestart-\(id.uuidString)", isDirectory: true)
    }

    private func calls(_ root: URL) throws -> [Int] {
        try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("call-") }
            .map { try XCTUnwrap(Int(String(contentsOf: $0, encoding: .utf8))) }.sorted()
    }

    private func child(_ id: UUID, phase: String) async throws {
        let root = directory(id)
        let log = root.appendingPathComponent(phase + ".log")
        try Data().write(to: log, options: .withoutOverwriting)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        let child = Process()
        // Execute the existing XCTest binary directly, not swift test or a shell:
        // the process id must be the worker's, and SwiftPM may still hold its build lock.
        let runner = try XCTUnwrap(Bundle.main.executableURL)
        guard runner.lastPathComponent == "xctest" else {
            XCTFail("Expected the macOS XCTest runner, got \(runner.lastPathComponent)")
            throw AgentLongTaskError.stateChanged
        }
        child.executableURL = runner
        child.arguments = ["-XCTest", "PackCoreTests.AgentLongTaskProcessTests/testInterruptedBatchAcrossProcesses",
                           Bundle(for: AgentLongTaskProcessTests.self).bundleURL.path]
        var env = ProcessInfo.processInfo.environment
        env[variable] = id.uuidString
        env[variable + "_PHASE"] = phase
        env.removeValue(forKey: "XCTestConfigurationFilePath")
        child.environment = env
        child.standardOutput = output
        child.standardError = output
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        let work = root.appendingPathComponent("interrupted")
        let marker = work.appendingPathComponent("in-flight")
        var killed = false
        while child.isRunning {
            if phase == "seed", !killed, fm.fileExists(atPath: marker.path) {
                let pid = try String(contentsOf: marker, encoding: .utf8)
                guard pid == String(child.processIdentifier), child.isRunning else {
                    throw AgentLongTaskError.stateChanged
                }
                XCTAssertEqual(try calls(work), [1, 2])
                XCTAssertThrowsError(try AgentWorkspaceLease(directory: work)) {
                    XCTAssertEqual($0 as? AgentWorkspaceLeaseError, .alreadyOpen)
                }
                // Only our own Process handle is targeted, never a PID from disk.
                guard Darwin.kill(child.processIdentifier, SIGKILL) == 0 else {
                    throw AgentLongTaskError.stateChanged
                }
                killed = true
            }
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out in \(phase): \(try String(contentsOf: log, encoding: .utf8).suffix(2000))")
                throw AgentLongTaskError.stateChanged
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        child.waitUntilExit()
        let success = phase == "seed"
            ? killed && child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL
            : child.terminationStatus == 0 && child.terminationReason == .exit
        guard success else {
            let detail = try String(contentsOf: log, encoding: .utf8)
            XCTFail("Child \(phase) failed: \(detail.suffix(3000))")
            throw AgentLongTaskError.stateChanged
        }
        if phase != "seed" {
            // Also fail if an incorrect filter caused a successful but empty run.
            let witness = try String(contentsOf: root.appendingPathComponent(phase + ".ok"), encoding: .utf8)
            XCTAssertEqual(witness, String(child.processIdentifier))
        }
    }

    // Fork the *killed* worker's disk state, not a hand-authored queue. Both
    // copies have real delivery witnesses, the second hold and no second reply.
    private func forkInterrupted(_ root: URL, scenario: RestartCase) throws {
        let folder = root.appendingPathComponent(scenario.rawValue)
        try fm.copyItem(at: root.appendingPathComponent("interrupted"), to: folder)
        let file = folder.appendingPathComponent("agent-execution-journal.json")
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        var rows = try XCTUnwrap(document["records"] as? [[String: Any]])
        let indices = rows.indices.filter { rows[$0]["state"] as? String == "dispatching" }
        guard indices.count == 1, let i = indices.first else { throw AgentLongTaskError.stateChanged }
        if scenario == .missingRecord {
            rows.remove(at: i)
        } else {
            rows[i]["state"] = "prepared"
        }
        document["records"] = rows
        try JSONSerialization.data(withJSONObject: document).write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    func testInterruptedBatchAcrossProcesses() async throws {
        let env = ProcessInfo.processInfo.environment
        if let value = env[variable] {
            let id = try XCTUnwrap(UUID(uuidString: value))
            let phase = try XCTUnwrap(env[variable + "_PHASE"])
            let root = directory(id)
            guard ["seed", "recover", "verify"].contains(phase),
                  try String(contentsOf: root.appendingPathComponent("nonce"), encoding: .utf8) == value else {
                throw AgentLongTaskError.stateChanged
            }
            for scenario in RestartCase.allCases where phase != "seed" || !scenario.recoveredCopy {
                try await exercise(scenario, directory: root.appendingPathComponent(scenario.rawValue), phase: phase)
            }
            try Data(String(getpid()).utf8).write(to: root.appendingPathComponent(phase + ".ok"),
                                                  options: .withoutOverwriting)
            return
        }
        let id = UUID()
        let root = directory(id)
        try fm.createDirectory(at: root, withIntermediateDirectories: false,
                               attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: root) }
        try Data(id.uuidString.utf8).write(to: root.appendingPathComponent("nonce"))
        for phase in ["seed", "recover", "verify"] {
            try await child(id, phase: phase)
            for scenario in RestartCase.allCases where scenario.recoveredCopy {
                if phase == "seed" { try forkInterrupted(root, scenario: scenario) }
                XCTAssertEqual(try calls(root.appendingPathComponent(scenario.rawValue)), [1, 2])
            }
            let prepared = root.appendingPathComponent(RestartCase.preparedOnly.rawValue)
            XCTAssertEqual(try calls(prepared), phase == "seed" ? [] : [1, 2, 3])
            print("PASS orphan-hold: \(phase) · missing/stale [1, 2] · preflight \(try calls(prepared))")
            let checkpoint = root.appendingPathComponent(RestartCase.failedCheckpoint.rawValue)
            XCTAssertEqual(try calls(checkpoint), phase == "seed" ? [1] : [1, 2, 3])
            print("PASS long-task process: \(phase)")
            print("PASS checkpoint-recovery: \(phase) · calls \(try calls(checkpoint))")
        }
    }

    private func exercise(_ scenario: RestartCase, directory root: URL, phase: String) async throws {
        let seed = phase == "seed"
        if seed {
            try fm.createDirectory(at: root, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        }
        let lease = try AgentWorkspaceLease(directory: root)
        defer { withExtendedLifetime(lease) {} }
        let registry = try AgentRegistryStore(directory: root)
        let vault = AgentCredentialVault(backend: RestartSecrets())
        if seed {
            let id = UUID()
            let profile = AgentProfile(id: id, providerID: "openai", displayName: "Restart fixture",
                mode: .officialAPI, modelID: "gpt-6.2-sol",
                credentialReference: .forProfile(id: id, mode: .officialAPI),
                contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
            try await registry.provisionAPIProfile(profile, apiKey: key, vault: vault)
        }
        let profiles = await registry.list()
        guard profiles.count == 1, let profile = profiles.first else { throw AgentLongTaskError.storage }
        if !seed { try await vault.insert(key, for: profile) }
        let journal = try AgentExecutionJournal(directory: root)
        let client = AgentProviderClient(registry: registry, vault: vault, journal: journal,
            costLedger: try AgentCostLedger(directory: root),
            transport: RestartTransport(directory: root, scenario: scenario, seed: seed))
        if scenario == .failedCheckpoint && phase == "recover" {
            let path = root.appendingPathComponent("LongTasks")
            XCTAssertEqual(try Data(contentsOf: path), Data("offline".utf8))
            // A new process must not silently start an empty queue over the obstruction.
            XCTAssertThrowsError(try AgentLongTaskQueue(directory: root, registry: registry,
                                                       journal: journal, client: client))
            try fm.moveItem(at: path, to: root.appendingPathComponent("offline-witness"))
            try fm.moveItem(at: root.appendingPathComponent("saved-queue"), to: path)
            let files = try fm.contentsOfDirectory(at: path, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 1)
            let original = try XCTUnwrap(files.first)
            XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: root.appendingPathComponent("before")))
        }
        let queue = try AgentLongTaskQueue(directory: root, registry: registry, journal: journal, client: client)
        await queue.restore()
        if seed {
            let inputs = (1...3).map { AgentLongTaskInput(name: "\($0).md", text: "SYNTHETIC-RESTART-\($0)") }
            let review = try await queue.review(title: "Restart", instruction: "Read the synthetic source.",
                inputs: inputs, profileID: profile.id, budgetMicrosUSD: 5_000_000, hours: 2)
            let job = try await queue.approve(review)
            switch scenario {
            case .missingRecord, .rolledBack:
                throw AgentLongTaskError.stateChanged // forked by the parent only after SIGKILL
            case .preparedOnly:
                let first = review.job.steps[0]
                _ = try await journal.prepare(executionID: first.id, profileID: profile.id,
                    providerID: first.approval.providerID, modelID: first.approval.modelID,
                    requestFingerprint: first.approval.fingerprint, budgetScopeID: job)
            case .committed, .stale:
                // Simulate a saved response before the queue checkpoint using the
                // real adapter, result store and ledger. Only the stale scope differs.
                let first = review.job.steps[0]
                _ = try await client.sendApproved(first.request, profileID: profile.id, executionID: first.id,
                    budgetScopeID: scenario == .committed ? job : UUID(),
                    runBudgetLimitMicrosUSD: review.budgetMicrosUSD,
                    approvedTarget: first.approval, isLongTask: true, beforeDispatch: {})
            case .failedCheckpoint:
                let path = root.appendingPathComponent("LongTasks")
                    .appendingPathComponent(job.uuidString.lowercased() + ".json")
                try fm.copyItem(at: path, to: root.appendingPathComponent("before"))
                await queue.setOnline(true)
                await queue.waitForWorker()
                // Seed is intentionally killed later. Throw rather than relying on
                // the exit code of this worker to propagate any assertion failure.
                let initial = await queue.snapshots()
                let record = await journal.record(review.job.steps[0].id)
                let reservations = await queue.costs(jobID: job)
                guard initial.first?.phase == .blocked, initial.first?.completed == 0,
                      record?.state == .completed, record?.response?.text == "Result 1",
                      reservations.count == 1, reservations.first?.state == .settled,
                      reservations.first?.executionID == record?.executionID else {
                    throw AgentLongTaskError.stateChanged
                }
                await queue.setOnline(false)
                await queue.setOnline(true)
                await queue.waitForWorker()
                guard try calls(root) == [1] else { throw AgentLongTaskError.stateChanged }
            case .rejected, .interrupted:
                await queue.setOnline(true)
                await queue.waitForWorker()
                guard scenario == .rejected else { throw AgentLongTaskError.stateChanged }
            }
            return
        }

        let states = await queue.snapshots()
        XCTAssertEqual(states.count, 1)
        let job = try XCTUnwrap(states.first)
        let id = job.id
        guard job.items.count == 3 else { throw AgentLongTaskError.storage }
        let first = job.items[0].id
        let second = job.items[1].id
        if phase == "recover" {
            switch scenario {
            case .preparedOnly:
                let costs = await queue.costs(jobID: id)
                XCTAssertTrue(costs.isEmpty)
                XCTAssertTrue(job.waitingForNetwork)
                let sheet = try await queue.delivery(id)
                XCTAssertEqual(sheet.items.first?.evidence, .notSent)
            case .missingRecord, .rolledBack:
                XCTAssertEqual(job.phase, .needsReview)
                let saved = await journal.record(second)
                if scenario == .missingRecord {
                    XCTAssertNil(saved)
                } else {
                    XCTAssertEqual(saved?.state, .prepared)
                }
            case .committed, .failedCheckpoint:
                XCTAssertEqual(job.completed, 1)
                XCTAssertTrue(job.waitingForNetwork)
                let result = try await queue.result(jobID: id, stepID: first)
                XCTAssertEqual(result.text, "Result 1")
                if scenario == .failedCheckpoint {
                    let onDisk = try AgentLongTaskStore(root: root).load()
                    XCTAssertEqual(onDisk[id]?.steps.map(\.state), [.completed, .pending, .pending])
                    XCTAssertEqual(try calls(root), [1]) // repaired while still offline
                }
            case .stale:
                XCTAssertEqual(job.phase, .blocked)
                XCTAssertEqual(job.completed, 0)
            case .rejected:
                XCTAssertEqual(job.phase, .needsReview)
            case .interrupted:
                XCTAssertEqual(job.phase, .needsReview)
                XCTAssertEqual(job.completed, 1)
                let record = await journal.record(second)
                XCTAssertEqual(record?.state, .outcomeUnknown)
                XCTAssertEqual(record?.failureCode, "process_restarted_after_dispatch")
            }
        }
        await queue.setOnline(true)
        await queue.waitForWorker()
        if scenario.recoveredCopy {
            do {
                try await queue.resume(id)
                XCTFail("A reconnect or ordinary resume cannot authorize a second send")
            } catch AgentLongTaskError.stateChanged {}
            await queue.setOnline(false)
            await queue.setOnline(true)
            await queue.waitForWorker()
        }
        if phase == "recover" && scenario == .interrupted {
            XCTAssertEqual(try calls(root), [1, 2])
            let before = await queue.costs(jobID: id)
            let hold = try XCTUnwrap(before.first { $0.executionID == second })
            XCTAssertEqual(hold.state, .reserved)
            XCTAssertGreaterThan(hold.reservedMicrosUSD, 0)
            do {
                try await queue.resume(id)
                XCTFail("Must not resume an unacknowledged dispatch without review")
            } catch AgentLongTaskError.stateChanged {}
            try await queue.skipUncertain(id)
            try await queue.resume(id)
            await queue.waitForWorker()
            let after = await queue.costs(jobID: id)
            XCTAssertEqual(after.first { $0.executionID == second }, hold)
        }

        let snapshots = await queue.snapshots()
        let final = try XCTUnwrap(snapshots.first)
        let report = try await queue.report(id)
        let costs = await queue.costs(jobID: id)
        switch scenario {
        case .stale:
            XCTAssertEqual(final.phase, .blocked)
            XCTAssertTrue(costs.isEmpty)
            XCTAssertFalse(report.contains("Result 1"))
            XCTAssertEqual(try calls(root), [1])
        case .rejected:
            let record = await journal.record(first)
            XCTAssertEqual(record?.state, .rejected)
            XCTAssertEqual(final.phase, .needsReview)
            XCTAssertEqual(final.completed, 0)
            XCTAssertEqual(costs.map(\.state), [.unknown])
            XCTAssertEqual(try calls(root), [1])
        case .interrupted:
            XCTAssertEqual(final.phase, .finished)
            XCTAssertEqual(final.omitted, 1)
            XCTAssertEqual(final.completed, 2)
            XCTAssertEqual(costs.count, 3)
            XCTAssertEqual(costs.filter { $0.state == .settled }.count, 2)
            XCTAssertEqual(costs.first { $0.executionID == second }?.state, .reserved)
            XCTAssertTrue(report.contains("Result 1") && report.contains("Result 3"))
            XCTAssertTrue(report.contains("2. 2.md（需人工核对，已跳过）"))
            XCTAssertFalse(report.contains("Result 2"))
            XCTAssertEqual(try calls(root), [1, 2, 3])
        case .missingRecord, .rolledBack:
            XCTAssertEqual(final.phase, .needsReview)
            XCTAssertEqual(final.completed, 1)
            XCTAssertEqual(try calls(root), [1, 2])
            XCTAssertEqual(costs.count, 2)
            let hold = try XCTUnwrap(costs.first { $0.executionID == second })
            XCTAssertEqual(hold.state, .reserved)
            XCTAssertGreaterThan(hold.reservedMicrosUSD, 0)
            let sheet = try await queue.delivery(id)
            XCTAssertEqual(sheet.items.map(\.evidence), [.saved, .unverified, .notSent])
            XCTAssertEqual(sheet.items[1].heldMicrosUSD, hold.reservedMicrosUSD)
            XCTAssertTrue(report.contains("2. 2.md（尚无交付） · 记录缺失或不符，请人工核对"))
            XCTAssertFalse(report.contains("Result 2") || report.contains("Result 3"))
        case .committed, .failedCheckpoint, .preparedOnly:
            XCTAssertEqual(final.phase, .finished)
            XCTAssertEqual(final.completed, 3)
            XCTAssertEqual(costs.count, 3)
            XCTAssertEqual(costs.filter { $0.state == .settled }.count, 3)
            XCTAssertEqual(Set(costs.map(\.executionID)), Set(job.items.map(\.id)))
            XCTAssertFalse(report.contains("## 缺项"))
            XCTAssertEqual(try calls(root), [1, 2, 3])
        }
        let saved = root.appendingPathComponent("report.md")
        if phase == "recover" {
            try Data(report.utf8).write(to: saved, options: .withoutOverwriting)
        } else {
            XCTAssertEqual(try Data(contentsOf: saved), Data(report.utf8))
        }
    }
}
