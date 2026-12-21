import Foundation
import Dispatch
import PackCore

/// Pack-local status receipt relay. It never verifies a named account and
/// cannot authorize login, a task, or a billing fallback.
@MainActor
final class AgentLocalAccountCheckService {
    enum Provider: String, Hashable {
        case doubao
        case codex
    }

    enum Status: Equatable {
        case notVerified
        case checking
        case timedOutIdentityUnverified
        case toolDiscoveredIdentityUnverified
        case accountReportedIdentityUnverified

        var label: String {
            switch self {
            case .notVerified: return "账号未验证"
            case .checking: return "正在检查本机账号状态…"
            case .timedOutIdentityUnverified: return "检查超时，账号未验证"
            case .toolDiscoveredIdentityUnverified: return "上次发现本机工具，账号未验证"
            case .accountReportedIdentityUnverified: return "上次连接器报告有账号，身份未验证"
            }
        }
    }

    struct Request: Equatable {
        let id: UUID
        let ownerID: UUID
        let profileID: UUID
        let provider: Provider
    }

    enum Evidence {
        case doubao(NativeDoubaoAccountDetection.Status)
        case codex(CodexAccountStatusReceipt)
    }

    struct Report {
        let request: Request
        let evidence: Evidence
    }

    struct Snapshot: Equatable {
        let request: Request?
        let status: Status

        static let initial = Snapshot(request: nil, status: .notVerified)
    }

    enum Intent: Equatable {
        case firstCheck
        case recheck(previousRequestID: UUID)
    }

    private struct Pending {
        let request: Request
        let deadline: UInt64
        var watchdog: AgentAccountCheckCancellation?
        var probe: AgentAccountCheckCancellation?
    }

    private let probes: [Provider: any AgentLocalAccountStatusProbe]
    private let clock: any AgentAccountCheckScheduling
    private let onChange: @MainActor (Snapshot) -> Void
    private var snapshot: Snapshot = .initial
    private var pending: Pending?
    private var enteringProbe = false
    private var expiryWork: AgentAccountCheckCancellation?
    private var displayDeadline: UInt64?

    static let checkingLimitNanoseconds: UInt64 = 5_000_000_000
    static let observationDisplayNanoseconds: UInt64 = 15_000_000_000

    init(probes: [Provider: any AgentLocalAccountStatusProbe],
         clock: (any AgentAccountCheckScheduling)? = nil,
         onChange: @escaping @MainActor (Snapshot) -> Void) {
        self.probes = probes
        self.clock = clock ?? AgentAccountCheckSystemClock()
        self.onChange = onChange
    }

    /// The scheduler is not a source of account freshness. A late UI turn
    /// must not display the last observation after its monotonic deadline.
    var visibleSnapshot: Snapshot {
        let now = clock.now
        if let pending, now >= pending.deadline {
            return Snapshot(request: pending.request, status: .timedOutIdentityUnverified)
        }
        if let displayDeadline, now >= displayDeadline {
            return Snapshot(request: snapshot.request, status: .notVerified)
        }
        return snapshot
    }

    private func deadline(after interval: UInt64) -> UInt64 {
        let (result, overflow) = clock.now.addingReportingOverflow(interval)
        return overflow ? UInt64.max : result
    }

    private static func provider(for profile: AgentProfile) -> Provider? {
        guard profile.mode == .nativeAccount,
              profile.credentialReference == .forProfile(id: profile.id, mode: .nativeAccount),
              (try? profile.validate()) != nil else { return nil }
        return Provider(rawValue: profile.providerID)
    }

    func supports(_ profile: AgentProfile) -> Bool {
        guard let provider = Self.provider(for: profile) else { return false }
        return probes[provider] != nil
    }

    /// First checks and deliberate retries are distinct. A double-tap against
    /// an earlier render cannot restart a synchronously completed check.
    @discardableResult
    func begin(profile: AgentProfile, ownerID: UUID, intent: Intent = .firstCheck) -> Bool {
        if let active = pending, clock.now >= active.deadline {
            complete(active.request, status: .timedOutIdentityUnverified)
        }
        guard !enteringProbe, pending == nil,
              let provider = Self.provider(for: profile),
              let probe = probes[provider] else { return false }

        let previous = snapshot.request
        if let previous, previous.ownerID == ownerID,
           previous.profileID == profile.id, previous.provider == provider {
            guard intent == .recheck(previousRequestID: previous.id) else { return false }
        } else {
            guard intent == .firstCheck else { return false }
        }
        let request = Request(id: UUID(), ownerID: ownerID, profileID: profile.id, provider: provider)
        pending = Pending(request: request, deadline: deadline(after: Self.checkingLimitNanoseconds),
                          watchdog: nil, probe: nil)
        stopDisplayingObservation()
        publish(Snapshot(request: request, status: .checking))
        guard pending?.request == request else { return false }

        let watch = clock.schedule(after: Self.checkingLimitNanoseconds) { [weak self] in
            self?.complete(request, status: .timedOutIdentityUnverified)
        }
        guard pending?.request == request else {
            watch.cancel()
            return false
        }
        pending?.watchdog = watch
        enteringProbe = true
        defer { enteringProbe = false }
        let handle = probe.inspect(request) { [weak self] report in
            self?.accept(report, expected: request)
        }
        if pending?.request == request {
            pending?.probe = handle
        } else {
            // Synchronous finish can happen before inspect returns its handle.
            handle.cancel()
        }
        return true
    }

    func cancel(ownerID: UUID) {
        guard snapshot.request?.ownerID == ownerID else { return }
        reset()
    }

    func invalidate(profileID: UUID) {
        guard snapshot.request?.profileID == profileID else { return }
        reset()
    }

    func reconcile(profiles: [AgentProfile]) {
        guard let request = snapshot.request else { return }
        guard profiles.contains(where: {
            $0.id == request.profileID && Self.provider(for: $0) == request.provider
        }) else {
            reset()
            return
        }
    }

    private func stopDisplayingObservation() {
        displayDeadline = nil
        let old = expiryWork
        expiryWork = nil
        old?.cancel()
    }

    private func reset() {
        // Clear authority and receipt before an injected cancellation callback.
        let old = pending
        pending = nil
        let shown = expiryWork
        expiryWork = nil
        displayDeadline = nil
        snapshot = .initial
        old?.watchdog?.cancel()
        old?.probe?.cancel()
        shown?.cancel()
        if snapshot == .initial { onChange(.initial) }
    }

    private func accept(_ report: Report, expected: Request) {
        guard report.request == expected, let pending, pending.request == expected else { return }
        guard clock.now < pending.deadline else {
            complete(expected, status: .timedOutIdentityUnverified)
            return
        }

        let status: Status
        switch (expected.provider, report.evidence) {
        case (.doubao, .doubao(.executableDetectedIdentityUnknown)):
            status = .toolDiscoveredIdentityUnverified
        case (.codex, .codex(.chatGPTReportedManagementUnverified)):
            status = .accountReportedIdentityUnverified
        default:
            status = .notVerified
        }
        complete(expected, status: status)
    }

    private func complete(_ request: Request, status: Status) {
        guard let old = pending, old.request == request else { return }
        pending = nil
        let showObservation = status == .toolDiscoveredIdentityUnverified
            || status == .accountReportedIdentityUnverified
        if showObservation {
            displayDeadline = deadline(after: Self.observationDisplayNanoseconds)
        }
        let finished = Snapshot(request: request, status: status)
        snapshot = finished
        old.watchdog?.cancel()
        old.probe?.cancel()
        guard snapshot == finished else { return }
        onChange(finished)
        guard showObservation, snapshot == finished else { return }
        let work = clock.schedule(after: Self.observationDisplayNanoseconds) { [weak self] in
            guard let self, self.pending == nil, self.snapshot == finished else { return }
            self.stopDisplayingObservation()
            self.publish(Snapshot(request: request, status: .notVerified))
        }
        if snapshot == finished {
            expiryWork = work
        } else {
            work.cancel()
        }
    }

    private func publish(_ snapshot: Snapshot) {
        self.snapshot = snapshot
        onChange(snapshot)
    }
}

/// This surface is only exercised by injected offline fixtures. Pack's shared
/// Agent Management initializer supplies no implementation. The request only
/// contains local opaque IDs; it cannot carry credentials, prompts, or paths.
@MainActor
protocol AgentLocalAccountStatusProbe {
    func inspect(_ request: AgentLocalAccountCheckService.Request,
                 report: @escaping @MainActor (AgentLocalAccountCheckService.Report) -> Void)
        -> AgentAccountCheckCancellation
}

/// The handle closes only the associated probe, once, including on normal
/// completion. A future transport must retire its own resources on cancel;
/// ignoring a late reply is not a substitute for stopping that transport.
@MainActor
final class AgentAccountCheckCancellation {
    private var action: (@MainActor () -> Void)?

    init(_ action: @escaping @MainActor () -> Void) { self.action = action }

    func cancel() {
        let current = action
        action = nil
        current?()
    }
}

@MainActor
protocol AgentAccountCheckScheduling {
    var now: UInt64 { get }
    /// Schedules once, no earlier than the given monotonic interval.
    func schedule(after nanoseconds: UInt64, work: @escaping @MainActor () -> Void)
        -> AgentAccountCheckCancellation
}

@MainActor
private struct AgentAccountCheckSystemClock: AgentAccountCheckScheduling {
    var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

    func schedule(after nanoseconds: UInt64, work: @escaping @MainActor () -> Void)
        -> AgentAccountCheckCancellation {
        let task = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
                guard !Task.isCancelled else { return }
                work()
            } catch {
                // Cancellation stops observation only; there is no fallback.
            }
        }
        return AgentAccountCheckCancellation { task.cancel() }
    }
}
