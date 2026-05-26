import Foundation

enum RequestComplexity: String {
    case trivial   // small talk, single short question, no recent tool chain
    case standard  // typical request — full prompt with retrieval but bounded budgets
    case complex   // long / multi-step / autonomous mode / mid-task continuation
}

enum ComplexityClassifier {

    /// Classify how much context this turn deserves.
    ///
    /// The previous implementation ran multi-pattern matching on every send
    /// (small-talk patterns, multi-step markers, mid-task detection) and could
    /// classify routine messages as `.trivial`, which silently skipped soul.md
    /// + memories.md. That risked persona/identity drift on borderline-trivial
    /// messages and contributed to the white-screen regression by adding work
    /// to the per-turn path.
    ///
    /// New behavior: autonomous mode → `.complex`; everything else → `.standard`.
    /// The `.trivial` path is no longer returned. The function signature is
    /// preserved so callers don't break.
    static func classify(userMessage: String, conversation: Conversation, autonomousMode: Bool = false) -> RequestComplexity {
        return autonomousMode ? .complex : .standard
    }

    /// Returns the names of any tools called in the most recent assistant turns.
    /// Used by `relevantToolDefinitions` so a mid-task continuation doesn't lose
    /// access to the tools it just used.
    static func recentToolCallNames(in conversation: Conversation, lookback: Int = 4) -> Set<String> {
        var names: Set<String> = []
        for msg in conversation.messages.suffix(lookback) {
            if let calls = msg.toolCalls {
                for call in calls { names.insert(call.name) }
            }
        }
        return names
    }
}
