import Foundation
import Security
import XCTest
@testable import PackCore

private actor LongTaskSecrets: AgentSecretBackend {
    private var entries: [String: Data] = [:]
    private var lockedOnce = false
    private(set) var readCount = 0

    func lockNextRead() { lockedOnce = true }

    func insert(account: String, secret: Data) { entries[account] = secret }
    func read(account: String) throws -> Data {
        readCount += 1
        if lockedOnce {
            lockedOnce = false
            throw AgentVaultError.keychainFailure(errSecInteractionNotAllowed)
        }
        guard let secret = entries[account] else { throw AgentVaultError.missing }
        return secret
    }
    func replace(account: String, secret: Data) { entries[account] = secret }
    func remove(account: String) { entries.removeValue(forKey: account) }
}

private final class LongTaskClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_827_000_000)

    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) {
        lock.withLock { date = date.addingTimeInterval(seconds) }
    }
}

private actor LongTaskProvider: AgentHTTPTransport {
    let clock: LongTaskClock
    let simulatedDuration: TimeInterval
    let heldCall: Int?
    let uncertainCall: Int?
    let rejectedCall: Int?
    private(set) var calls: [String] = []
    private var released = false

    init(clock: LongTaskClock, simulatedDuration: TimeInterval = 0, heldCall: Int? = nil,
         uncertainCall: Int? = nil, rejectedCall: Int? = nil) {
        self.clock = clock
        self.simulatedDuration = simulatedDuration
        self.heldCall = heldCall
        self.uncertainCall = uncertainCall
        self.rejectedCall = rejectedCall
    }

    func release() { released = true }

    func send(_ request: AgentHTTPRequest) async throws -> AgentHTTPResponse {
        let call = calls.count + 1
        calls.append(String(decoding: request.body, as: UTF8.self))
        if call == heldCall {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while !released {
                guard ContinuousClock.now < deadline else { throw AgentProviderError.requestTimedOut }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        clock.advance(simulatedDuration)
        if call == uncertainCall { throw AgentProviderError.requestTimedOut }
        if call == rejectedCall { return .init(statusCode: 401, headers: [:], body: Data("{}".utf8)) }
        let json = """
        {"id":"fixture-\(call)","status":"completed","model":"gpt-6.2-sol","service_tier":"default",
         "usage":{"input_tokens":10,"output_tokens":8},
         "output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Result \(call)"}]}]}
        """
        return .init(statusCode: 200, headers: ["x-request-id": "fixture-\(call)"], body: Data(json.utf8))
    }
}

final class AgentLongTaskQueueTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let profile: AgentProfile
        let registry: AgentRegistryStore
        let vault: AgentCredentialVault
        let secrets: LongTaskSecrets
        let provider: LongTaskProvider
        let clock: LongTaskClock

        func workspace() throws -> (queue: AgentLongTaskQueue, journal: AgentExecutionJournal) {
            let journal = try AgentExecutionJournal(directory: root)
            let ledger = try AgentCostLedger(directory: root)
            let client = AgentProviderClient(registry: registry, vault: vault, journal: journal,
                                             costLedger: ledger, transport: provider)
            return (try AgentLongTaskQueue(directory: root, registry: registry, journal: journal,
                                           client: client, now: { clock.now() }), journal)
        }

        func review(_ queue: AgentLongTaskQueue, count: Int = 3, budget: Int64 = 5_000_000,
                    hours: Int = 8) async throws -> AgentLongTaskReview {
            let inputs = (1...count).map {
                AgentLongTaskInput(name: String(format: "Source-%02d.md", $0),
                                   text: String(format: "SYNTHETIC-ITEM-%02d", $0))
            }
            return try await queue.review(title: "Fixture document review", instruction: "Summarize the source.",
                inputs: inputs, profileID: profile.id, budgetMicrosUSD: budget, hours: hours)
        }
    }

    private func fixture(simulatedDuration: TimeInterval = 0, heldCall: Int? = nil,
                         uncertainCall: Int? = nil, rejectedCall: Int? = nil, id: UUID = UUID()) async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PackLongTask-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let registry = try AgentRegistryStore(directory: root)
        let secrets = LongTaskSecrets()
        let vault = AgentCredentialVault(backend: secrets)
        let profile = AgentProfile(id: id, providerID: "openai", displayName: "Long-task fixture",
            mode: .officialAPI, modelID: "gpt-6.2-sol",
            credentialReference: .forProfile(id: id, mode: .officialAPI),
            contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
        try await registry.provisionAPIProfile(profile, apiKey: "synthetic-long-task-key", vault: vault)
        let clock = LongTaskClock()
        let provider = LongTaskProvider(clock: clock, simulatedDuration: simulatedDuration,
                                        heldCall: heldCall, uncertainCall: uncertainCall, rejectedCall: rejectedCall)
        return .init(root: root, profile: profile, registry: registry, vault: vault, secrets: secrets,
                     provider: provider, clock: clock)
    }

    private func snapshot(_ queue: AgentLongTaskQueue) async throws -> AgentLongTaskSnapshot {
        let states = await queue.snapshots()
        XCTAssertEqual(states.count, 1)
        return try XCTUnwrap(states.first)
    }

    private func waitForCall(_ provider: LongTaskProvider, _ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        while await provider.calls.count < count {
            guard ContinuousClock.now < deadline else { throw AgentProviderError.requestTimedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Supply the packaged trial with a real, validated queue record instead
    /// of a Python imitation. The in-memory provider is never set online.
    func testPortableJournalJob() async throws {
        let profile = try XCTUnwrap(UUID(uuidString: "11111111-2222-3333-4444-555555555555"))
        let fixture = try await fixture(id: profile)
        let queue = try fixture.workspace().queue
        await queue.restore()
        let review = try await fixture.review(queue, count: 1)
        _ = try await queue.approve(review)
        let records = try AgentLongTaskStore(root: fixture.root).load()
        var saved = try XCTUnwrap(records[review.job.id])
        saved.retry = .init(stepID: saved.steps[0].id, attempt: 1, notBefore: saved.createdAt)
        XCTAssertTrue(try saved.isValid())
        let calls = await fixture.provider.calls
        XCTAssertTrue(calls.isEmpty)
        if let path = ProcessInfo.processInfo.environment["PACK_TEST_JOURNAL_OUTPUT"] {
            let destination = URL(fileURLWithPath: path, isDirectory: true)
            guard destination.lastPathComponent.hasPrefix("pack-trial-zero-cost-") else {
                throw AgentLongTaskError.storage
            }
            try JSONEncoder().encode(saved).write(to: destination.appendingPathComponent("queued.json"),
                                                  options: .withoutOverwriting)
        }
    }

    /// Real queue/journal/ledger on two packaged trial workspaces. The only
    /// transport and credentials supplied here are in-memory fixtures. Python
    /// runs each phase in a fresh process and checks the isolated witnesses.
    func testPackagedUncertainDispatchCopy() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["PACK_TEST_JOURNAL_ROOT"], let phase = env["PACK_TEST_UNCERTAIN_PHASE"] else {
            throw XCTSkip("requires two temporary packaged workspaces")
        }
        let root = URL(fileURLWithPath: folder, isDirectory: true)
        guard root.lastPathComponent.hasPrefix("pack-trial-zero-cost-"),
              phase == "source" || phase == "destination" else { throw AgentLongTaskError.storage }
        let source = phase == "source"
        let workspace = root.appendingPathComponent(source ? "uncertain-source" : "uncertain-destination",
                                                    isDirectory: true)
        let instance = try String(contentsOf: workspace.appendingPathComponent(".pack-trial-id"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard instance.utf8.count == 32 else { throw AgentLongTaskError.storage }
        let directory = workspace.appendingPathComponent("Agents", isDirectory: true)
        if source {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }

        let registry = try AgentRegistryStore(directory: directory)
        let secrets = LongTaskSecrets()
        let vault = AgentCredentialVault(backend: secrets)
        let clock = LongTaskClock()
        let provider = LongTaskProvider(clock: clock, uncertainCall: source ? 2 : nil)
        let profile: AgentProfile
        if source {
            let id = UUID()
            profile = AgentProfile(id: id, providerID: "openai", displayName: "Synthetic restored read-only",
                mode: .officialAPI, modelID: "gpt-6.2-sol", credentialReference: .forProfile(id: id, mode: .officialAPI),
                contextBoundary: .packWorkspace, memoryBoundary: .packManaged)
            try await registry.provisionAPIProfile(profile, apiKey: "synthetic-long-task-key", vault: vault)
        } else {
            let profiles = await registry.list()
            XCTAssertEqual(profiles.count, 1)
            profile = try XCTUnwrap(profiles.first)
            let onDisk = try AgentLongTaskStore(root: directory).load()
            XCTAssertEqual(onDisk.count, 1)
            let imported = try XCTUnwrap(onDisk.values.first)
            XCTAssertEqual(imported.requiresDispatchAuthority, true)
            XCTAssertEqual(imported.state, .paused)
            XCTAssertNil(imported.retry)
            // A deliberately usable, matching local fixture credential
            // cannot give this backup copy authority.
            try await vault.insert("synthetic-destination-local-key", for: profile)
        }
        let fixture = Fixture(root: directory, profile: profile, registry: registry,
                              vault: vault, secrets: secrets, provider: provider, clock: clock)
        let queue = try fixture.workspace().queue
        let readsBefore = await secrets.readCount
        await queue.restore()
        let jobID: UUID
        if source {
            jobID = try await queue.approve(fixture.review(queue))
            await queue.setOnline(true)
            await queue.waitForWorker()
        } else {
            let restoredSnapshot = try await snapshot(queue)
            jobID = restoredSnapshot.id
            await queue.setOnline(true)
            let attempts: [(Int64?, Bool)] = [(nil, false), (nil, true), (7_000_000, true)]
            for (budget, renew) in attempts {
                do {
                    try await queue.resume(jobID, newBudget: budget, renewDeadline: renew)
                    XCTFail("Restoring data must not restore dispatch permission")
                } catch is WorkspaceDispatchEscrow.RestoredTaskBlocked {}
            }
            await queue.waitForWorker()
        }
        let delivery = try await queue.delivery(jobID)
        // Import initializes paused; local startup projects the existing
        // unknown journal event into needsReview, not dispatch permission.
        XCTAssertEqual(delivery.snapshot.phase, .needsReview)
        XCTAssertEqual(delivery.snapshot.restoredReadOnly, !source)
        XCTAssertEqual(delivery.items.map(\.evidence), source ? [.saved, .uncertain, .notSent] :
                                                              [.saved, .uncertain, .unverified])
        guard delivery.items.count == 3 else { throw AgentLongTaskError.storage }
        let reservations = await queue.costs(jobID: jobID)
        let hold = try XCTUnwrap(reservations.first { $0.executionID == delivery.items[1].id })
        XCTAssertEqual(hold.state, .unknown)
        XCTAssertGreaterThan(hold.reservedMicrosUSD, 0)
        XCTAssertEqual(delivery.items[1].heldMicrosUSD, hold.reservedMicrosUSD)
        XCTAssertNil(delivery.items[2].heldMicrosUSD)
        let report = try await queue.report(jobID)
        XCTAssertTrue(report.contains("Result 1"))
        XCTAssertTrue(report.contains("可能已提交，费用待核"))
        if !source {
            XCTAssertTrue(delivery.next.contains("不能续跑"))
            XCTAssertFalse(report.contains("尚未发送"))
        }

        let calls = await provider.calls
        let ordinals = calls.compactMap { body in
            (1...3).first { body.contains(String(format: "SYNTHETIC-ITEM-%02d", $0)) }
        }
        let readsAfter = await secrets.readCount
        let reads = readsAfter - readsBefore
        XCTAssertEqual(ordinals.count, calls.count)
        XCTAssertEqual(ordinals, source ? [1, 2] : [])
        if !source { XCTAssertEqual(reads, 0) }
        struct Witness: Encodable {
            let workspace: String
            let job: UUID
            let steps: [UUID]
            let ordinals: [Int]
            let keyReads: Int
            let heldMicros: Int64
        }
        let witness = Witness(workspace: instance, job: jobID, steps: delivery.items.map(\.id),
                              ordinals: ordinals, keyReads: reads, heldMicros: hold.reservedMicrosUSD)
        try JSONEncoder().encode(witness).write(to: root.appendingPathComponent("uncertain-" + phase + ".json"),
                                               options: .withoutOverwriting)
    }

    func testImportedPaidQueueCannotResumeEvenWithCredentialsOrAnEmptyCheckpoint() async throws {
        let fixture = try await fixture(heldCall: 1)
        let original = try fixture.workspace().queue
        await original.restore()
        let id = try await original.approve(fixture.review(original))
        await original.setOnline(true)
        try await waitForCall(fixture.provider, 1)
        await original.setOnline(false)
        await fixture.provider.release()
        await original.waitForWorker()
        let files = try AgentLongTaskStore(root: fixture.root)
        let jobs = try files.load()
        var imported = try XCTUnwrap(jobs[id])
        XCTAssertNil(imported.requiresDispatchAuthority)
        XCTAssertEqual(imported.steps.map(\.state), [.completed, .pending, .pending])
        let origin = imported.steps[1].id

        // Match the Hub projection: it knows nothing about post-backup
        // activity on the source. The current profile/key are fully usable.
        imported.requiresDispatchAuthority = true
        XCTAssertFalse(try imported.isValid()) // A queued import must never be loaded.
        imported.state = .paused
        imported.retry = nil
        XCTAssertTrue(try imported.isValid())
        try files.save(imported, existingCount: jobs.count, replacing: true)
        let restored = try fixture.workspace().queue
        await restored.restore()
        await restored.setOnline(true)
        for renew in [false, true] {
            do {
                try await restored.resume(id, renewDeadline: renew)
                XCTFail("Local credentials are not authority for a restored operation")
            } catch is WorkspaceDispatchEscrow.RestoredTaskBlocked {}
        }
        await restored.waitForWorker()
        let delivery = try await restored.delivery(id)
        XCTAssertTrue(delivery.snapshot.restoredReadOnly)
        XCTAssertEqual(delivery.items[1].id, origin)
        XCTAssertEqual(delivery.items.map(\.evidence), [.saved, .unverified, .unverified])
        XCTAssertTrue(delivery.next.contains("不能续跑"))
        try await restored.finishPartial(id)
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let report = try await reopened.report(id)
        XCTAssertTrue(report.contains("Result 1"))
        XCTAssertFalse(report.contains("尚未发送"))
        let final = try await reopened.delivery(id)
        XCTAssertEqual(final.snapshot.phase, .finished)
        XCTAssertEqual(final.items[1].id, origin)
        let calls = await fixture.provider.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testFiftyItemsOverEightSimulatedHoursResumeAfterOfflineAndReopen() async throws {
        let fixture = try await fixture(simulatedDuration: 600, heldCall: 20)
        let original = try fixture.workspace().queue
        await original.restore()
        let review = try await fixture.review(original, count: 50, hours: 24)
        let id = try await original.approve(review)
        let duplicate = try await original.approve(review)
        XCTAssertEqual(duplicate, id)
        let beforeConnection = await fixture.provider.calls
        XCTAssertTrue(beforeConnection.isEmpty)
        await original.setOnline(true)
        try await waitForCall(fixture.provider, 20)
        await original.setOnline(false)
        await fixture.provider.release()
        await original.waitForWorker()
        let midway = try await snapshot(original)
        XCTAssertEqual(midway.completed, 20)
        XCTAssertTrue(midway.waitingForNetwork)
        let partial = try await original.report(id)
        XCTAssertTrue(partial.contains("Result 20"))
        XCTAssertTrue(partial.contains("## 缺项"))
        XCTAssertTrue(partial.contains("第 21 项等待联网"))

        // Simulate a restart with the same private journal, ledger and queue.
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        let offlineAfterReopen = try await snapshot(reopened)
        XCTAssertEqual(offlineAfterReopen.id, id)
        XCTAssertEqual(offlineAfterReopen.completed, 20)
        XCTAssertTrue(offlineAfterReopen.waitingForNetwork)
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let final = try await snapshot(reopened)
        XCTAssertEqual(final.phase, .finished)
        XCTAssertEqual(final.completed, 50)
        XCTAssertEqual(fixture.clock.now().timeIntervalSince(final.deadline.addingTimeInterval(-24 * 3600)), 30_000)
        let report = try await reopened.report(id)
        XCTAssertTrue(report.contains("## 50. Source-50.md\n\nResult 50"))
        XCTAssertFalse(report.contains("## 缺项"))
        let calls = await fixture.provider.calls
        XCTAssertEqual(calls.count, 50)
        for number in 1...50 {
            let marker = String(format: "SYNTHETIC-ITEM-%02d", number)
            XCTAssertEqual(calls.filter { $0.contains(marker) }.count, 1)
        }
        let finalReopen = try fixture.workspace().queue
        await finalReopen.restore()
        await finalReopen.setOnline(true)
        await finalReopen.waitForWorker()
        let reportAfterReopen = try await finalReopen.report(id)
        XCTAssertEqual(reportAfterReopen, report)
        let finalCalls = await fixture.provider.calls
        XCTAssertEqual(finalCalls.count, 50)
    }

    func testBudgetPausesBeforeDispatchAndSameTaskResumesAfterExplicitIncrease() async throws {
        let fixture = try await fixture()
        let queue = try fixture.workspace().queue
        await queue.restore()
        let estimate = try await fixture.review(queue)
        let review = try await fixture.review(queue, budget: estimate.largestReservation)
        let id = try await queue.approve(review)
        await queue.setOnline(true)
        await queue.waitForWorker()
        let paused = try await snapshot(queue)
        XCTAssertEqual(paused.phase, .budget)
        XCTAssertEqual(paused.completed, 1)
        let waiting = try await queue.delivery(id)
        XCTAssertEqual(waiting.items.map(\.evidence), [.saved, .notSent, .notSent])
        XCTAssertTrue(waiting.next.contains("第 2 项等待重新批准预算"))
        let firstCosts = await queue.costs(jobID: id)
        XCTAssertEqual(firstCosts.count, 1)
        XCTAssertEqual(firstCosts.first?.state, .settled)
        let firstCalls = await fixture.provider.calls
        XCTAssertEqual(firstCalls.count, 1)

        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let afterRestart = try await snapshot(reopened)
        XCTAssertEqual(afterRestart.phase, .budget)
        do {
            try await reopened.resume(id, newBudget: 5_000_001)
            XCTFail("The task cannot widen the configured profile cap")
        } catch AgentLongTaskError.budgetOutsideProfile {}
        try await reopened.resume(id, newBudget: estimate.totalReservation)
        await reopened.waitForWorker()
        let completed = try await snapshot(reopened)
        XCTAssertEqual(completed.id, id)
        XCTAssertEqual(completed.completed, 3)
        let finalCosts = await reopened.costs(jobID: id)
        XCTAssertEqual(finalCosts.count, 3)
        XCTAssertTrue(finalCosts.contains { $0.executionID == firstCosts.first?.executionID })
        let finalCalls = await fixture.provider.calls
        XCTAssertEqual(finalCalls.count, 3)
    }

    func testDeliveryFinishesWithoutSkippingAndRetainsUnconfirmedHoldAcrossReopen() async throws {
        let fixture = try await fixture(uncertainCall: 2)
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue))
        await queue.setOnline(true)
        await queue.waitForWorker()

        let sheet = try await queue.delivery(id)
        XCTAssertEqual(sheet.snapshot.phase, .needsReview)
        XCTAssertEqual(sheet.items.map(\.evidence), [.saved, .uncertain, .notSent])
        XCTAssertEqual(sheet.summary, "已保存 1 / 3 · 待核对 1 · 尚未发送 1")
        XCTAssertTrue(sheet.next.contains("第 2 项待核对"))
        let costs = await queue.costs(jobID: id)
        let hold = try XCTUnwrap(costs.first { $0.executionID == sheet.items[1].id })
        XCTAssertEqual(hold.state, .unknown)
        XCTAssertGreaterThan(hold.reservedMicrosUSD, 0)
        XCTAssertEqual(sheet.items[1].heldMicrosUSD, hold.reservedMicrosUSD)
        XCTAssertNil(sheet.items[2].heldMicrosUSD)

        // End directly from "needs review" without disguising a timeout as an omission.
        try await queue.finishPartial(id)
        let before = try await queue.report(id)
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let final = try await reopened.delivery(id)
        XCTAssertEqual(final.snapshot.phase, .finished)
        XCTAssertEqual(final.snapshot.omitted, 0)
        XCTAssertEqual(final.items.map(\.evidence), [.saved, .uncertain, .notSent])
        XCTAssertEqual(final.summary, sheet.summary)
        XCTAssertTrue(final.next.contains("任务已结束，不会续跑"))
        let report = try await reopened.report(id)
        XCTAssertEqual(before, report)
        XCTAssertTrue(report.hasPrefix("# 任务交付单 · Fixture document review"))
        XCTAssertTrue(report.contains(final.summary) && report.contains(final.next) && report.contains(final.budget))
        XCTAssertTrue(report.contains("## 1. Source-01.md\n\nResult 1"))
        XCTAssertTrue(report.contains("2. Source-02.md（尚无交付） · 可能已提交，费用待核；不会重发 · 本机预留 $"))
        XCTAssertTrue(report.contains("3. Source-03.md（尚无交付） · 尚未发送\n"))
        XCTAssertTrue(report.contains("不代表扣款"))
        for token in ["Result 2", "Result 3", "SYNTHETIC-ITEM", "synthetic-long-task-key",
                      "Summarize the source.", "fixture-1", hold.executionID.uuidString] {
            XCTAssertFalse(report.contains(token))
        }
        let remaining = await reopened.costs(jobID: id)
        XCTAssertEqual(remaining.first { $0.executionID == hold.executionID }, hold)
        let calls = await fixture.provider.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertTrue(calls.first?.contains("SYNTHETIC-ITEM-01") == true)
        XCTAssertTrue(calls.last?.contains("SYNTHETIC-ITEM-02") == true)
        XCTAssertFalse(calls.contains { $0.contains("SYNTHETIC-ITEM-03") })
    }

    func testDeliveryWithNoResultsDoesNotTreatRejectionAsPaymentOrSuccess() async throws {
        let fixture = try await fixture(rejectedCall: 1)
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue, count: 2))
        await queue.setOnline(true)
        await queue.waitForWorker()
        let sheet = try await queue.delivery(id)
        XCTAssertEqual(sheet.snapshot.phase, .needsReview)
        XCTAssertEqual(sheet.items.map(\.evidence), [.rejected, .notSent])
        XCTAssertNotNil(sheet.items[0].heldMicrosUSD)
        let report = try await queue.report(id)
        XCTAssertTrue(report.contains("请求或响应被拒绝；不会重发，请核对账单"))
        XCTAssertTrue(report.contains("暂无回执估算") && report.contains("不代表扣款"))
        XCTAssertFalse(report.contains("已扣费") || report.contains("Result "))
        let calls = await fixture.provider.calls
        XCTAssertEqual(calls.count, 1)
    }

    func testDeliverySeparatesCancellationFromForeignCheckpointWithoutDispatch() async throws {
        let fixture = try await fixture()
        let workspace = try fixture.workspace()
        await workspace.queue.restore()
        let review = try await fixture.review(workspace.queue)
        let id = try await workspace.queue.approve(review)
        for (index, step) in review.job.steps.prefix(2).enumerated() {
            _ = try await workspace.journal.prepare(executionID: step.id, profileID: fixture.profile.id,
                providerID: step.approval.providerID, modelID: step.approval.modelID,
                requestFingerprint: step.approval.fingerprint, budgetScopeID: index == 0 ? id : UUID())
            try await workspace.journal.cancelBeforeDispatch(step.id)
        }
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        let sheet = try await reopened.delivery(id)
        XCTAssertEqual(sheet.items.map(\.evidence), [.cancelled, .unverified, .notSent])
        XCTAssertTrue(sheet.summary.contains("发送前取消 1"))
        XCTAssertEqual(sheet.next, "第 1 项发送前已取消。可跳过这一项或结束任务。")
        let report = try await reopened.report(id)
        XCTAssertTrue(report.contains("1. Source-01.md（尚无交付） · 发送前已取消"))
        XCTAssertTrue(report.contains("2. Source-02.md（尚无交付） · 记录缺失或不符，请人工核对"))
        XCTAssertFalse(report.contains("未结算预留") || report.contains("可能已提交"))
        XCTAssertFalse(report.contains("账单"))
        try await reopened.skipUncertain(id)
        let skipped = try await reopened.report(id)
        XCTAssertTrue(skipped.contains("1. Source-01.md（已跳过） · 发送前已取消"))
        XCTAssertFalse(skipped.contains("第 1 项已跳过，费用仍待核"))
        XCTAssertFalse(skipped.contains("可从第 2 项继续"))
        let calls = await fixture.provider.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testUncertainDispatchIsNeverRepeatedAndCanBeListedAsMissing() async throws {
        let fixture = try await fixture(uncertainCall: 2)
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue))
        await queue.setOnline(true)
        await queue.waitForWorker()
        let stopped = try await snapshot(queue)
        XCTAssertEqual(stopped.phase, .needsReview)
        XCTAssertEqual(stopped.completed, 1)
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let prior = await fixture.provider.calls
        XCTAssertEqual(prior.count, 2)
        let reserved = await reopened.costs(jobID: id)
        XCTAssertEqual(reserved.filter { $0.state == .unknown }.count, 1)
        try await reopened.skipUncertain(id)
        let skipped = try await reopened.delivery(id)
        XCTAssertEqual(skipped.snapshot.phase, .paused)
        XCTAssertTrue(skipped.next.contains("从第 3 项继续") && skipped.next.contains("可能产生费用"))
        XCTAssertEqual(skipped.items.map(\.evidence), [.saved, .uncertain, .notSent])
        XCTAssertTrue(skipped.next.contains("第 2 项已跳过，费用仍待核"))
        XCTAssertTrue(skipped.next.contains("查服务商记录和账单") && skipped.next.contains("不要重发该项"))
        XCTAssertTrue(skipped.next.contains("从第 3 项继续（尚未发送）"))
        let afterSkip = try fixture.workspace().queue
        await afterSkip.restore()
        let restoredSheet = try await afterSkip.delivery(id)
        XCTAssertEqual(restoredSheet.next, skipped.next)
        let exported = try await afterSkip.report(id)
        XCTAssertTrue(exported.contains(skipped.next))
        let beforeResumeCalls = await fixture.provider.calls
        XCTAssertEqual(beforeResumeCalls, prior)
        let beforeResumeCosts = await afterSkip.costs(jobID: id)
        XCTAssertEqual(beforeResumeCosts.filter { $0.state == .unknown }.count, 1)
        try await reopened.resume(id)
        await reopened.waitForWorker()
        let final = try await snapshot(reopened)
        XCTAssertEqual(final.phase, .finished)
        XCTAssertEqual(final.completed, 2)
        XCTAssertEqual(final.omitted, 1)
        let report = try await reopened.report(id)
        XCTAssertTrue(report.contains("Source-02.md（需人工核对，已跳过） · 可能已提交，费用待核；不会重发"))
        let completedSheet = try await reopened.delivery(id)
        XCTAssertEqual(completedSheet.items.map(\.evidence), [.saved, .uncertain, .saved])
        let calls = await fixture.provider.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.filter { $0.contains("SYNTHETIC-ITEM-02") }.count, 1)
    }

    func testPauseDrainsCurrentItemAndStaysPausedAcrossReopen() async throws {
        let fixture = try await fixture(heldCall: 1)
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue))
        await queue.setOnline(true)
        try await waitForCall(fixture.provider, 1)
        try await queue.pause(id)
        let inflight = try await queue.delivery(id)
        XCTAssertEqual(inflight.items.map(\.evidence), [.active, .notSent, .notSent])
        XCTAssertTrue(inflight.next.contains("第 1 项正在处理"))
        await fixture.provider.release()
        await queue.waitForWorker()
        let paused = try await snapshot(queue)
        XCTAssertEqual(paused.phase, .paused)
        XCTAssertEqual(paused.completed, 1)
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let calls = await fixture.provider.calls
        XCTAssertEqual(calls.count, 1)
        try await reopened.finishPartial(id)
        let report = try await reopened.report(id)
        XCTAssertTrue(report.contains("Result 1"))
        XCTAssertTrue(report.contains("Source-02.md（尚无交付）"))
    }

    func testPreDispatchKeychainBackoffSurvivesReopen() async throws {
        let fixture = try await fixture()
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue, count: 1))
        await fixture.secrets.lockNextRead()
        await queue.setOnline(true)
        await queue.waitForWorker()
        let waiting = try await snapshot(queue)
        XCTAssertEqual(waiting.retryAfter, fixture.clock.now().addingTimeInterval(5))
        let zero = await fixture.provider.calls
        XCTAssertTrue(zero.isEmpty)
        await queue.setOnline(false)

        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let restored = try await snapshot(reopened)
        XCTAssertEqual(restored.id, id)
        XCTAssertEqual(restored.retryAfter, waiting.retryAfter)
        await reopened.setOnline(false)
        fixture.clock.advance(5)
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let finished = try await snapshot(reopened)
        XCTAssertEqual(finished.phase, .finished)
        let sent = await fixture.provider.calls
        XCTAssertEqual(sent.count, 1)
    }

    func testSavedResponseRepairsMissingCheckpointWhileOfflineAndExpiryNeedsApproval() async throws {
        let fixture = try await fixture()
        let workspace = try fixture.workspace()
        await workspace.queue.restore()
        let review = try await fixture.review(workspace.queue, hours: 2)
        let id = try await workspace.queue.approve(review)
        let step = try XCTUnwrap(review.job.steps.first)
        _ = try await workspace.journal.prepare(executionID: step.id, profileID: fixture.profile.id,
            providerID: step.approval.providerID, modelID: step.approval.modelID,
            requestFingerprint: step.approval.fingerprint, budgetScopeID: id)
        try await workspace.journal.markDispatching(step.id)
        try await workspace.journal.markCompleted(step.id, response: .init(providerID: step.approval.providerID,
            modelID: step.approval.modelID, text: "Before crash", inputTokens: 9, outputTokens: 8,
            requestID: "committed-before-crash"))
        fixture.clock.advance(2 * 3600 + 1)

        let reopened = try fixture.workspace().queue
        await reopened.restore()
        let offline = try await snapshot(reopened)
        XCTAssertEqual(offline.completed, 1)
        let recovered = try await reopened.result(jobID: id, stepID: step.id)
        XCTAssertEqual(recovered.text, "Before crash")
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let expired = try await snapshot(reopened)
        XCTAssertEqual(expired.phase, .expired)
        let zero = await fixture.provider.calls
        XCTAssertTrue(zero.isEmpty)
        try await reopened.resume(id, renewDeadline: true)
        await reopened.waitForWorker()
        let later = await fixture.provider.calls
        XCTAssertEqual(later.count, 2)
        XCTAssertFalse(later.contains { $0.contains("SYNTHETIC-ITEM-01") })
    }

    private func resultFile(_ root: URL, _ step: UUID) -> URL {
        root.appendingPathComponent("ExecutionResults", isDirectory: true)
            .appendingPathComponent(step.uuidString.lowercased() + ".json")
    }

    /// The result store only reads private, owner-owned regular files.
    private func writeResult(_ data: Data, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        guard FileManager.default.createFile(atPath: url.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw AgentLongTaskError.storage
        }
    }

    /// Result integrity: a completed step counts as saved only while its
    /// stored body still reads back and verifies for this task. Deleting one
    /// synthetic result downgrades that item alone, refuses a complete export
    /// and recovers once the original bytes return — without any new
    /// dispatch, charge or write to the original records.
    func testDeletedResultIsNotCountedAsSavedAndBlocksCompleteExportUntilRestored() async throws {
        let fixture = try await fixture()
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue, count: 2))
        await queue.setOnline(true)
        await queue.waitForWorker()

        // A. Two intact results: saved 2/2 and a normal export.
        let intact = try await queue.delivery(id)
        XCTAssertEqual(intact.items.map(\.evidence), [.saved, .saved])
        XCTAssertEqual(intact.summary, "已保存 2 / 2")
        XCTAssertTrue(intact.next.contains("全部结果已记录"))
        let complete = try await queue.report(id)
        XCTAssertTrue(complete.contains("## 1. Source-01.md\n\nResult 1"))
        XCTAssertTrue(complete.contains("## 2. Source-02.md\n\nResult 2"))
        XCTAssertFalse(complete.contains("## 缺项"))

        let first = intact.items[0].id
        let second = intact.items[1].id
        let firstFile = resultFile(fixture.root, first)
        let secondFile = resultFile(fixture.root, second)
        let originalSecond = try Data(contentsOf: secondFile)
        let firstBytes = try Data(contentsOf: firstFile)
        let journal = fixture.root.appendingPathComponent("agent-execution-journal.json")
        let jobFile = fixture.root.appendingPathComponent("LongTasks", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased() + ".json")
        let ledger = fixture.root.appendingPathComponent("agent-cost-ledger.json")
        let journalBytes = try Data(contentsOf: journal)
        let jobBytes = try Data(contentsOf: jobFile)
        let ledgerBytes = try Data(contentsOf: ledger)
        let costsBefore = await queue.costs(jobID: id)
        let callsBefore = await fixture.provider.calls
        let readsBefore = await fixture.secrets.readCount
        XCTAssertEqual(callsBefore.count, 2)

        // B. Delete one synthetic result: a live re-read already sees it, and
        // the same judgement must survive a restart and a fresh read.
        try FileManager.default.removeItem(at: secondFile)
        let live = try await queue.delivery(id)
        XCTAssertEqual(live.items.map(\.evidence), [.saved, .resultUnavailable])
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let deleted = try await reopened.delivery(id)
        XCTAssertEqual(deleted.items.map(\.evidence), [.saved, .resultUnavailable])
        XCTAssertEqual(deleted.summary, "已保存 1 / 2 · 成果缺失 1")
        XCTAssertFalse(deleted.next.contains("全部结果已记录"))
        XCTAssertTrue(deleted.next.contains("第 2 项") && deleted.next.contains("成果缺失或损坏"))
        XCTAssertTrue(deleted.items[1].detail.contains("成果缺失或损坏"))
        XCTAssertEqual(deleted.snapshot.completed, 2) // The queue record itself is untouched.

        // D. The intact result stays independently viewable.
        let readable = try await reopened.result(jobID: id, stepID: first)
        XCTAssertEqual(readable.text, "Result 1")
        do {
            _ = try await reopened.result(jobID: id, stepID: second)
            XCTFail("A deleted result must not be readable")
        } catch AgentLongTaskError.checkpointUnavailable {}

        // E. A missing result refuses the complete report.
        do {
            _ = try await reopened.report(id)
            XCTFail("A missing result must block the complete report")
        } catch AgentLongTaskError.checkpointUnavailable {}

        // F. Restore the original synthetic bytes.
        try writeResult(originalSecond, to: secondFile)
        let repaired = try fixture.workspace().queue
        await repaired.restore()
        await repaired.setOnline(true)
        await repaired.waitForWorker()
        let restored = try await repaired.delivery(id)
        XCTAssertEqual(restored.items.map(\.evidence), [.saved, .saved])
        XCTAssertEqual(restored.summary, "已保存 2 / 2")
        XCTAssertTrue(restored.next.contains("全部结果已记录"))
        let repairedReport = try await repaired.report(id)
        XCTAssertEqual(repairedReport, complete)
        XCTAssertEqual(try Data(contentsOf: secondFile), originalSecond) // Never rewritten by a read.

        // G. No new call, credential read, charge or record write happened.
        let callsAfter = await fixture.provider.calls
        let readsAfter = await fixture.secrets.readCount
        let costsAfter = await repaired.costs(jobID: id)
        XCTAssertEqual(callsAfter, callsBefore)
        XCTAssertEqual(readsAfter, readsBefore)
        XCTAssertEqual(costsAfter.sorted { $0.executionID.uuidString < $1.executionID.uuidString },
                       costsBefore.sorted { $0.executionID.uuidString < $1.executionID.uuidString })
        XCTAssertEqual(try Data(contentsOf: journal), journalBytes)
        XCTAssertEqual(try Data(contentsOf: jobFile), jobBytes)
        XCTAssertEqual(try Data(contentsOf: ledger), ledgerBytes)
        XCTAssertEqual(try Data(contentsOf: firstFile), firstBytes)
    }

    /// A replaced or corrupt body fails the existing integrity check, so the
    /// item is not counted as saved, the intact sibling stays viewable and a
    /// complete export is refused until the original bytes are back.
    func testReplacedResultBodyFailsIntegrityAndIsNotCountedAsSaved() async throws {
        let fixture = try await fixture()
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue, count: 2))
        await queue.setOnline(true)
        await queue.waitForWorker()
        let intact = try await queue.delivery(id)
        XCTAssertEqual(intact.summary, "已保存 2 / 2")
        let complete = try await queue.report(id)

        let first = intact.items[0].id
        let second = intact.items[1].id
        let firstFile = resultFile(fixture.root, first)
        let secondFile = resultFile(fixture.root, second)
        let originalSecond = try Data(contentsOf: secondFile)
        let stored = try JSONDecoder().decode(AgentExecutionStoredResponse.self, from: originalSecond)
        let firstBytes = try Data(contentsOf: firstFile)
        let journal = fixture.root.appendingPathComponent("agent-execution-journal.json")
        let jobFile = fixture.root.appendingPathComponent("LongTasks", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased() + ".json")
        let ledger = fixture.root.appendingPathComponent("agent-cost-ledger.json")
        let journalBytes = try Data(contentsOf: journal)
        let jobBytes = try Data(contentsOf: jobFile)
        let ledgerBytes = try Data(contentsOf: ledger)
        let costsBefore = await queue.costs(jobID: id)
        let callsBefore = await fixture.provider.calls
        let readsBefore = await fixture.secrets.readCount
        XCTAssertEqual(callsBefore.count, 2)

        // C. Same shape and identifiers, different body text.
        let tampered = try JSONEncoder().encode(AgentExecutionStoredResponse(
            providerID: stored.providerID, modelID: stored.modelID, text: "TAMPERED RESULT",
            inputTokens: stored.inputTokens, outputTokens: stored.outputTokens,
            requestID: stored.requestID, reportedModelID: stored.reportedModelID))
        try writeResult(tampered, to: secondFile)
        let reopened = try fixture.workspace().queue
        await reopened.restore()
        await reopened.setOnline(true)
        await reopened.waitForWorker()
        let replaced = try await reopened.delivery(id)
        XCTAssertEqual(replaced.items.map(\.evidence), [.saved, .resultUnavailable])
        XCTAssertEqual(replaced.summary, "已保存 1 / 2 · 成果缺失 1")
        XCTAssertFalse(replaced.next.contains("全部结果已记录"))
        XCTAssertTrue(replaced.items[1].detail.contains("成果缺失或损坏"))

        // D. The other result is still viewable on its own.
        let readable = try await reopened.result(jobID: id, stepID: first)
        XCTAssertEqual(readable.text, "Result 1")
        do {
            _ = try await reopened.result(jobID: id, stepID: second)
            XCTFail("A replaced result must not be readable")
        } catch AgentLongTaskError.checkpointUnavailable {}

        // E. No complete export while a result fails verification.
        do {
            _ = try await reopened.report(id)
            XCTFail("A replaced result must block the complete report")
        } catch AgentLongTaskError.checkpointUnavailable {}

        // Truncated bytes are equally not a saved result.
        try writeResult(Data("{\"text\":".utf8), to: secondFile)
        let corrupt = try await reopened.delivery(id)
        XCTAssertEqual(corrupt.items.map(\.evidence), [.saved, .resultUnavailable])
        XCTAssertEqual(corrupt.summary, "已保存 1 / 2 · 成果缺失 1")
        do {
            _ = try await reopened.report(id)
            XCTFail("A corrupt result must block the complete report")
        } catch AgentLongTaskError.checkpointUnavailable {}

        // F. The original synthetic bytes restore the complete state.
        try writeResult(originalSecond, to: secondFile)
        let repaired = try fixture.workspace().queue
        await repaired.restore()
        await repaired.setOnline(true)
        await repaired.waitForWorker()
        let restored = try await repaired.delivery(id)
        XCTAssertEqual(restored.items.map(\.evidence), [.saved, .saved])
        XCTAssertEqual(restored.summary, "已保存 2 / 2")
        let repairedReport = try await repaired.report(id)
        XCTAssertEqual(repairedReport, complete)
        XCTAssertEqual(try Data(contentsOf: secondFile), originalSecond) // Never rewritten by a read.

        // G. No new call, credential read, charge or record write happened.
        let callsAfter = await fixture.provider.calls
        let readsAfter = await fixture.secrets.readCount
        let costsAfter = await repaired.costs(jobID: id)
        XCTAssertEqual(callsAfter, callsBefore)
        XCTAssertEqual(readsAfter, readsBefore)
        XCTAssertEqual(costsAfter.sorted { $0.executionID.uuidString < $1.executionID.uuidString },
                       costsBefore.sorted { $0.executionID.uuidString < $1.executionID.uuidString })
        XCTAssertEqual(try Data(contentsOf: journal), journalBytes)
        XCTAssertEqual(try Data(contentsOf: jobFile), jobBytes)
        XCTAssertEqual(try Data(contentsOf: ledger), ledgerBytes)
        XCTAssertEqual(try Data(contentsOf: firstFile), firstBytes)
    }

    /// The finished wording follows the sheet the queue really returns: only a
    /// current sheet in which every item is verified may be shown as
    /// completed, and an unchecked task or a missing result never may.
    func testFinishedStatusFollowsTheSheetTheQueueReturns() async throws {
        let fixture = try await fixture()
        let queue = try fixture.workspace().queue
        await queue.restore()
        let id = try await queue.approve(fixture.review(queue, count: 2))
        await queue.setOnline(true)
        await queue.waitForWorker()

        let job = try await snapshot(queue)
        XCTAssertEqual(job.id, id)
        // 未核对：nothing has been read for this task yet.
        XCTAssertEqual(job.finishedStatus(sheet: nil), .resultsNeedCheck)
        let intact = try await queue.delivery(id)
        XCTAssertEqual(intact.items.map(\.evidence), [.saved, .saved])
        // 正常：a current sheet in which every result is verified.
        XCTAssertEqual(job.finishedStatus(sheet: intact), .verified)

        // 缺失：one stored result is gone, so the same task stops being
        // verified as soon as the sheet has been read again.
        try FileManager.default.removeItem(at: resultFile(fixture.root, intact.items[1].id))
        let missing = try await queue.delivery(id)
        XCTAssertEqual(missing.items.map(\.evidence), [.saved, .resultUnavailable])
        XCTAssertEqual(job.finishedStatus(sheet: missing), .resultsNeedCheck)
        // The queue record itself is untouched: only the wording differs.
        XCTAssertEqual(job.completed, job.items.count)
    }
}
