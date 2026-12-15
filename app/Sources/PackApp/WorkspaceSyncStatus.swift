import Foundation
import PackCore

/// Keep retry policy and UI strings together. Only a known connectivity
/// error during the initial read-only catalogue request is retryable. Never
/// infer offline from authentication failures or an ambiguous Drive error.
enum WorkspaceSyncStatus {
    enum Stage { case listing, exporting, publishing }

    static func failure(_ error: Error, stage: Stage) -> WorkspaceSyncHealth.Failure {
        if stage == .publishing { return .conflict }
        if let problem = error as? GoogleConnectionError {
            switch problem {
            case .configuration, .expired, .revoked, .login, .unavailable: return .authentication
            case .drive: return .permission
            case .keychain: return .localStorage
            case .invalid: return .invalidData
            }
        }
        if stage == .listing, let code = (error as? URLError)?.code {
            switch code {
            case .notConnectedToInternet, .timedOut, .networkConnectionLost,
                 .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .network
            default: break
            }
        }
        if error is HistoryIssue { return .conflict }
        if error is CocoaError { return .localStorage }
        return .invalidData
    }

    static func detail(_ error: Error, stage: Stage) -> String {
        if stage == .publishing {
            return "备份结果未确认，云端可能已收到部分或全部内容。已暂停，不会自动重传。请先核对云端版本。"
        }
        if let issue = error as? HistoryIssue { return issue.localizedDescription }
        if let issue = error as? WorkspaceIssue { return issue.localizedDescription }
        if let issue = error as? GoogleConnectionError { return issue.localizedDescription }
        if stage == .exporting { return "本机快照未能导出，请检查内置 Hub、磁盘空间和数据。未上传。" }
        if failure(error, stage: stage) == .network {
            return (error as? URLError)?.code == .notConnectedToInternet
                ? "当前离线，本次未上传。" : "暂时无法连接云端，本次未上传。"
        }
        return "未能核对云端版本。请检查登录和同步空间，未上传。"
    }

    static func label(_ phase: WorkspaceSyncHealth.Phase, now: TimeInterval) -> String {
        switch phase {
        case .disabled: return "自动备份未开启"
        case .ready: return "每 5 分钟检查"
        case .syncing: return "正在备份并核对"
        case .waiting(_, let attempt, let retryAt):
            let next = Date().addingTimeInterval(max(0, retryAt - now))
            return "连接中断 · \(next.formatted(date: .omitted, time: .standard)) 第 \(attempt) 次重试"
        case .paused(let reason):
            switch reason {
            case .network: return "已暂停 · 网络重试次数用尽"
            case .authentication: return "已暂停 · 请核对登录"
            case .permission: return "已暂停 · 无法访问云端"
            case .clock: return "已暂停 · 计时异常"
            case .localStorage: return "已暂停 · 请检查本机存储"
            case .invalidData: return "已暂停 · 请核对数据"
            default: return "已暂停 · 请核对版本"
            }
        }
    }
}
