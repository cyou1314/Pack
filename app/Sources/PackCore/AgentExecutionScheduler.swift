import CryptoKit
import Foundation

public struct AgentExecutionPlanStep: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let profileID: UUID
    public let instructions: String
    public let dependencies: [String]

    public init(id: String,
                profileID: UUID,
                instructions: String,
                dependencies: [String] = []) {
        self.id = id
        self.profileID = profileID
        self.instructions = instructions
        self.dependencies = dependencies
    }
}

public struct AgentExecutionPlan: Codable, Equatable, Sendable {
    public let id: String
    public let sourcePrompt: String
    public let steps: [AgentExecutionPlanStep]
    public let finalStepID: String
    public let maxParallelism: Int
    public let maxOutputTokens: Int
    public let allowUncertainRetry: Bool

    public init(id: String = UUID().uuidString
                    .replacingOccurrences(of: "-", with: "").lowercased(),
                sourcePrompt: String,
                steps: [AgentExecutionPlanStep],
                finalStepID: String,
                maxParallelism: Int = 3,
                maxOutputTokens: Int = 2048,
                allowUncertainRetry: Bool = false) {
        self.id = id
        self.sourcePrompt = sourcePrompt
        self.steps = steps
        self.finalStepID = finalStepID
        self.maxParallelism = maxParallelism
        self.maxOutputTokens = maxOutputTokens
        self.allowUncertainRetry = allowUncertainRetry
    }
}

public struct AgentExecutionPlanResult: Sendable {
    public let runID: String
    public let responses: [String: AgentChatResponse]
    public let finalStepID: String

    public var finalResponse: AgentChatResponse? {
        responses[finalStepID]
    }
}

public enum AgentExecutionSchedulerError: Error, Equatable, Sendable {
    case invalidPlan(String)
    case dependencyCycle
    case missingDependencyResult(stepID: String, dependencyID: String)
    case stepFailed(stepID: String, reason: String)
}

extension AgentExecutionSchedulerError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidPlan(let reason):
            return "Agent 执行计划无效：\(reason)"
        case .dependencyCycle:
            return "Agent 执行计划存在依赖环，已停止调度。"
        case .missingDependencyResult(let stepID, let dependencyID):
            return "步骤 \(stepID) 缺少依赖步骤 \(dependencyID) 的本机结果。"
        case .stepFailed(let stepID, let reason):
            return "Agent 步骤 \(stepID) 执行失败：\(reason)"
        }
    }
}

/// Bounded, dependency-aware local scheduler for official API Agent profiles.
/// Intermediate requests and outputs are persisted by AgentProviderClient's
/// execution journal. The same run/step pair always maps to the same operation ID,
/// so replay after a crash restores successful outputs and blocks uncertain calls.
public actor AgentExecutionScheduler {
    private static let maximumSteps = 8
    private static let maximumParallelism = 4
    private static let maximumSourceCharacters = 120_000
    private static let maximumInstructionCharacters = 8_000
    private static let maximumDependencyCharacters = 64_000

    private let client: AgentProviderClient

    public init(client: AgentProviderClient) {
        self.client = client
    }

    public func execute(_ plan: AgentExecutionPlan) async throws -> AgentExecutionPlanResult {
        try Self.validate(plan)

        var pending = Dictionary(uniqueKeysWithValues: plan.steps.map { ($0.id, $0) })
        var responses: [String: AgentChatResponse] = [:]
        let client = self.client

        while !pending.isEmpty {
            try Task.checkCancellation()

            let ready = plan.steps
                .filter { pending[$0.id] != nil && $0.dependencies.allSatisfy { responses[$0] != nil } }
                .sorted { $0.id < $1.id }

            guard !ready.isEmpty else {
                throw AgentExecutionSchedulerError.dependencyCycle
            }

            // A profile executes at most one step at a time. Different profiles can
            // run concurrently up to the plan's global bound.
            var wave: [AgentExecutionPlanStep] = []
            var profilesInWave = Set<UUID>()
            for step in ready {
                guard profilesInWave.insert(step.profileID).inserted else { continue }
                wave.append(step)
                if wave.count >= plan.maxParallelism { break }
            }

            let work: [(step: AgentExecutionPlanStep, request: AgentChatRequest)] = try wave.map { step in
                (step: step, request: try Self.makeRequest(for: step, plan: plan, responses: responses))
            }
            let runID = plan.id
            let maxOutputTokens = plan.maxOutputTokens
            let allowUncertainRetry = plan.allowUncertainRetry

            let outcomes = await withTaskGroup(of: StepOutcome.self, returning: [StepOutcome].self) { group in
                for item in work {
                    let operationID = Self.operationID(runID: runID, stepID: item.step.id)
                    group.addTask {
                        do {
                            let response = try await client.send(
                                item.request,
                                profileID: item.step.profileID,
                                operationID: operationID,
                                allowUncertainRetry: allowUncertainRetry)
                            return .succeeded(stepID: item.step.id, response: response)
                        } catch {
                            return .failed(
                                stepID: item.step.id,
                                reason: String(error.localizedDescription.prefix(256)))
                        }
                    }
                }

                var collected: [StepOutcome] = []
                for await outcome in group {
                    collected.append(outcome)
                }
                return collected
            }

            if Task.isCancelled {
                throw CancellationError()
            }

            var firstFailure: (stepID: String, reason: String)?
            for outcome in outcomes {
                switch outcome {
                case .succeeded(let stepID, let response):
                    responses[stepID] = response
                    pending.removeValue(forKey: stepID)
                case .failed(let stepID, let reason):
                    if firstFailure == nil {
                        firstFailure = (stepID, reason)
                    }
                }
            }

            if let firstFailure {
                throw AgentExecutionSchedulerError.stepFailed(
                    stepID: firstFailure.stepID,
                    reason: firstFailure.reason)
            }
        }

        guard responses[plan.finalStepID] != nil else {
            throw AgentExecutionSchedulerError.invalidPlan("最终步骤没有产生结果")
        }
        return AgentExecutionPlanResult(
            runID: plan.id,
            responses: responses,
            finalStepID: plan.finalStepID)
    }

    /// Deterministic UUID derived from a run and step key. Changing the plan while
    /// reusing its run ID is rejected by the journal's request fingerprint.
    public static func operationID(runID: String, stepID: String) -> UUID {
        let material = "pack.agent.execution.v1|\(runID)|\(stepID)"
        var bytes = Array(SHA256.hash(data: Data(material.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private enum StepOutcome: Sendable {
        case succeeded(stepID: String, response: AgentChatResponse)
        case failed(stepID: String, reason: String)
    }

    private static func validate(_ plan: AgentExecutionPlan) throws {
        guard !plan.id.isEmpty, plan.id.count <= 64,
              !plan.sourcePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              plan.sourcePrompt.count <= maximumSourceCharacters else {
            throw AgentExecutionSchedulerError.invalidPlan("源任务内容为空或超过长度限制")
        }
        guard (1...maximumSteps).contains(plan.steps.count) else {
            throw AgentExecutionSchedulerError.invalidPlan("步骤数量必须在 1 到 \(maximumSteps) 之间")
        }
        guard (1...maximumParallelism).contains(plan.maxParallelism) else {
            throw AgentExecutionSchedulerError.invalidPlan("并行数必须在 1 到 \(maximumParallelism) 之间")
        }
        guard (64...8192).contains(plan.maxOutputTokens) else {
            throw AgentExecutionSchedulerError.invalidPlan("单步输出 Token 上限必须在 64 到 8192 之间")
        }

        let ids = plan.steps.map(\.id)
        let idSet = Set(ids)
        guard idSet.count == ids.count else {
            throw AgentExecutionSchedulerError.invalidPlan("步骤 ID 重复")
        }
        guard idSet.contains(plan.finalStepID) else {
            throw AgentExecutionSchedulerError.invalidPlan("最终步骤不存在")
        }

        for step in plan.steps {
            let trimmedID = step.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty,
                  step.id.count <= 64,
                  step.id.unicodeScalars.allSatisfy({
                      CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).contains($0)
                  }) else {
                throw AgentExecutionSchedulerError.invalidPlan("步骤 ID 只能包含字母、数字、点、下划线和连字符")
            }
            guard !step.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  step.instructions.count <= maximumInstructionCharacters else {
                throw AgentExecutionSchedulerError.invalidPlan("步骤 \(step.id) 的指令为空或超过长度限制")
            }
            guard Set(step.dependencies).count == step.dependencies.count else {
                throw AgentExecutionSchedulerError.invalidPlan("步骤 \(step.id) 的依赖项重复")
            }
            guard !step.dependencies.contains(step.id) else {
                throw AgentExecutionSchedulerError.invalidPlan("步骤 \(step.id) 不能依赖自身")
            }
            guard step.dependencies.allSatisfy({ idSet.contains($0) }) else {
                throw AgentExecutionSchedulerError.invalidPlan("步骤 \(step.id) 引用了不存在的依赖项")
            }
        }

        var completed = Set<String>()
        while completed.count < plan.steps.count {
            let newlyReady = plan.steps.filter {
                !completed.contains($0.id) &&
                $0.dependencies.allSatisfy { completed.contains($0) }
            }
            guard !newlyReady.isEmpty else {
                throw AgentExecutionSchedulerError.dependencyCycle
            }
            completed.formUnion(newlyReady.map(\.id))
        }
    }

    private static func makeRequest(for step: AgentExecutionPlanStep,
                                    plan: AgentExecutionPlan,
                                    responses: [String: AgentChatResponse]) throws -> AgentChatRequest {
        var messages = [
            AgentChatMessage(
                role: .system,
                text: step.instructions + "\n\n你是 Pack 本机执行计划中的一个步骤。只完成分配给你的工作，不要声称已经发布、发送群聊消息或执行未提供的工具操作。"),
            AgentChatMessage(role: .user, text: plan.sourcePrompt)
        ]

        for dependencyID in step.dependencies.sorted() {
            guard let response = responses[dependencyID] else {
                throw AgentExecutionSchedulerError.missingDependencyResult(
                    stepID: step.id,
                    dependencyID: dependencyID)
            }
            let bounded = String(response.text.prefix(maximumDependencyCharacters))
            let suffix = response.text.count > maximumDependencyCharacters
                ? "\n[依赖结果过长，后续内容已截断]"
                : ""
            messages.append(AgentChatMessage(
                role: .user,
                text: "本机依赖步骤 \(dependencyID) 的结果：\n\(bounded)\(suffix)"))
        }

        return AgentChatRequest(messages: messages, maxOutputTokens: plan.maxOutputTokens)
    }
}
