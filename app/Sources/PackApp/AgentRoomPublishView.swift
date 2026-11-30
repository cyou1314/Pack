import SwiftUI
import PackCore

struct AgentRoomReplyTarget: Equatable {
    let roomID: Int
    let room: String
    let hubURL: String
    let clientGeneration: Int
    let roomGeneration: Int
}

enum AgentRoomReplyOutcome: Equatable {
    case notSent(String)
    case published(Int)
    case uncertain
}

private struct AgentRoomReplyReview: Identifiable {
    let publication: AgentReplyPublication
    let target: AgentRoomReplyTarget
    var id: UUID { publication.id }
}

/// Both local API and native-account results enter the same explicit review.
/// Nothing is copied into a persistent room draft or sent before confirmation.
struct AgentRoomPublishButton: View {
    @ObservedObject var state: AppState
    let profile: AgentProfile
    let reply: String
    var actualModelID: String? = nil
    var available = true
    @State private var review: AgentRoomReplyReview?
    @State private var attempted = false
    @State private var preparationError = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("审阅并转发到群聊…") {
                preparationError = ""
                guard let target = state.agentReplyTarget() else {
                    preparationError = "当前房间未就绪或缺少群主凭证。"
                    return
                }
                do {
                    let publication = try AgentReplyPublication(
                        profile: profile, reply: reply, actualModelID: actualModelID)
                    review = AgentRoomReplyReview(publication: publication, target: target)
                } catch AgentReplyPublicationError.messageTooLarge {
                    preparationError = "完整回复超过群聊长度上限；请手动选择要转发的内容。"
                } catch {
                    preparationError = "回复或来源标记无效，未创建转发。"
                }
            }
            .disabled(!available || attempted || review != nil)
            if attempted {
                Text("本条回复已尝试发布；请在目标群聊核对，不会自动重发。")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if !preparationError.isEmpty {
                Text(preparationError)
                    .font(.system(size: 10)).foregroundStyle(.red)
            }
        }
        .sheet(item: $review) { item in
            AgentRoomReplyReviewSheet(state: state, review: item) {
                attempted = true
            }
        }
    }
}

private struct AgentRoomReplyReviewSheet: View {
    @ObservedObject var state: AppState
    let review: AgentRoomReplyReview
    let onAttempt: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sending = false
    @State private var outcome: AgentRoomReplyOutcome?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("审阅 Agent 回复").font(.headline)
            Text("目标群聊：\(review.target.room)（#\(review.target.roomID)）")
                .font(.system(size: 13, weight: .semibold))
            Text("Hub：\(review.target.hubURL)")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .textSelection(.enabled)
            Text("将以下完整文本以群主身份发送到该群聊。群聊成员可能读取此内容；来源标记不是服务商身份认证。不会附带原始 Prompt、账号凭证或历史记录。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: review.publication.body)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 180, idealHeight: 280)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))

            if let outcome {
                switch outcome {
                case .notSent(let message):
                    Text(message).foregroundStyle(.red)
                case .published(let messageID):
                    Text("已发布 · 消息 #\(messageID)").foregroundStyle(.secondary)
                case .uncertain:
                    Text("未获得可靠发布回执；消息可能已写入。请先到目标群聊核对，不要直接重发。")
                        .foregroundStyle(.orange)
                }
            } else if state.agentReplyTarget() != review.target {
                Text("房间或 Hub 已变化，请关闭后重新选择。").foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(outcome == nil ? "取消" : "关闭") { dismiss() }
                    .disabled(sending)
                Button(sending ? "发布中…" : "确认发布") {
                    guard !sending, outcome == nil else { return }
                    sending = true
                    Task {
                        let result = await state.publishAgentReply(
                            review.publication, to: review.target)
                        if case .notSent = result {} else { onAttempt() }
                        outcome = result
                        sending = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || outcome != nil || state.agentReplyTarget() != review.target)
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 620, minHeight: 400)
        .interactiveDismissDisabled(sending)
    }
}
