import Foundation

/// Protocol for receiving events from AssistantService. Replaces the single-subscriber
/// closure callbacks (onConversationDidChange, onTurnComplete, onTurnCompleteWithConversation)
/// with a multi-subscriber delegate pattern via MulticastDelegate.
///
/// Default implementations are empty so conformers opt-in to only the events they need.
@MainActor
protocol AssistantServiceDelegate: AnyObject {
    /// Called whenever the conversation mutates during send() — after each model turn
    /// and each tool result.
    func assistantService(_ service: AssistantService, conversationDidChange conversation: Conversation)

    /// Called after every successful turn with the user's text and the assistant's final text.
    /// Used by MemoryExtractor for post-turn fact extraction.
    func assistantService(_ service: AssistantService, turnCompletedWith userText: String, assistantText: String)

    /// Called after every successful turn with the full conversation context.
    /// Used by WorkflowTracker to extract tool call patterns.
    func assistantService(_ service: AssistantService, turnCompletedFor conversation: Conversation, userText: String)

    /// Called when the grounding checker detects an actively-falsifiable
    /// claim (a file the agent said it created but isn't on disk) AND
    /// has a concrete next-step `hint` that should fix the gap. The
    /// expected implementation is to feed `hint` straight back through
    /// `send(...)` — like the user typed it — so the agent re-enters the
    /// loop, calls the right tool, and the missing artifact appears.
    /// `originalUserText` is the user prompt that started the failed
    /// turn (so the conversation can be tagged for telemetry).
    func assistantService(_ service: AssistantService, requestsAutoRetry hint: String, originalUserText: String)
}

extension AssistantServiceDelegate {
    func assistantService(_ service: AssistantService, conversationDidChange conversation: Conversation) {}
    func assistantService(_ service: AssistantService, turnCompletedWith userText: String, assistantText: String) {}
    func assistantService(_ service: AssistantService, turnCompletedFor conversation: Conversation, userText: String) {}
    func assistantService(_ service: AssistantService, requestsAutoRetry hint: String, originalUserText: String) {}
}
