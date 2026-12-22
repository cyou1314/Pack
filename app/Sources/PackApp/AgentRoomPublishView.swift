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

#if DEBUG
private struct AgentRoomReplyFixtureActions {
    let mayPublish: @MainActor () -> Bool
    let publish: @MainActor () async -> AgentRoomReplyOutcome
    var publicationIsSimulated = false
}

#endif
private struct AgentRoomReplyReviewSheet: View {
    @ObservedObject var state: AppState
    let review: AgentRoomReplyReview
    #if DEBUG
    var fixtureActions: AgentRoomReplyFixtureActions? = nil
    #endif
    let onAttempt: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sending = false
    @State private var outcome: AgentRoomReplyOutcome?

    private var publicationNotice: some View {
        Text("将以下完整文本以群主身份发送到该群聊。群聊成员可能读取此内容；来源标记不是服务商身份认证。不会附带原始 Prompt、账号凭证或历史记录。")
            .font(.system(size: 11)).foregroundStyle(.secondary)
    }

    var body: some View {
        let targetChanged = {
            #if DEBUG
            if let fixtureActions { return !fixtureActions.mayPublish() }
            #endif
            return state.agentReplyTarget() != review.target
        }
        VStack(alignment: .leading, spacing: 12) {
            Text("审阅 Agent 回复").font(.headline)
            Text("目标群聊：\(review.target.room)（#\(review.target.roomID)）")
                .font(.system(size: 13, weight: .semibold))
            Text("Hub：\(review.target.hubURL)")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .textSelection(.enabled)
            #if DEBUG
            if fixtureActions?.publicationIsSimulated == true {
                Text("仅在本机模拟确认此群聊的发布。不会发送到 Hub。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            } else {
                publicationNotice
            }
            #else
            publicationNotice
            #endif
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
                    #if DEBUG
                    if fixtureActions?.publicationIsSimulated == true {
                        Text("模拟发布已确认 · 未写入 Hub").foregroundStyle(.secondary)
                    } else {
                        Text("已发布 · 消息 #\(messageID)").foregroundStyle(.secondary)
                    }
                    #else
                    Text("已发布 · 消息 #\(messageID)").foregroundStyle(.secondary)
                    #endif
                case .uncertain:
                    Text("未获得可靠发布回执；消息可能已写入。请先到目标群聊核对，不要直接重发。")
                        .foregroundStyle(.orange)
                }
            } else if targetChanged() {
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
                        #if DEBUG
                        let result: AgentRoomReplyOutcome
                        if let fixtureActions {
                            result = await fixtureActions.publish()
                        } else {
                            result = await state.publishAgentReply(review.publication, to: review.target)
                        }
                        #else
                        let result = await state.publishAgentReply(
                            review.publication, to: review.target)
                        #endif
                        if case .notSent = result {} else { onAttempt() }
                        outcome = result
                        sending = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(sending || outcome != nil || targetChanged())
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 620, minHeight: 400)
        .interactiveDismissDisabled(sending)
    }
}

#if DEBUG
@MainActor
struct AgentRoomReplyFixtureReview: View {
    let state: AppState
    let publication: AgentReplyPublication
    let target: AgentRoomReplyTarget
    let mayPublish: @MainActor () -> Bool
    let publish: @MainActor () async -> AgentRoomReplyOutcome

    var body: some View {
        AgentRoomReplyReviewSheet(state: state,
            review: AgentRoomReplyReview(publication: publication, target: target),
            fixtureActions: AgentRoomReplyFixtureActions(mayPublish: mayPublish, publish: publish,
                                                        publicationIsSimulated: true),
            onAttempt: {})
    }
}

/// Retain the existing sheet through the send result. Every dismissal refers
/// to the sheet's own ID, so a late dismissal cannot cancel a newer review.
@MainActor
struct AgentCodexMentionReviewPresenter: ViewModifier {
    @ObservedObject var state: AppState
    @State private var presented: AgentCodexRoomTextRoute.Preview?

    func body(content: Content) -> some View {
        content
            .onChange(of: state.codexMentionReview, initial: true) { _, review in presented = review }
            .sheet(item: $presented) { item in
                AgentRoomReplyReviewSheet(state: state,
                    review: AgentRoomReplyReview(publication: item.publication, target: item.target),
                    fixtureActions: AgentRoomReplyFixtureActions(
                        mayPublish: { state.canConfirmCodexMentionReview(item.id) },
                        publish: { await state.confirmCodexMentionReview(item.id) }),
                    onAttempt: {})
                    .onDisappear { state.dismissCodexMentionReview(item.id) }
            }
    }
}
#endif
