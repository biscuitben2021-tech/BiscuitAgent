import Foundation

/// Builds and maintains a "sticky preamble" — a small, durable summary of the
/// user's original ask plus any explicitly stated constraints — that survives
/// `ContextCompactor` so the agent never silently forgets load-bearing
/// constraints from old turns.
///
/// Why this exists: `ContextCompactor` rolls old turns into a model-generated
/// summary. The summary aims to preserve goals/constraints, but the LLM is
/// not 100% reliable, and a constraint stated 80 turns ago can vanish without
/// trace if the summary skips it. `MemoryExtractor` is a second-line defense,
/// but it captures facts about the USER, not arbitrary task constraints
/// stated in this conversation. The sticky preamble is a third, deterministic
/// line of defense: extract the first user message + any sentences containing
/// constraint markers ("must", "only", "remember", "always", "never",
/// "do not", "should", "required", "important", etc.) and inject them into
/// every system prompt. Even if the compaction summary loses a constraint,
/// the preamble carries it forward verbatim.
///
/// Token discipline: the rendered block is capped at ~600 tokens so the cost
/// is small and fixed regardless of session length. Sentences are deduped
/// (case-insensitive) so the same constraint stated twice across the
/// conversation only takes one slot.
@MainActor
enum StickyPreambleExtractor {
    /// Hard cap on the rendered preamble in characters. ~600 tokens at the
    /// 4 chars/token rule of thumb. Picked so even on the longest sessions
    /// the preamble stays a small, fixed line item in the context budget.
    static let maxCharBudget = 2400

    /// Soft cap on a single constraint-line length so one runaway "must"
    /// sentence (paragraph quoted by the user, etc.) cannot eat the whole
    /// budget. Truncation keeps the leading clause, which is where the
    /// constraint marker lives in practice.
    static let maxConstraintLength = 240

    /// Markers that promote a sentence into the constraints list. Lower-cased
    /// because the matcher lower-cases the candidate sentence. Multi-word
    /// markers ("do not", "make sure") are matched as substrings; single
    /// words are matched with word-boundary checks so "must" matches "must"
    /// but not "mustard".
    static let constraintMarkers: [String] = [
        "must", "only", "always", "never", "remember", "required", "mandatory",
        "important", "do not", "don't", "should", "need to", "needs to",
        "make sure", "ensure", "keep ", "avoid",
    ]

    // MARK: - Public API

    /// Build the sticky preamble for a conversation from scratch.
    ///
    /// `messages` should be the conversation's full message list. Only
    /// `.user`-role messages are scanned; the first user message is also
    /// captured verbatim (truncated to a budget-sized prefix) as the
    /// "Original request" line. Returns nil when no user message has been
    /// sent yet AND no constraints were found.
    static func build(from messages: [AssistantMessage]) -> String? {
        let userMessages = messages.filter { $0.role == .user && !isPriorPreambleArtifact($0) }
        guard let firstUser = userMessages.first else { return nil }
        let firstText = sanitizeFirstMessage(firstUser.text)
        let constraints = extractConstraints(from: userMessages)
        return render(firstUserMessage: firstText, constraints: constraints)
    }

    /// Merge newly-discovered constraints from a slice of messages into an
    /// existing preamble. Used by `ContextCompactor` immediately before the
    /// verbatim turns are dropped: any constraint stated only in those turns
    /// gets absorbed into the preamble before the source disappears.
    ///
    /// If `existing` is nil and the slice contains the first user message,
    /// builds the preamble from scratch from the slice. The existing
    /// preamble's "Original request" line is preserved when present so a
    /// later compaction can't overwrite the genuine first user message with
    /// the head of a later compacted slice.
    static func merge(into existing: String?, scanning messages: [AssistantMessage]) -> String? {
        let userMessages = messages.filter { $0.role == .user && !isPriorPreambleArtifact($0) }
        if userMessages.isEmpty { return existing }

        let parsed = parse(existing)
        let firstText: String
        if let existingFirst = parsed.firstMessage, !existingFirst.isEmpty {
            firstText = existingFirst
        } else if let firstUser = userMessages.first {
            firstText = sanitizeFirstMessage(firstUser.text)
        } else {
            return existing
        }

        let newConstraints = extractConstraints(from: userMessages)
        let merged = dedupePreservingOrder(parsed.constraints + newConstraints)
        return render(firstUserMessage: firstText, constraints: merged)
    }

    // MARK: - Private

    /// A `[Compacted summary of earlier conversation]` placeholder is stored
    /// as a `.user`-role message (see `ContextCompactor`). We must not treat
    /// it as a real user turn or its body would be hoisted as the
    /// "Original request" on a later compaction-merge call.
    private static func isPriorPreambleArtifact(_ msg: AssistantMessage) -> Bool {
        msg.text.hasPrefix(ContextCompactor.summaryTag)
    }

    private static func extractConstraints(from messages: [AssistantMessage]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for m in messages {
            for sentence in splitIntoSentences(m.text) {
                let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                let lower = trimmed.lowercased()
                let hits = constraintMarkers.contains { marker in
                    if marker.contains(" ") {
                        return lower.contains(marker)
                    } else {
                        return containsAsWord(lower, marker)
                    }
                }
                if !hits { continue }
                let key = lower
                if seen.insert(key).inserted {
                    out.append(truncate(trimmed, to: maxConstraintLength))
                }
            }
        }
        return out
    }

    /// Lightweight sentence splitter. We split on `.`, `!`, `?` and newlines
    /// (markdown bullets, numbered list items). Anything fancier (a real
    /// `NLTokenizer` pass) would be overkill — constraint markers like
    /// "must" / "only" / "remember" are well-formed sentence verbs that the
    /// dumb splitter handles correctly in the cases we care about.
    private static func splitIntoSentences(_ text: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        for ch in text {
            current.append(ch)
            if ch == "." || ch == "!" || ch == "?" || ch == "\n" {
                pieces.append(current)
                current = ""
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    /// Word-boundary substring match so "must" matches "must" but not
    /// "mustard" or "wanderlust". Boundaries are any non-letter / non-digit
    /// (whitespace, punctuation, or start/end of string).
    private static func containsAsWord(_ haystack: String, _ needle: String) -> Bool {
        var search = haystack.startIndex
        while let r = haystack.range(of: needle, range: search..<haystack.endIndex) {
            let beforeOK: Bool = {
                if r.lowerBound == haystack.startIndex { return true }
                let c = haystack[haystack.index(before: r.lowerBound)]
                return !(c.isLetter || c.isNumber)
            }()
            let afterOK: Bool = {
                if r.upperBound == haystack.endIndex { return true }
                let c = haystack[r.upperBound]
                return !(c.isLetter || c.isNumber)
            }()
            if beforeOK && afterOK { return true }
            search = r.upperBound
        }
        return false
    }

    private static func dedupePreservingOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items {
            let key = item.lowercased()
            if seen.insert(key).inserted { out.append(item) }
        }
        return out
    }

    private static func truncate(_ s: String, to max: Int) -> String {
        if s.count <= max { return s }
        let head = String(s.prefix(max - 1))
        return head + "…"
    }

    private static func sanitizeFirstMessage(_ text: String) -> String {
        // Strip tracking markers / conversation chrome that some chat
        // gateways (Telegram, Slack) prepend; keep the body. The single-line
        // collapse stops a multi-paragraph first message from blowing the
        // budget on its own.
        let collapsed = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return truncate(collapsed, to: maxCharBudget / 4)
    }

    private static func render(firstUserMessage: String, constraints: [String]) -> String? {
        if firstUserMessage.isEmpty && constraints.isEmpty { return nil }

        var bodyLines: [String] = []
        if !firstUserMessage.isEmpty {
            bodyLines.append("Original request: \(firstUserMessage)")
        }
        if !constraints.isEmpty {
            if !bodyLines.isEmpty { bodyLines.append("") }
            bodyLines.append("Constraints stated by the user (do NOT lose these as the conversation grows):")
            // Stop adding constraint lines once the running rendered body
            // would exceed `maxCharBudget`. The first user message is already
            // truncated to `maxCharBudget / 4`; this guards the constraints
            // list. Newest constraints are appended last and dropped first
            // because dedupePreservingOrder kept the original order — older
            // constraints survive a budget cap, which matches the "don't
            // lose what was said early" goal of this whole mechanism.
            var running = bodyLines.joined(separator: "\n").count
            for c in constraints {
                let candidate = "- \(c)"
                if running + candidate.count + 1 > maxCharBudget { break }
                bodyLines.append(candidate)
                running += candidate.count + 1
            }
        }

        let body = bodyLines.joined(separator: "\n")
        return "<sticky_preamble>\n\(body)\n</sticky_preamble>"
    }

    /// Parse a previously-rendered preamble back into its components so
    /// `merge(into:scanning:)` can fold new constraints into it without
    /// needing the original messages.
    private static func parse(_ preamble: String?) -> (firstMessage: String?, constraints: [String]) {
        guard let preamble else { return (nil, []) }
        var firstMessage: String?
        var constraints: [String] = []
        let originalRequestPrefix = "Original request: "
        let lines = preamble.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for line in lines {
            if line.hasPrefix(originalRequestPrefix) {
                firstMessage = String(line.dropFirst(originalRequestPrefix.count))
            } else if line.hasPrefix("- ") {
                constraints.append(String(line.dropFirst(2)))
            }
        }
        return (firstMessage, constraints)
    }
}
