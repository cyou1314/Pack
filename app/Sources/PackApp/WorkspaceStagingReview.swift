import Foundation
import PackCore
import SwiftUI

/// Use only evidence the media picker has already authenticated in this
/// session. Names, timestamps and a directory prefix do not establish that
/// an interrupted download is abandoned. No locator or mutation is returned.
struct WorkspaceStagingReview {
    typealias Plan = WorkspaceLargeMediaArchive.Plan

    struct PendingSample {
        let epoch: UUID
        let destination: UUID
        let count: Int
    }

    enum State: Equatable {
        case busy, changed, unknown, catalogOnly
        case staged(files: Int, bytes: Int)
    }

    let state: State
    let pendingCount: Int?

    init(epoch: UUID, destination: UUID?, busy: Bool, pending: PendingSample?,
         selected: WorkspaceMediaRecoveryPreview?, restored: WorkspaceMediaRecoveryPreview?,
         stagedPlan: Plan?) {
        if busy {
            state = .busy
            pendingCount = nil
            return
        }
        guard let destination,
              pending.map({ $0.epoch == epoch && $0.destination == destination && $0.count >= 0 }) ?? true
        else {
            state = .changed
            pendingCount = nil
            return
        }

        let result = Self.classify(epoch: epoch, destination: destination, selected: selected,
                                   restored: restored, stagedPlan: stagedPlan)
        state = result
        pendingCount = result == .changed ? nil : pending?.count
    }

    private static func classify(epoch: UUID, destination: UUID, selected: WorkspaceMediaRecoveryPreview?,
                                 restored: WorkspaceMediaRecoveryPreview?, stagedPlan: Plan?) -> State {
        guard let selected else {
            return restored == nil && stagedPlan == nil ? .unknown : .changed
        }
        guard selected.sessionEpoch == epoch, selected.destinationWorkspace == destination,
              selected.item.archive == selected.plan.id, !selected.revision.isEmpty,
              selected.assets.allSatisfy({ $0.approvedSelection == selected.plan.id }),
              let checked = try? Plan(id: selected.plan.id, assets: selected.assets),
              checked == selected.plan else { return .changed }
        guard restored != nil || stagedPlan != nil else { return .catalogOnly }
        guard restored == selected, stagedPlan == checked else { return .changed }
        // The plan constructor has bounded every length and the total. These
        // are logical bytes at recovery, never a fresh disk or quota reading.
        return .staged(files: checked.assets.count, bytes: checked.assets.reduce(0) { $0 + $1.length })
    }

    var detail: String {
        switch state {
        case .busy:
            return "操作进行中，完成后再核对。"
        case .changed:
            return "登录、工作区或清单不一致。请核对账号，重新查看备份。"
        case .unknown:
            return "本次面板没有可核对的恢复记录，不代表磁盘上没有暂存文件。"
        case .catalogOnly:
            return "只核对了备份清单，不能据此计算本机暂存大小。"
        case .staged(let files, let bytes):
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            return "当前已核验的恢复记录：\(files) 个文件，合计 \(size)。这是恢复时的文件大小，不是可释放空间。需要保留的文件请先逐项「保存恢复副本…」。"
        }
    }

    static let safety = "暂不支持清理：无法确认旧下载是否已废弃或还在使用。这里不扫描目录，不移动或删除本机及云端文件。"
}

struct WorkspaceStagingStatus: View {
    let review: WorkspaceStagingReview

    var body: some View {
        DisclosureGroup("本机暂存检查（只读）") {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: review.detail)
                if let count = review.pendingCount, count > 0 {
                    Text("上次读取到 \(count) 项待续传。请按原编号核对，不要重新选择文件上传。")
                }
                Text(verbatim: WorkspaceStagingReview.safety)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }
}
