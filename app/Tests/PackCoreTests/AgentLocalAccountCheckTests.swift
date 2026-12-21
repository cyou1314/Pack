import Foundation
import XCTest
import PackCore
@testable import PackApp

@MainActor
private final class AgentLocalAccountCheckFixture: AgentLocalAccountStatusProbe {
    typealias Service = AgentLocalAccountCheckService
    private(set) var requests: [Service.Request] = []
    private(set) var ended: [UUID] = []
    private var callbacks: [@MainActor (Service.Report) -> Void] = []
    var synchronousEvidence: Service.Evidence?
    var evidenceOnCancel: Service.Evidence?

    func inspect(_ request: Service.Request, report: @escaping @MainActor (Service.Report) -> Void)
        -> AgentAccountCheckCancellation {
        requests.append(request)
        callbacks.append(report)
        if let synchronousEvidence { report(Service.Report(request: request, evidence: synchronousEvidence)) }
        return AgentAccountCheckCancellation { [weak self] in
            guard let self else { return }
            self.ended.append(request.id)
            if let evidenceOnCancel = self.evidenceOnCancel {
                report(Service.Report(request: request, evidence: evidenceOnCancel))
            }
        }
    }

    func respond(to index: Int, evidence: Service.Evidence, echo: Service.Request? = nil) {
        guard requests.indices.contains(index), callbacks.indices.contains(index) else {
            XCTFail("Offline fixture received no such request")
            return
        }
        callbacks[index](Service.Report(request: echo ?? requests[index], evidence: evidence))
    }
}

@MainActor
private final class AgentAccountCheckFixtureClock: AgentAccountCheckScheduling {
    private struct Event {
        let due: UInt64
        let work: @MainActor () -> Void
    }

    private var events: [Int: Event] = [:]
    private var nextID = 0
    private(set) var now: UInt64 = 0
    var pendingTimers: Int { events.count }

    func schedule(after nanoseconds: UInt64, work: @escaping @MainActor () -> Void)
        -> AgentAccountCheckCancellation {
        let id = nextID
        nextID += 1
        events[id] = Event(due: now + nanoseconds, work: work)
        return AgentAccountCheckCancellation { [weak self] in _ = self?.events.removeValue(forKey: id) }
    }

    func advance(by nanoseconds: UInt64, deliver: Bool = true) {
        now += nanoseconds
        guard deliver else { return }
        for key in events.keys.sorted() {
            guard let event = events[key], event.due <= now else { continue }
            events.removeValue(forKey: key)
            event.work()
        }
    }
}

final class AgentLocalAccountCheckTests: XCTestCase {
    private func profile(_ provider: String = "doubao", id: UUID = UUID(),
                         mode: AgentConnectionMode = .nativeAccount) -> AgentProfile {
        AgentProfile(id: id, providerID: provider, displayName: provider, mode: mode,
                     credentialReference: .forProfile(id: id, mode: mode),
                     contextBoundary: mode == .nativeAccount ? .providerAccount : .packWorkspace,
                     memoryBoundary: mode == .nativeAccount ? .providerManaged : .packManaged,
                     enabledCapabilities: [])
    }

    @MainActor
    func testNoDefaultProbeOrWebFallback() {
        let native = profile()
        let model = AgentManagementModel(initialProfiles: [native])
        XCTAssertFalse(model.supportsLocalAccountCheck(profileID: native.id))
        XCTAssertFalse(model.checkLocalAccount(profileID: native.id, ownerID: UUID()))
        XCTAssertEqual(model.localAccountCheckSnapshot, .initial)
        XCTAssertTrue(model.activeNativeSessionIDs.isEmpty)
        XCTAssertTrue(model.nativeSessionConfirmed.isEmpty)
    }

    @MainActor
    func testExplicitTapAndDoubleTapUseExistingProfileExactlyOnce() {
        let native = profile()
        let fake = AgentLocalAccountCheckFixture()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: AgentAccountCheckFixtureClock(), initialProfiles: [native])
        let owner = UUID()
        XCTAssertTrue(model.supportsLocalAccountCheck(profileID: native.id))
        XCTAssertEqual(fake.requests.count, 0)
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: owner))
        XCTAssertFalse(model.checkLocalAccount(profileID: native.id, ownerID: owner))
        XCTAssertEqual(fake.requests.count, 1)
        XCTAssertEqual(fake.requests.last?.profileID, native.id)
        XCTAssertEqual(fake.requests.last?.ownerID, owner)
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .checking)
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .toolDiscoveredIdentityUnverified)
        fake.respond(to: 0, evidence: .codex(.chatGPTReportedManagementUnverified))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .toolDiscoveredIdentityUnverified)
        XCTAssertTrue(model.nativeSessionConfirmed.isEmpty)
        XCTAssertTrue(model.credentialAvailability.isEmpty)
        XCTAssertTrue(model.activeNativeSessionIDs.isEmpty)
    }

    @MainActor
    func testCancelledCallbacksCannotOverwriteNewSelection() {
        let first = profile()
        let second = profile()
        let fake = AgentLocalAccountCheckFixture()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: AgentAccountCheckFixtureClock(), initialProfiles: [first, second])
        let owner = UUID()
        XCTAssertTrue(model.checkLocalAccount(profileID: first.id, ownerID: owner))
        model.cancelLocalAccountCheck(ownerID: UUID())
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .checking)
        model.cancelLocalAccountCheck(ownerID: owner)
        XCTAssertEqual(model.localAccountCheckSnapshot, .initial)
        XCTAssertTrue(model.checkLocalAccount(profileID: second.id, ownerID: owner))
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .checking)
        XCTAssertEqual(model.localAccountCheckSnapshot.request?.profileID, second.id)
        fake.respond(to: 1, evidence: .doubao(.noApprovedExecutable))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .notVerified)
    }

    @MainActor
    func testCurrentCallbackCannotEchoDifferentProviderOrReportCrossProviderEvidence() throws {
        let native = profile()
        let fake = AgentLocalAccountCheckFixture()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: AgentAccountCheckFixtureClock(), initialProfiles: [native])
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: UUID()))
        let original = try XCTUnwrap(fake.requests.first)
        let other = AgentLocalAccountCheckService.Request(id: original.id, ownerID: original.ownerID,
                         profileID: original.profileID, provider: .codex)
        fake.respond(to: 0, evidence: .codex(.chatGPTReportedManagementUnverified), echo: other)
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .checking)
        fake.respond(to: 0, evidence: .codex(.chatGPTReportedManagementUnverified))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .notVerified)
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .notVerified)
    }

    @MainActor
    func testProfileReplacedOrRemovedInvalidatesPendingAndCompletedEvidence() {
        let native = profile()
        let fake = AgentLocalAccountCheckFixture()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: AgentAccountCheckFixtureClock(), initialProfiles: [native])
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: UUID()))
        model.replaceManagedProfiles([profile("volcengine", id: native.id, mode: .officialAPI)])
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot, .initial)
        XCTAssertFalse(model.checkLocalAccount(profileID: native.id, ownerID: UUID()))
        XCTAssertEqual(fake.requests.count, 1)

        model.replaceManagedProfiles([native])
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: UUID()))
        fake.respond(to: 1, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .toolDiscoveredIdentityUnverified)
        model.replaceManagedProfiles([])
        XCTAssertEqual(model.localAccountCheckSnapshot, .initial)
    }

    @MainActor
    func testCodexReportIsNotNamedIdentityAndAPIModeCannotUseProbe() throws {
        let codex = profile("codex") // Fixture only: this patch does not register a Codex profile.
        let web = profile("chatgpt")
        let api = profile("volcengine", mode: .officialAPI)
        let fake = AgentLocalAccountCheckFixture()
        let model = AgentManagementModel(accountCheckProbes: [.codex: fake], accountCheckClock: AgentAccountCheckFixtureClock(), initialProfiles: [codex, web, api])
        XCTAssertFalse(model.checkLocalAccount(profileID: web.id, ownerID: UUID()))
        XCTAssertFalse(model.checkLocalAccount(profileID: api.id, ownerID: UUID()))
        let owner = UUID()
        XCTAssertTrue(model.checkLocalAccount(profileID: codex.id, ownerID: owner))
        fake.respond(to: 0, evidence: .codex(.apiKey))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .notVerified)
        let prior = try XCTUnwrap(model.localAccountCheckSnapshot.request?.id)
        XCTAssertTrue(model.checkLocalAccount(profileID: codex.id, ownerID: owner,
                                              intent: .recheck(previousRequestID: prior)))
        fake.respond(to: 1, evidence: .codex(.chatGPTReportedManagementUnverified))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .accountReportedIdentityUnverified)
        XCTAssertTrue(model.nativeSessionConfirmed.isEmpty)
        XCTAssertTrue(model.credentialAvailability.isEmpty)
    }

    @MainActor
    func testTimeoutClosesExactlyOnceEvenWhenCloseInvokesItsOwnCallback() throws {
        let native = profile()
        let fake = AgentLocalAccountCheckFixture()
        let clock = AgentAccountCheckFixtureClock()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: clock,
                                         initialProfiles: [native])
        let owner = UUID()
        fake.evidenceOnCancel = .doubao(.executableDetectedIdentityUnknown)
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: owner))
        let request = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(clock.pendingTimers, 1)
        clock.advance(by: AgentLocalAccountCheckService.checkingLimitNanoseconds)
        XCTAssertEqual(fake.ended, [request.id])
        XCTAssertEqual(clock.pendingTimers, 0)
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .timedOutIdentityUnverified)
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .timedOutIdentityUnverified)
        model.cancelLocalAccountCheck(ownerID: owner)
        model.cancelLocalAccountCheck(ownerID: owner)
        XCTAssertEqual(model.localAccountCheckSnapshot, .initial)
        XCTAssertEqual(fake.ended, [request.id])
    }

    @MainActor
    func testCancelRetiresProbeAndDeadlineBeforeLateCallbackAndAllowsNewSelection() throws {
        let native = profile()
        let other = profile()
        let fake = AgentLocalAccountCheckFixture()
        let clock = AgentAccountCheckFixtureClock()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: clock,
                                         initialProfiles: [native, other])
        let owner = UUID()
        fake.evidenceOnCancel = .doubao(.executableDetectedIdentityUnknown)
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: owner))
        let prior = try XCTUnwrap(fake.requests.first)
        model.cancelLocalAccountCheck(ownerID: owner)
        XCTAssertEqual(fake.ended, [prior.id])
        XCTAssertEqual(clock.pendingTimers, 0)
        XCTAssertEqual(model.localAccountCheckSnapshot, .initial)
        XCTAssertFalse(model.checkLocalAccount(profileID: other.id, ownerID: owner,
                                               intent: .recheck(previousRequestID: prior.id)))
        XCTAssertTrue(model.checkLocalAccount(profileID: other.id, ownerID: owner))
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .checking)
        XCTAssertEqual(model.localAccountCheckSnapshot.request?.profileID, other.id)
    }

    @MainActor
    func testSynchronousFinishClosesHandleAndRequiresCurrentReceiptForRecheck() throws {
        let native = profile()
        let fake = AgentLocalAccountCheckFixture()
        let clock = AgentAccountCheckFixtureClock()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: clock,
                                         initialProfiles: [native])
        let owner = UUID()
        fake.synchronousEvidence = .doubao(.executableDetectedIdentityUnknown)
        fake.evidenceOnCancel = .codex(.chatGPTReportedManagementUnverified)
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: owner))
        let first = try XCTUnwrap(fake.requests.first)
        XCTAssertEqual(fake.ended, [first.id])
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .toolDiscoveredIdentityUnverified)
        XCTAssertFalse(model.checkLocalAccount(profileID: native.id, ownerID: owner))
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: owner,
                                              intent: .recheck(previousRequestID: first.id)))
        XCTAssertFalse(model.checkLocalAccount(profileID: native.id, ownerID: owner,
                                               intent: .recheck(previousRequestID: first.id)))
        XCTAssertEqual(fake.requests.count, 2)
        XCTAssertEqual(fake.ended, fake.requests.map(\.id))
        XCTAssertEqual(clock.pendingTimers, 1)
        XCTAssertTrue(model.activeNativeSessionIDs.isEmpty)
        XCTAssertTrue(model.credentialAvailability.isEmpty)
    }

    @MainActor
    func testObservationExpiresEvenIfTimerDeliveryIsDelayed() throws {
        let codex = profile("codex")
        let fake = AgentLocalAccountCheckFixture()
        let clock = AgentAccountCheckFixtureClock()
        let model = AgentManagementModel(accountCheckProbes: [.codex: fake], accountCheckClock: clock,
                                         initialProfiles: [codex])
        let owner = UUID()
        XCTAssertTrue(model.checkLocalAccount(profileID: codex.id, ownerID: owner))
        fake.respond(to: 0, evidence: .codex(.chatGPTReportedManagementUnverified))
        let prior = try XCTUnwrap(model.localAccountCheckSnapshot.request)
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .accountReportedIdentityUnverified)
        clock.advance(by: AgentLocalAccountCheckService.observationDisplayNanoseconds, deliver: false)
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .notVerified)
        fake.respond(to: 0, evidence: .codex(.chatGPTReportedManagementUnverified))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .notVerified)
        clock.advance(by: 0)
        XCTAssertEqual(clock.pendingTimers, 0)
        XCTAssertTrue(model.checkLocalAccount(profileID: codex.id, ownerID: owner,
                                              intent: .recheck(previousRequestID: prior.id)))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .checking)
        XCTAssertTrue(model.nativeSessionConfirmed.isEmpty)
    }

    @MainActor
    func testReceiptAtDeadlineIsRejectedBeforeTheWatchdogFires() {
        let native = profile()
        let fake = AgentLocalAccountCheckFixture()
        let clock = AgentAccountCheckFixtureClock()
        let model = AgentManagementModel(accountCheckProbes: [.doubao: fake], accountCheckClock: clock,
                                         initialProfiles: [native])
        XCTAssertTrue(model.checkLocalAccount(profileID: native.id, ownerID: UUID()))
        clock.advance(by: AgentLocalAccountCheckService.checkingLimitNanoseconds, deliver: false)
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .timedOutIdentityUnverified)
        fake.respond(to: 0, evidence: .doubao(.executableDetectedIdentityUnknown))
        XCTAssertEqual(model.localAccountCheckSnapshot.status, .timedOutIdentityUnverified)
        XCTAssertEqual(fake.ended.count, 1)
        XCTAssertEqual(clock.pendingTimers, 0)
    }
}
