import Foundation

/// Message windowing and size estimation utilities extracted from AssistantService.
enum MessageWindowUtils {

    // MARK: - Sliding Window

    /// Returns a windowed slice of `msgs` containing the most recent `maxTurnPairs`
    /// user/assistant turn pairs, plus any tool messages whose `tool_use` parent is
    /// kept (so the model never sees an orphaned tool_result with no matching call).
    /// The first kept message is preceded by a one-line `<history_summary>` placeholder
    /// noting how many earlier turns were dropped — this is much cheaper than re-sending
    /// thousands of tokens of stale chat.
    ///
    /// `maxTurnPairs == 0` means "unlimited" (legacy behavior).
    static func windowedMessages(_ msgs: [AssistantMessage], maxTurnPairs: Int) -> [AssistantMessage] {
        guard maxTurnPairs > 0, !msgs.isEmpty else { return msgs }

        // Walk from the end, counting user→assistant pairs. Tool messages don't count
        // as "turns" but they MUST stay with their owning assistant turn.
        var pairsKept = 0
        var sawAssistantInCurrentPair = false
        var startIndex = msgs.count
        for i in stride(from: msgs.count - 1, through: 0, by: -1) {
            let m = msgs[i]
            if m.role == .user {
                pairsKept += 1
                startIndex = i
                if pairsKept >= maxTurnPairs && sawAssistantInCurrentPair { break }
                sawAssistantInCurrentPair = false
            } else if m.role == .assistant {
                sawAssistantInCurrentPair = true
                startIndex = i
            } else {
                // tool result — keep walking; it stays with its assistant
                startIndex = i
            }
        }

        if startIndex == 0 { return msgs }

        // Walk forward from startIndex to ensure we don't strand a tool_result whose
        // matching tool_use lives in a dropped assistant turn. If the kept slice starts
        // with a tool result, drop those leading orphans.
        var sliceStart = startIndex
        while sliceStart < msgs.count && msgs[sliceStart].role == .tool {
            sliceStart += 1
        }
        if sliceStart >= msgs.count { return msgs }

        let dropped = sliceStart
        var windowed = Array(msgs[sliceStart...])

        if dropped > 0 {
            // Insert a tiny system-style summary at the front so the model knows there's
            // history it can't see. We use a `.user` role marker because some providers
            // strip system messages mid-conversation.
            let summary = "<history_summary>The previous \(dropped) messages have been omitted to save tokens. Continue from the latest turn.</history_summary>"
            windowed.insert(AssistantMessage(role: .user, text: summary), at: 0)
        }

        return windowed
    }

    // MARK: - Tool Result Truncation

    /// Truncate a tool result so it doesn't bloat conversation history forever.
    /// Used when appending the tool message — the original full output is still
    /// available in the audit log / event store.
    static func truncatedToolResultForHistory(_ content: String, hardCap: Int = 2000) -> String {
        guard content.count > hardCap else { return content }
        let head = content.prefix(hardCap * 2 / 3)
        let tail = content.suffix(hardCap / 3)
        return "\(head)\n\n[…truncated \(content.count - hardCap) chars — full result preserved in tool audit log…]\n\n\(tail)"
    }

    // MARK: - Size Estimation

    /// Cheap on-the-wire byte estimate for a tool call's arguments. Used by the
    /// trace view to display request payload size on hover. Falls back to a
    /// description-based count if the arguments aren't JSON-serialisable (e.g.
    /// because of a non-JSON `ToolValue` shape).
    static func estimateToolInputBytes(_ args: [String: ToolValue]) -> Int {
        if let data = try? JSONEncoder().encode(args) {
            return data.count
        }
        return args.reduce(0) { $0 + $1.key.utf8.count + $1.value.description.utf8.count + 4 }
    }

    /// Rough char-count token estimate. Matches the heuristic used elsewhere
    /// (~4 chars per token). Used after compaction to reset `sessionTokenTotal`
    /// to a sane value before the next loop iteration.
    static func estimateConversationTokens(_ c: Conversation) -> Int {
        c.messages.reduce(0) { $0 + $1.tokenEstimate }
    }
}
