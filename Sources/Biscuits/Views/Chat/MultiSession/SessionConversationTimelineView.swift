import SwiftUI

// MARK: - Session Conversation Timeline

/// Shared per-session conversation renderer used by both inline-expanded
/// and fullscreen multi-session views. It intentionally owns trace/action
/// alert state locally so hosts can keep their composer state machines
/// focused on per-session sends.
struct SessionConversationTimelineView: View {
    let session: MultiSession
    var eventStore: AgentEventStore?
    var emptyMessage: String = "No messages yet in this session."
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 12
    var onBranch: ((UUID) -> Bool)?
    var onRegenerate: ((UUID) -> Bool)?
    var onEditPrompt: ((UUID) -> Bool)?

    @State private var scrollProxy: ScrollViewProxy?
    @State private var tracingTurn: SessionTraceTurn?
    @State private var actionError: String?

    private struct SessionTraceTurn: Identifiable, Equatable {
        let id: UUID
        let conversationID: UUID
    }

    var body: some View {
        Group {
            let messages = session.conversation.messages
            if messages.isEmpty {
                emptyTimeline
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(messages) { message in
                                MessageBubbleView(
                                    message: message,
                                    eventStore: eventStore,
                                    onBranch: onBranch == nil ? nil : { msgID in
                                        guard onBranch?(msgID) == true else {
                                            actionError = "This session cannot branch from that message right now."
                                            return
                                        }
                                    },
                                    onRegenerate: onRegenerate == nil ? nil : { msgID in
                                        guard onRegenerate?(msgID) == true else {
                                            actionError = "This session cannot regenerate while it is running, or the selected message is not an assistant reply."
                                            return
                                        }
                                    },
                                    onEditPrompt: onEditPrompt == nil ? nil : { msgID in
                                        guard onEditPrompt?(msgID) == true else {
                                            actionError = "This session cannot edit that prompt right now."
                                            return
                                        }
                                    },
                                    onShowTrace: eventStore == nil ? nil : { msg in
                                        tracingTurn = SessionTraceTurn(
                                            id: msg.id,
                                            conversationID: session.conversation.id
                                        )
                                    }
                                )
                                .id(message.id)
                            }
                        }
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, verticalPadding)
                    }
                    .onAppear {
                        scrollProxy = proxy
                        scrollToBottom()
                    }
                    .onChange(of: messages.count) { _ in
                        scrollToBottom()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $tracingTurn) { turn in
            if let eventStore {
                TraceView(
                    eventStore: eventStore,
                    conversationID: turn.conversationID,
                    turnID: turn.id,
                    chatVM: nil,
                    isPresented: Binding(
                        get: { tracingTurn != nil },
                        set: { if !$0 { tracingTurn = nil } }
                    )
                )
            }
        }
        .alert(
            "Action unavailable",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
    }

    private var emptyTimeline: some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: "ellipsis.bubble")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(DesignSystem.muted)
            Text(emptyMessage)
                .font(DesignSystem.sans(12))
                .foregroundStyle(DesignSystem.muted)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scrollToBottom() {
        guard let proxy = scrollProxy,
              let last = session.conversation.messages.last else { return }
        proxy.scrollTo(last.id, anchor: .bottom)
    }
}
