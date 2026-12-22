import Foundation

/// One projection for the existing long-task detail and its Markdown export.
/// A provider outcome and a local cost reservation are independent evidence.
package struct AgentLongTaskDelivery: Sendable {
    package enum Evidence: Equatable, Sendable {
        case saved, notSent, active, uncertain, rejected, cancelled, unverified
        /// Queue and journal both record this item as completed, but its
        /// stored result body is missing, corrupt or otherwise unreadable.
        /// It is never presented as saved and never silently skipped.
        case resultUnavailable
    }

    package struct Item: Identifiable, Sendable {
        package let id: UUID
        package let number: Int
        package let source: String
        package let state: AgentLongTaskItemState
        package let evidence: Evidence
        package let heldMicrosUSD: Int64?
        let estimatedMicrosUSD: Int64?

        /// `resultReadable` is the caller's read-only integrity probe for a
        /// completed step: the stored body was read back and passed the
        /// existing verification. It is required so no call site can claim a
        /// saved result without having checked the body.
        init(number: Int, step: AgentLongTaskStep, record: AgentExecutionRecord?,
             charge: AgentCostReservation?, compatible: Bool, active: Bool, needsReview: Bool,
             resultReadable: Bool) {
            self.number = number
            id = step.id
            source = step.source
            state = step.state
            heldMicrosUSD = compatible && charge?.state != .settled ? charge?.reservedMicrosUSD : nil
            estimatedMicrosUSD = compatible ? charge?.actualMicrosUSD : nil
            if !compatible {
                evidence = .unverified
            } else if step.state == .completed {
                if record?.state == .completed {
                    // A completed record alone is not proof: the body must
                    // still read back. Otherwise this item is missing.
                    evidence = resultReadable ? .saved : .resultUnavailable
                } else {
                    evidence = .unverified // No matching completed queue checkpoint.
                }
            } else if active {
                evidence = .active
            } else {
                switch record?.state {
                case .dispatching, .outcomeUnknown: evidence = .uncertain
                case .rejected: evidence = .rejected
                case .cancelledBeforeDispatch: evidence = .cancelled
                case .completed: evidence = .unverified // No matching queue checkpoint.
                case .prepared, nil:
                    evidence = charge == nil && !needsReview && step.state == .pending ? .notSent : .unverified
                }
            }
        }

        package var detail: String {
            let label: String
            switch evidence {
            case .saved: label = heldMicrosUSD == nil ? "结果已记录" : "结果已记录，费用待核"
            case .notSent: label = "尚未发送"
            case .active: label = "当前项处理中，结果未确认"
            case .uncertain: label = "可能已提交，费用待核；不会重发"
            case .rejected: label = "请求或响应被拒绝；不会重发，请核对账单"
            case .cancelled: label = "发送前已取消"
            case .unverified: label = "记录缺失或不符，请人工核对"
            case .resultUnavailable: label = "成果缺失或损坏，无法读取或校验；不会重发，请人工核对"
            }
            guard let heldMicrosUSD else { return label }
            return label + " · 本机预留 " + AgentLongTaskDelivery.dollars(heldMicrosUSD)
        }

        var missingLine: String {
            let skipped = evidence == .cancelled && heldMicrosUSD == nil ? "已跳过" : "需人工核对，已跳过"
            let tag: String
            if state == .omitted {
                tag = skipped
            } else if evidence == .resultUnavailable {
                tag = "成果缺失或损坏"
            } else {
                tag = "尚无交付"
            }
            return "- \(number). \(source)（\(tag)） · \(detail)"
        }
    }

    package let snapshot: AgentLongTaskSnapshot
    package let items: [Item]
    let model: String
    let pricing: String
    var restored: Bool = false

    private static func dollars(_ micros: Int64) -> String {
        String(format: "$%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(micros) / 1_000_000)
    }

    private static func total(_ amounts: [Int64]) -> Int64 {
        amounts.reduce(0) { current, amount in
            let next = current.addingReportingOverflow(amount)
            return next.overflow ? .max : next.partialValue
        }
    }

    package var summary: String {
        let saved = items.filter { $0.evidence == .saved }.count
        let lost = items.filter { $0.evidence == .resultUnavailable }.count
        let unsent = items.filter { $0.evidence == .notSent }.count
        let cancelled = items.filter { $0.evidence == .cancelled }.count
        let checking = items.filter {
            [.uncertain, .unverified, .rejected].contains($0.evidence)
                || ($0.heldMicrosUSD != nil && $0.evidence != .active)
        }.count
        var fields = ["已保存 \(saved) / \(items.count)"]
        if lost > 0 { fields.append("成果缺失 \(lost)") }
        if checking > 0 { fields.append("待核对 \(checking)") }
        if unsent > 0 { fields.append("尚未发送 \(unsent)") }
        if cancelled > 0 { fields.append("发送前取消 \(cancelled)") }
        if snapshot.omitted > 0 { fields.append("其中已跳过 \(snapshot.omitted)") }
        return fields.joined(separator: " · ")
    }

    package var budget: String {
        let receipts = items.compactMap(\.estimatedMicrosUSD)
        let estimate = receipts.isEmpty ? "暂无回执估算" : "本机回执估算 " + Self.dollars(Self.total(receipts))
        let holds = items.compactMap(\.heldMicrosUSD)
        let held = holds.isEmpty ? "" : " · 未结算预留 " + Self.dollars(Self.total(holds)) + "（不代表扣款）"
        return estimate + held + " · 预算 " + Self.dollars(snapshot.budgetMicrosUSD)
    }

    package var next: String {
        if restored && snapshot.phase != .finished {
            return "这是备份中的进度，原设备可能已继续执行。为避免重复计费，本机只能核对、结束或导出，不能续跑。"
        }
        let first = items.first { $0.state == .pending }
        if let active = items.first(where: { $0.evidence == .active }) {
            return "第 \(active.number) 项正在处理，尚未确认结果。"
        }
        if snapshot.phase == .finished {
            // A missing or corrupt result is reported before anything else:
            // it is not a saved result and it blocks a complete export.
            if let lost = items.first(where: { $0.evidence == .resultUnavailable }) {
                return "任务已结束，不会续跑。第 \(lost.number) 项成果缺失或损坏，无法读取或校验，不能导出完整交付单；请核对工作区后重新打开 Pack。"
            }
            if let check = items.first(where: {
                $0.heldMicrosUSD != nil || [.uncertain, .rejected, .unverified].contains($0.evidence)
            }) {
                if check.evidence == .cancelled || check.evidence == .notSent {
                    return "任务已结束，不会续跑。请核对第 \(check.number) 项的本机预留。"
                }
                if check.evidence == .unverified {
                    return "任务已结束，不会续跑。请核对第 \(check.number) 项的本机记录。"
                }
                return "任务已结束，不会续跑。请先核对第 \(check.number) 项的服务商记录与账单。"
            }
            return snapshot.completed == items.count ? "全部结果已记录，可逐项查看或导出。" : "任务已结束，缺项不会补发。"
        }
        guard let first else { return "请核对本机任务记录。" }
        let at = "第 \(first.number) 项"
        if snapshot.phase == .needsReview {
            if first.evidence == .cancelled {
                let note = first.heldMicrosUSD == nil ? "" : "请核对本机预留。"
                return at + "发送前已取消。" + note + "可跳过这一项或结束任务。"
            }
            return at + "待核对。请先查服务商记录和账单，再决定是否跳过或结束。"
        }
        if [.uncertain, .rejected, .unverified].contains(first.evidence) {
            return at + "记录待核对，请先检查工作区和服务商账单。"
        }
        switch snapshot.phase {
        case .queued:
            if snapshot.waitingForNetwork { return at + "等待联网；请保持 Pack 运行。" }
            if snapshot.retryAfter != nil { return at + "等待钥匙串可用。" }
            return at + "排队中。"
        case .paused:
            // Skipping changes the queue cursor, not the provider's receipt.
            if first.evidence == .notSent,
               let skipped = items.first(where: { $0.state == .omitted && $0.evidence == .uncertain }) {
                return "第 \(skipped.number) 项已跳过，费用仍待核。请先查服务商记录和账单，不要重发该项。"
                    + "可从" + at + "继续（尚未发送），可能产生费用。"
            }
            return "可从" + at + "继续；继续可能产生费用。"
        case .budget: return at + "等待重新批准预算。"
        case .expired: return at + "需要重新授权执行时间。"
        case .blocked: return at + "暂停，请检查模型、凭证和工作区。"
        case .finished, .needsReview: return "请核对任务记录。"
        }
    }

    var header: [String] {
        var fields = ["# 任务交付单 · " + snapshot.title, summary, next, budget,
                      "任务编号：" + snapshot.id.uuidString + " · " + model + " · 计价 " + pricing]
        // A completed step whose body cannot be read is a missing item, not a
        // pending-fee note: it is listed here so an export never hides it.
        let missing = items.filter { $0.state != .completed || $0.evidence == .resultUnavailable }
            .map(\.missingLine)
        if !missing.isEmpty { fields.append("## 缺项\n\n" + missing.joined(separator: "\n")) }
        let pendingFees = items.filter {
            $0.state == .completed && $0.evidence != .resultUnavailable
                && ($0.heldMicrosUSD != nil || $0.evidence == .unverified)
        }
        if !pendingFees.isEmpty {
            fields.append("## 已有结果的待核记录\n\n" + pendingFees.map {
                "- \($0.number). \($0.source) · \($0.detail)"
            }.joined(separator: "\n"))
        }
        return fields
    }
}
