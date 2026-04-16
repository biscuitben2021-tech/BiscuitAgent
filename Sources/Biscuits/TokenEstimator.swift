import Foundation
import NaturalLanguage

/// More accurate token estimation using NLTokenizer instead of the naive text.count / 4 heuristic.
/// NLTokenizer word count × 1.3 is empirically closer to BPE token counts for English text.
/// Falls back to text.count / 4 if NLTokenizer is unavailable.
enum TokenEstimator {
    /// Estimate token count for a text string.
    static func estimate(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        var wordCount = 0
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { _, _ in
            wordCount += 1
            return true
        }
        // If NLTokenizer returned 0 words (unlikely for non-empty text), fall back
        guard wordCount > 0 else { return max(1, text.count / 4) }
        // BPE tokens ≈ 1.3× word count for English (subword splits on long/compound words)
        return max(1, Int(Double(wordCount) * 1.3))
    }

    /// Estimate token count for an AssistantMessage including tool calls and results.
    static func estimateMessage(_ message: AssistantMessage) -> Int {
        var n = estimate(message.text)
        if let calls = message.toolCalls {
            for call in calls {
                n += estimate(call.name)
                for (k, v) in call.arguments {
                    n += estimate(k) + estimate(v.description)
                }
            }
        }
        if let result = message.toolResult {
            n += estimate(result.content)
        }
        return n
    }
}
