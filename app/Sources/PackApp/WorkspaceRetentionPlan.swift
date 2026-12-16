import SwiftUI

/// Read-only, journal-v2 catalog projection. There is deliberately no transport,
/// file list or mutation capability in the result. A listing is NOT a lease.
struct WorkspaceRetentionPlan {
    enum State: Equatable { case cached, refreshing, stale, needsCheck }

    let state: State
    let versions: Int
    let branches: Int
    let repeatedRecords: Int
    let records: Int
    let reviewing: Bool
    let possibleUnconfirmedWrites: Bool

    // HistoryGraph rejects missing parents and cycles. In a finite DAG every
    // non-tip is an ancestor of at least one tip, including both sides of a
    // completed resolution. Count shared ancestors once, never by timestamp.
    var ancestors: Int { versions - branches }

    // A record is a physical publication, not a logical version or Drive byte.
    var estimatedSlots: Int? {
        guard state == .cached else { return nil }
        return max(0, HistoryGraph.writeLimit - records)
    }

    init(graph: HistoryGraph, cursor: HistoryCursor?, review: HistoryReview?, busy: Bool,
         needsCheck: Bool = false, possibleUnconfirmedWrites: Bool = false) {
        versions = graph.byID.count
        branches = graph.tips.count
        records = graph.recordCount
        repeatedRecords = records - versions
        reviewing = review != nil
        self.possibleUnconfirmedWrites = possibleUnconfirmedWrites

        // Uploads may already have written blocks with no visible revision yet.
        // Neither an in-flight write nor a pending review releases any references.
        if busy {
            state = .refreshing
        } else if needsCheck {
            state = .needsCheck
        } else if let cursor, graph.byID[cursor.id] == nil {
            state = .stale
        } else if let review {
            // The same logical revision can have another physical publication.
            // Comparing tips alone cannot detect a changed reviewed manifest.
            state = review.tips == graph.tips && review.cursor == cursor
                && graph.containsRecord(review.version)
                ? .cached : .stale
        } else {
            state = .cached
        }
    }

    var title: String {
        switch state {
        case .refreshing: return "保留预览 · 操作进行中，暂不估算"
        case .stale: return "保留预览 · 版本信息不一致，请刷新后核对"
        case .needsCheck: return "保留预览 · 目录待核对，暂不估算"
        case .cached:
            return "保留预览 · 上次目录可见 \(versions) 个版本 · 目录记录 \(records)/\(HistoryGraph.writeLimit)"
        }
    }

    var detail: String {
        let preserved = "保留全部已知分支、本机基线、正在核对的版本和进行中操作引用的数据。其他设备未同步和结果未确认的数据不能判定为可清理。"
        let uncertainty = "本次打开期间曾有上传结果未确认。重新读取目录不能证明未发布分块不存在，不会尝试清理或自动重传。"
        guard let slots = estimatedSlots else {
            var lines = ["结束操作后，请重新读取云端目录。本预览不会上传或删除。", preserved]
            if possibleUnconfirmedWrites { lines.append(uncertainty) }
            return lines.joined(separator: "\n")
        }
        var lines = ["仅按上次读取的列表估算，云端可能已变化。", preserved]
        if possibleUnconfirmedWrites { lines.append(uncertainty) }
        if branches > 1 { lines.append("\(branches) 个分支都保留，不会自动选取最新一版。") }
        if ancestors > 0 { lines.append("上次可见目录中有 \(ancestors) 个旧版本仍被后续版本引用。") }
        if repeatedRecords > 0 { lines.append("另有 \(repeatedRecords) 条重复记录，也计入写入上限。") }
        if reviewing { lines.append("正在核对的版本和本机基线不会被清理。") }
        if slots == 0 {
            lines.append("已达写入上限。保留旧空间，另建空间继续备份。")
        } else {
            lines.append("预计还可新增 \(slots) 条目录记录，不代表 Drive 剩余容量。")
        }
        return lines.joined(separator: "\n")
    }

    static let scope = "停止备份只影响本机本次会话。删除云端历史会影响同一账号的所有设备。本预览不会删除本机或云端数据。"
}

@MainActor
struct WorkspaceRetentionStatus: View {
    @ObservedObject var coordinator: HistoryCoordinator
    let graph: HistoryGraph

    var body: some View {
        let plan = WorkspaceRetentionPlan(graph: graph, cursor: coordinator.cursor,
                                          review: coordinator.review,
                                          busy: coordinator.busy || coordinator.auditingCatalog,
                                          needsCheck: coordinator.requiresCheck || coordinator.catalogAuditHasUncertainty,
                                          possibleUnconfirmedWrites: coordinator.possibleUnconfirmedWrites)
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: plan.detail)
                Text(verbatim: WorkspaceRetentionPlan.scope)
            }.frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text(verbatim: plan.title)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}
