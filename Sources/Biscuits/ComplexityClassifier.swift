import Foundation

enum RequestComplexity: String {
    case trivial   // small talk, single short question, no recent tool chain
    case standard  // typical request — full prompt with retrieval but bounded budgets
    case complex   // long / multi-step / autonomous mode / mid-task continuation
}

enum ComplexityClassifier {

    /// Patterns that strongly imply small-talk or a one-shot factual question that
    /// needs none of the heavy context (memory retrieval, persona, soul). Matched
    /// case-insensitively against the trimmed message.
    private static let trivialPatterns: [String] = [
        "thanks", "thank you", "thx", "ty", "ok", "okay", "cool", "got it",
        "hi", "hello", "hey", "yo", "sup", "good morning", "good night", "goodnight",
        "what's the weather", "whats the weather", "what time", "what day", "what date",
        "yes", "no", "sure", "nope", "yep", "yeah", "alright"
    ]

    /// Words that signal multi-step intent. Their presence pushes a turn to `.complex`.
    private static let multiStepMarkers: [String] = [
        " then ", " after that", " followed by ", " next, ", " first, ", " second, ",
        " step 1", " step 2", " 1.", " 2.", " 3."
    ]

    /// Classify how much context this turn deserves. The result is used by
    /// `buildSystemPrompt` and `relevantToolDefinitions` to skip heavy sections
    /// for small-talk turns and load the full prompt for genuine multi-step work.
    static func classify(userMessage: String, conversation: Conversation, autonomousMode: Bool = false) -> RequestComplexity {
        let trimmed = userMessage.trimmedBiscuitsValue
        guard !trimmed.isEmpty else { return .standard }
        let lower = trimmed.lowercased()
        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count

        // Check whether the most recent assistant turn was a tool-using turn — if so,
        // we are in the middle of a task and even a one-word follow-up needs continuity.
        let recentMessages = conversation.messages.suffix(4)
        let inMidTask = recentMessages.contains { msg in
            (msg.role == .assistant && (msg.toolCalls?.isEmpty == false)) || msg.role == .tool
        }

        // Complex signals (in priority order)
        if autonomousMode { return .complex }
        if inMidTask && wordCount < 5 {
            // "yes" / "do it" / "continue" mid-task — needs full context to keep going
            return .complex
        }
        if wordCount >= 25 { return .complex }
        if multiStepMarkers.contains(where: { lower.contains($0) }) { return .complex }

        // Trivial signals — only if NOT in a tool chain
        if !inMidTask {
            if wordCount <= 8 { return .trivial }
            // Match short small-talk patterns precisely (the message IS the pattern,
            // not just contains it — "thank you for sending the report" is not trivial)
            if trivialPatterns.contains(where: { lower == $0 || lower == $0 + "!" || lower == $0 + "." || lower == $0 + "?" }) {
                return .trivial
            }
        }

        return .standard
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
