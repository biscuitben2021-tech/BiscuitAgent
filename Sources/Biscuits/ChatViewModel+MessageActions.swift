import Foundation

extension ChatViewModel {
    // MARK: - Per-message hover actions

    /// Regenerate the assistant reply to the user prompt that preceded
    /// `assistantMessageID`. Walks back from the target assistant message to
    /// the nearest preceding `.user` message, slices everything from that
    /// user message (inclusive) onward off the active conversation, then
    /// re-sends the user prompt. No-op if already processing, no active
    /// conversation, or no preceding user message is found.
    func regenerate(from assistantMessageID: UUID) {
        guard !multiSessionManager.isEnabled else {
            errorMessage = "Use the session's fullscreen message actions in Multi-Session Mode."
            return
        }
        guard !isProcessing else {
            errorMessage = "Wait for the current response to finish before regenerating."
            return
        }
        guard var conv = activeConversation else { return }
        guard let assistantIdx = conv.messages.firstIndex(where: { $0.id == assistantMessageID }),
              conv.messages[assistantIdx].role == .assistant else { return }
        var userIdx = assistantIdx - 1
        while userIdx >= 0 && conv.messages[userIdx].role != .user { userIdx -= 1 }
        guard userIdx >= 0 else { return }
        // BUG FIX (HIGH): skip compacted-summary placeholder messages. After
        // compaction, the first "user" message is a synthetic summary injected
        // by ContextCompactor. Resending that as the user prompt produces
        // garbage output. Walk further back to find a real user message.
        while userIdx >= 0 && conv.messages[userIdx].text.hasPrefix(ContextCompactor.summaryTag) {
            userIdx -= 1
            while userIdx >= 0 && conv.messages[userIdx].role != .user { userIdx -= 1 }
        }
        guard userIdx >= 0 else {
            errorMessage = "Original prompt was compacted; cannot regenerate from here."
            return
        }
        let userText = conv.messages[userIdx].text
        conv.messages = Array(conv.messages.prefix(upTo: userIdx))
        conv.updatedAt = Date()
        activeConversation = conv
        if let i = conversations.firstIndex(where: { $0.id == conv.id }) {
            conversations[i] = conv
        }
        saveConversation(conv)
        inputText = userText
        send()
    }

    /// Load a user message's text back into the composer so the user can
    /// edit it before resending. Also slices the conversation back to BEFORE
    /// that user message so the resend produces a fresh turn rather than a
    /// duplicate. Does NOT auto-send — the user is editing.
    func editPrompt(from userMessageID: UUID) {
        guard !multiSessionManager.isEnabled else {
            errorMessage = "Use the session's fullscreen message actions in Multi-Session Mode."
            return
        }
        guard !isProcessing else {
            errorMessage = "Wait for the current response to finish before editing."
            return
        }
        guard var conv = activeConversation else { return }
        guard let userIdx = conv.messages.firstIndex(where: { $0.id == userMessageID }),
              conv.messages[userIdx].role == .user else { return }
        let userText = conv.messages[userIdx].text
        conv.messages = Array(conv.messages.prefix(upTo: userIdx))
        conv.updatedAt = Date()
        activeConversation = conv
        if let i = conversations.firstIndex(where: { $0.id == conv.id }) {
            conversations[i] = conv
        }
        saveConversation(conv)
        inputText = userText
    }
}
