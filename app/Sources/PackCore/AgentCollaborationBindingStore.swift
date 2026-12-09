import Foundation

/// Metadata from a trusted owner-scoped Hub snapshot, not from room text.
struct AgentHubCollaborationStep: Codable, Equatable, Sendable {
    let key: String
    let taskID: Int
    let memberID: Int
    let role: String
    let after: Set<String>
}

struct AgentHubCollaborationPlan: Codable, Equatable, Sendable {
    let hubURL: String
    let runID: UUID
    let roomID: Int
    let sourceMessageID: Int
    let ownerID: Int
    let maxCalls: Int
    let deadline: Date
    let steps: [AgentHubCollaborationStep]
    var workflowRef: String? = nil
    var revisionOf: String? = nil
}

/// Fingerprint of the exact base request and selected provider/model reviewed
/// by the owner. Granted dependency outputs are a separate authorization.
struct AgentCollaborationRequestApproval: Codable, Equatable, Sendable {
    let profileID: UUID
    let providerID: String
    let modelID: String
    let fingerprint: String

    init(profileID: UUID, providerID: String, modelID: String,
         request: AgentChatRequest) throws {
        self.profileID = profileID
        self.providerID = providerID
        self.modelID = modelID
        self.fingerprint = try AgentProviderClient.requestFingerprint(
            request, providerID: providerID, modelID: modelID)
        guard isValid else { throw AgentCollaborationBindingError.invalidPlan }
    }

    var isValid: Bool {
        ["openai", "gemini-api"].contains(providerID) &&
        !modelID.isEmpty && modelID.utf8.count <= 128 &&
        modelID == modelID.trimmingCharacters(in: .whitespacesAndNewlines) &&
        modelID.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 } &&
        fingerprint.utf8.count == 64 && fingerprint.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    func matches(_ request: AgentChatRequest, profileID: UUID,
                 providerID: String, modelID: String) throws -> Bool {
        guard self.profileID == profileID, self.providerID == providerID,
              self.modelID == modelID else { return false }
        return fingerprint == (try AgentProviderClient.requestFingerprint(
            request, providerID: providerID, modelID: modelID))
    }
}

struct AgentLocalCollaborationStepBinding: Codable, Equatable, Sendable {
    let key: String
    let profileID: UUID
    let executionID: UUID
    let allowedDependencyOutputs: Set<String>
    // Nil for historical metadata-only bindings; these must not dispatch.
    let requestApproval: AgentCollaborationRequestApproval?
    /// Private claim receipt; never include it in a room message or public snapshot.
    var fence: String?
    // Optional for backwards-compatible decoding of the original snapshot.
    // A persisted attempt is never cleared on a lost publication receipt.
    var publicationAttempted: Bool? = nil
    // One-shot attempts from older clients cannot move to the new route.
    var receiptBackedPublication: Bool? = nil
}

struct AgentLocalCollaborationBinding: Codable, Equatable, Sendable {
    let plan: AgentHubCollaborationPlan
    let executorID: UUID
    let budgetScopeID: UUID
    let maxRunMicrosUSD: Int64
    var steps: [AgentLocalCollaborationStepBinding]

    var executionIDs: [String: String] {
        Dictionary(uniqueKeysWithValues: steps.map {
            ($0.key, Self.wireID($0.executionID))
        })
    }

    static func wireID(_ id: UUID) -> String {
        id.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }
}

enum AgentCollaborationBindingError: Error, Equatable {
    case invalidPlan
    case missingMemberBinding
    case conflict
    case missingBinding
    case unsafeStorage
}

/// One local process owns this store. It persists identities and grants before
/// the trusted transport is allowed to claim a step. No prompt or result body
/// is stored here. This is not a second authoritative task state machine.
actor AgentCollaborationBindingStore {
    private struct Snapshot: Codable {
        let schemaVersion: Int
        let executorID: UUID
        var runs: [AgentLocalCollaborationBinding]
    }

    private let file: URL
    private var snapshot: Snapshot
    private var storageFailed = false
    private var activeRuns: Set<String> = []
    private static let maxBytes = 4 * 1024 * 1024

    init(directory: URL) throws {
        guard directory.isFileURL else { throw AgentCollaborationBindingError.unsafeStorage }
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              values.isSymbolicLink != true,
              let mode = attributes[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0 else {
            throw AgentCollaborationBindingError.unsafeStorage
        }
        let file = directory.appendingPathComponent("agent-collaboration-bindings.json")
        self.file = file
        if try Self.checkFile(file) {
            let decoded = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
            try Self.validateSnapshot(decoded)
            snapshot = decoded
        } else {
            snapshot = Snapshot(schemaVersion: 1, executorID: UUID(), runs: [])
        }
    }

    /// Call only after owner approval and validation of the current Hub snapshot.
    /// The existing local member bindings resolve the exact target profile.
    /// A repeat must match the approved plan, budget, profiles and grants.
    func prepare(_ plan: AgentHubCollaborationPlan, maxRunMicrosUSD: Int64,
                 memberBindings: [AgentHubMemberBinding],
                 grants: [String: Set<String>] = [:],
                 requestApprovals: [String: AgentCollaborationRequestApproval]? = nil) throws -> AgentLocalCollaborationBinding {
        guard !storageFailed else { throw AgentCollaborationBindingError.unsafeStorage }
        try Self.validatePlan(plan)
        guard maxRunMicrosUSD > 0,
              Set(grants.keys).isSubset(of: Set(plan.steps.map(\.key))),
              requestApprovals.map({ Set($0.keys) == Set(plan.steps.map(\.key)) }) ?? true else {
            throw AgentCollaborationBindingError.invalidPlan
        }
        var steps: [AgentLocalCollaborationStepBinding] = []
        for step in plan.steps.sorted(by: { $0.key < $1.key }) {
            let matches = memberBindings.filter {
                $0.hubURL == plan.hubURL && $0.memberID == step.memberID
            }
            guard matches.count == 1, let member = matches.first else {
                throw AgentCollaborationBindingError.missingMemberBinding
            }
            let allowed = grants[step.key] ?? []
            guard allowed.isSubset(of: step.after) else {
                throw AgentCollaborationBindingError.invalidPlan
            }
            let approval = requestApprovals?[step.key]
            guard approval.map({ $0.isValid && $0.profileID == member.profileID }) ?? true else {
                throw AgentCollaborationBindingError.invalidPlan
            }
            steps.append(.init(key: step.key, profileID: member.profileID,
                               executionID: UUID(), allowedDependencyOutputs: allowed,
                               requestApproval: approval, fence: nil))
        }
        if let existing = snapshot.runs.first(where: {
            $0.plan.hubURL == plan.hubURL && $0.plan.runID == plan.runID
        }) {
            guard existing.plan == plan,
                  existing.maxRunMicrosUSD == maxRunMicrosUSD,
                  existing.steps.count == steps.count,
                  zip(existing.steps, steps).allSatisfy({ pair in
                      pair.0.key == pair.1.key && pair.0.profileID == pair.1.profileID &&
                      pair.0.allowedDependencyOutputs == pair.1.allowedDependencyOutputs &&
                      pair.0.requestApproval == pair.1.requestApproval
                  }) else { throw AgentCollaborationBindingError.conflict }
            return existing
        }
        guard plan.deadline > Date() else { throw AgentCollaborationBindingError.invalidPlan }
        let binding = AgentLocalCollaborationBinding(
            plan: plan, executorID: snapshot.executorID, budgetScopeID: UUID(),
            maxRunMicrosUSD: maxRunMicrosUSD, steps: steps)
        var next = snapshot
        next.runs.append(binding)
        try persist(next)
        return binding
    }

    /// Persist the exact fence returned by the authenticated Hub before any
    /// provider call. A lost claim reply with no saved fence is not retried.
    func recordClaim(hubURL: String, runID: UUID, stepKey: String,
                     executionID: UUID, fence: String) throws {
        guard !storageFailed else { throw AgentCollaborationBindingError.unsafeStorage }
        guard Self.validHex(fence, count: 32) else {
            throw AgentCollaborationBindingError.invalidPlan
        }
        var next = snapshot
        guard let r = next.runs.firstIndex(where: {
            $0.plan.hubURL == hubURL && $0.plan.runID == runID
        }), let s = next.runs[r].steps.firstIndex(where: {
            $0.key == stepKey && $0.executionID == executionID
        }) else { throw AgentCollaborationBindingError.missingBinding }
        if let previous = next.runs[r].steps[s].fence {
            guard previous == fence else { throw AgentCollaborationBindingError.conflict }
            return
        }
        guard next.runs[r].plan.deadline > Date() else {
            throw AgentCollaborationBindingError.invalidPlan
        }
        next.runs[r].steps[s].fence = fence
        try persist(next)
    }

    /// Persist the route before sending. Retry is permitted only for the same
    /// route with an atomic Hub receipt.
    func reservePublication(plan: AgentHubCollaborationPlan, stepKey: String,
                            executionID: UUID, receiptBacked: Bool = false) throws {
        guard !storageFailed else { throw AgentCollaborationBindingError.unsafeStorage }
        var next = snapshot
        guard let r = next.runs.firstIndex(where: { $0.plan == plan }),
              let s = next.runs[r].steps.firstIndex(where: {
                  $0.key == stepKey && $0.executionID == executionID
              }),
              let final = plan.steps.first(where: { $0.key == stepKey }),
              ["answer", "synthesis"].contains(final.role),
              next.runs[r].steps[s].requestApproval != nil,
              next.runs[r].steps[s].fence != nil else {
            throw AgentCollaborationBindingError.missingBinding
        }
        if next.runs[r].steps[s].publicationAttempted == true {
            guard receiptBacked, next.runs[r].steps[s].receiptBackedPublication == true else {
                throw AgentCollaborationBindingError.conflict
            }
            return
        }
        next.runs[r].steps[s].publicationAttempted = true
        if receiptBacked { next.runs[r].steps[s].receiptBackedPublication = true }
        try persist(next)
    }

    func binding(hubURL: String, runID: UUID) throws -> AgentLocalCollaborationBinding? {
        guard !storageFailed else { throw AgentCollaborationBindingError.unsafeStorage }
        return snapshot.runs.first { $0.plan.hubURL == hubURL && $0.plan.runID == runID }
    }

    /// Metadata only; the UI must not receive private claim fences.
    func allBindings(hubURL: String) throws -> [AgentLocalCollaborationBinding] {
        guard !storageFailed else { throw AgentCollaborationBindingError.unsafeStorage }
        return snapshot.runs.filter { $0.plan.hubURL == hubURL }
    }

    /// Prevent two coordinators sharing this store from driving one plan.
    func acquireRun(hubURL: String, runID: UUID) throws -> AgentLocalCollaborationBinding {
        guard let binding = try binding(hubURL: hubURL, runID: runID) else {
            throw AgentCollaborationBindingError.missingBinding
        }
        let key = hubURL + "|" + runID.uuidString
        guard activeRuns.insert(key).inserted else {
            throw AgentCollaborationBindingError.conflict
        }
        return binding
    }

    func releaseRun(hubURL: String, runID: UUID) {
        activeRuns.remove(hubURL + "|" + runID.uuidString)
    }

    private static func validHex(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func validatePlan(_ plan: AgentHubCollaborationPlan) throws {
        let keys = Set(plan.steps.map(\.key))
        guard try AgentHubMemberBindingStore.canonicalHubURL(plan.hubURL) == plan.hubURL,
              plan.roomID > 0, plan.sourceMessageID > 0, plan.ownerID > 0,
              (1...8).contains(plan.maxCalls), (1...plan.maxCalls).contains(plan.steps.count),
              plan.deadline.timeIntervalSince1970.isFinite,
              keys.count == plan.steps.count,
              Set(plan.steps.map(\.taskID)).count == plan.steps.count,
              plan.steps.allSatisfy({ step in
                  step.taskID > 0 && step.memberID > 0 && step.memberID != plan.ownerID &&
                  !step.key.isEmpty && step.key.utf8.count <= 64 &&
                  step.key.utf8.allSatisfy {
                      (48...57).contains($0) || (97...122).contains($0) || $0 == 45
                  } &&
                  ["answer", "independent-analysis", "worker", "review", "synthesis"].contains(step.role) &&
                  !step.after.contains(step.key) && step.after.isSubset(of: keys)
              }) else { throw AgentCollaborationBindingError.invalidPlan }
        var visited: Set<String> = []
        while visited.count < keys.count {
            let ready = plan.steps.filter { !visited.contains($0.key) && $0.after.isSubset(of: visited) }
            guard !ready.isEmpty else { throw AgentCollaborationBindingError.invalidPlan }
            visited.formUnion(ready.map(\.key))
        }
    }

    private static func validateSnapshot(_ value: Snapshot) throws {
        guard value.schemaVersion == 1 else { throw AgentCollaborationBindingError.unsafeStorage }
        var runs: Set<String> = [], executions: Set<UUID> = [], scopes: Set<UUID> = []
        for run in value.runs {
            try validatePlan(run.plan)
            guard run.executorID == value.executorID, run.maxRunMicrosUSD > 0,
                  runs.insert(run.plan.hubURL + "|" + run.plan.runID.uuidString).inserted,
                  scopes.insert(run.budgetScopeID).inserted,
                  run.steps.map(\.key) == run.plan.steps.map(\.key).sorted() else {
                throw AgentCollaborationBindingError.unsafeStorage
            }
            for step in run.steps {
                guard let source = run.plan.steps.first(where: { $0.key == step.key }),
                      step.allowedDependencyOutputs.isSubset(of: source.after),
                      executions.insert(step.executionID).inserted,
                      step.requestApproval.map({ $0.isValid && $0.profileID == step.profileID }) ?? true,
                      step.fence.map({ validHex($0, count: 32) }) ?? true,
                      step.receiptBackedPublication != true || step.publicationAttempted == true,
                      step.publicationAttempted != true ||
                        (["answer", "synthesis"].contains(source.role) &&
                         step.requestApproval != nil && step.fence != nil) else {
                    throw AgentCollaborationBindingError.unsafeStorage
                }
            }
        }
    }

    private static func checkFile(_ file: URL) throws -> Bool {
        let attributes: [FileAttributeKey: Any]
        do { attributes = try FileManager.default.attributesOfItem(atPath: file.path) }
        catch let error as CocoaError where
            error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        }
        let values = try file.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              values.isSymbolicLink != true,
              let mode = attributes[.posixPermissions] as? NSNumber,
              mode.intValue & 0o077 == 0,
              let size = attributes[.size] as? NSNumber, size.intValue <= maxBytes else {
            throw AgentCollaborationBindingError.unsafeStorage
        }
        return true
    }

    private func persist(_ next: Snapshot) throws {
        try Self.validateSnapshot(next)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(next)
        guard data.count <= Self.maxBytes else { throw AgentCollaborationBindingError.unsafeStorage }
        do {
            _ = try Self.checkFile(file)
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let handle = try FileHandle(forWritingTo: file)
            try handle.synchronize()
            try handle.close()
            snapshot = next
        } catch {
            // An ambiguous disk write must not permit allocation of a second ID.
            storageFailed = true
            throw error
        }
    }
}
