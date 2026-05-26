import Foundation
import Combine

// MARK: - Compaction Event

/// Emitted on `ContextCompactor.compactionEvents` after a compaction completes.
/// ChatViewModel listens to this so the chat banner can show "Compacted N
/// earlier turns into summary" right when it happens, even before the next
/// message is sent.
struct CompactionEvent: Equatable {
    let conversationID: UUID
    let segmentID: UUID
    let turnsCompacted: Int
    let timestamp: Date
}

// MARK: - Compactor

/// Replaces the oldest turns of a conversation with a single summary message
/// tagged `[Compacted summary of earlier conversation]` whenever the running
/// token total approaches `maxTokensPerConversation`. The original turns are
/// preserved in `Conversation.compactedHistory` so the user can expand the
/// chat banner and (optionally) restore them later.
///
/// The summary is injected as a `.user` role message (not `.system`) because
/// `AssistantService.buildOpenAIMessages` / `buildAnthropicMessages` /
/// `buildGoogleMessages` filter `.system` out of the chat history. The
/// `[Compacted summary of earlier conversation]\n…` prefix makes it clear
/// to the model that this isn't a fresh user request.
@MainActor
final class ContextCompactor {
    weak var assistantService: AssistantService?
    weak var settingsStore: BiscuitsSettingsStore?
    /// Optional profile store. When set, the compactor extracts memories from
    /// the about-to-be-compacted turns first so no facts are lost when the
    /// verbatim transcript is rolled into a summary.
    var userProfileStore: UserProfileStore?
    /// Optional memory extractor. Used to run a single batch extraction over
    /// the about-to-be-compacted transcript. Honors `memoryUpdateMode` — if
    /// the user disabled auto-extraction we don't sneak it in here either.
    weak var memoryExtractor: MemoryExtractor?
    /// Persists the conversation immediately after compaction so the
    /// `compactedHistory` blob is on disk by the time the user might quit.
    var conversationStore: ConversationStore = .shared

    /// Live stream of compaction events. ChatViewModel subscribes here so the
    /// banner can be triggered the moment compaction runs (the conversation's
    /// `compactedHistory` field is the source of truth for the banner state,
    /// but the event lets the UI animate the *transition*).
    let compactionEvents = PassthroughSubject<CompactionEvent, Never>()

    /// Marker prefix the model sees in the chat history. Spec wording lifted
    /// verbatim from improvement.md §3.
    static let summaryTag = "[Compacted summary of earlier conversation]"

    // MARK: - Public API

    /// Compact only if `sessionTokens` has crossed the active mode's threshold.
    /// Returns true when the conversation was modified.
    @discardableResult
    func compactIfNeeded(
        _ conversation: inout Conversation,
        sessionTokens: Int,
        budget: Int
    ) async -> Bool {
        guard budget > 0 else { return false }
        let mode = settingsStore?.settings.compactionMode ?? .conservative
        guard mode != .off else { return false }

        let baseRatio = max(0.3, min(settingsStore?.settings.compactionThreshold ?? 0.6, 0.95))
        let effectiveRatio: Double
        switch mode {
        case .off:          return false
        case .conservative: effectiveRatio = baseRatio
        case .aggressive:   effectiveRatio = baseRatio * 0.7
        }

        let rawTrigger = Double(budget) * effectiveRatio
        let trigger = rawTrigger < Double(Int.max) ? Int(rawTrigger) : Int.max
        guard sessionTokens >= trigger else { return false }
        return await compact(&conversation)
    }

    /// Force-compact regardless of token usage. Used by manual UI triggers and
    /// the per-turn cost guard in `AssistantService.send` after the budget cap.
    @discardableResult
    func compact(_ conversation: inout Conversation) async -> Bool {
        guard let service = assistantService else { return false }
        let mode = settingsStore?.settings.compactionMode ?? .conservative
        let recentToKeep = recentToKeep(for: mode)
        guard conversation.messages.count > recentToKeep + 1 else { return false }

        // Spec: summarize turns 1..N-10. Walk backwards from N-recentToKeep to a
        // safe split point so we don't bisect a partial assistant→tool round-trip.
        let initialSplit = conversation.messages.count - recentToKeep
        let splitIndex = safeSplitIndex(in: conversation.messages, startingAt: initialSplit)
        guard splitIndex > 0 else { return false }

        let oldMessages = Array(conversation.messages.prefix(splitIndex))
        let recentMessages = Array(conversation.messages.suffix(from: splitIndex))

        // 0. Sticky preamble refresh — fold any constraint lines stated in
        //    the about-to-be-dropped turns into the conversation's preamble
        //    BEFORE the verbatim text disappears. Defends against the
        //    "user said `must keep MIT license` 80 turns ago, the LLM
        //    summary forgot it, the agent later relicenses to GPL" failure
        //    mode the preamble exists to prevent. The merge preserves the
        //    original first-user-message and dedupes constraints, so a
        //    constraint stated repeatedly across many compaction cycles
        //    still only takes one slot in the rendered block.
        let refreshedPreamble = StickyPreambleExtractor.merge(
            into: conversation.stickyPreamble,
            scanning: oldMessages
        )
        conversation.stickyPreamble = refreshedPreamble

        // 1. Profile extraction MUST run before we drop the verbatim turns —
        //    spec §3 step 4: "no facts are lost". Honors memoryUpdateMode so a
        //    user who explicitly turned auto-extraction off doesn't get it
        //    sneaked in here as a side effect.
        await extractMemoriesIfEnabled(from: oldMessages)

        // 2. If the head of the old slice is itself a previous compaction
        //    summary, unwrap it so the new summary subsumes the old one.
        let priorSummary: String? = oldMessages.first.flatMap { first in
            guard first.role == .user, first.text.hasPrefix(Self.summaryTag) else { return nil }
            return first.text
        }

        let transcript = renderTranscript(oldMessages)

        let systemPrompt = """
        You are a conversation compactor. Read the transcript below and \
        produce a dense factual summary of ONLY what the agent needs to \
        continue the conversation. Preserve, in this order:
          1. The user's stated goals and decisions.
          2. Key decisions, conclusions, and commitments.
          3. File paths, URLs, and identifiers mentioned.
          4. Tools used and their key outcomes.
          5. Unresolved questions and pending action items.
          6. Named entities (people, projects, services).
        Use telegraphic style. No pleasantries, no filler, no repetition. \
        Hard limit: 400 tokens. Output the summary directly with no preamble \
        and no markdown headings.
        """

        let userPrompt: String
        if let priorSummary {
            userPrompt = """
            Below is a previous compaction summary followed by additional turns. \
            Produce a single new summary that subsumes both. Stay under 400 tokens.

            \(priorSummary)

            ADDITIONAL TURNS:
            \(transcript)
            """
        } else {
            userPrompt = """
            Compact the following conversation transcript into a dense summary:

            \(transcript)
            """
        }

        guard let raw = await service.utilityCompletion(system: systemPrompt, user: userPrompt) else {
            return false
        }
        let trimmed = raw.trimmedBiscuitsValue
        guard !trimmed.isEmpty else { return false }

        // Strip a stray leading tag if the model echoed it back, then re-tag
        // ourselves so we always emit the canonical wording.
        let cleaned = trimmed.hasPrefix(Self.summaryTag)
            ? String(trimmed.dropFirst(Self.summaryTag.count)).trimmedBiscuitsValue
            : trimmed
        let tagged = "\(Self.summaryTag)\n\(cleaned)"
        let summaryMessage = AssistantMessage(role: .user, text: tagged)

        // 3. Persist the verbatim originals on the conversation so the chat
        //    banner can expand them and the user can restore if needed.
        let segment = CompactedSegment(
            summary: cleaned,
            originalMessages: oldMessages
        )
        var history = conversation.compactedHistory ?? []
        history.append(segment)
        conversation.compactedHistory = history

        // 4. Replace in-memory turns with [summary] + recent.
        var newMessages: [AssistantMessage] = [summaryMessage]
        newMessages.append(contentsOf: recentMessages)
        conversation.messages = newMessages

        // 5. Save right away so the compacted blob hits disk before the next
        //    turn (which might be the one that triggers a crash/quit). Save
        //    failures are logged — silently dropping them risks losing the
        //    summary on crash and re-sending the full uncompacted history.
        let snapshot = conversation
        let store = conversationStore
        Task {
            do {
                try await store.save(snapshot)
            } catch {
                BiscuitsLog.assistant.error(
                    "ContextCompactor: failed to persist compacted conversation: \(error.localizedDescription)"
                )
            }
        }

        // 6. Notify subscribers (ChatViewModel) so the banner animates in.
        compactionEvents.send(CompactionEvent(
            conversationID: conversation.id,
            segmentID: segment.id,
            turnsCompacted: oldMessages.count,
            timestamp: segment.compactedAt
        ))

        return true
    }

    /// Restore a previously compacted segment back into the live conversation,
    /// removing the corresponding `[Compacted summary…]` placeholder. Used by
    /// the banner's "Restore" action in ChatView.
    @discardableResult
    func restore(segmentID: UUID, in conversation: inout Conversation) async -> Bool {
        guard var history = conversation.compactedHistory,
              let idx = history.firstIndex(where: { $0.id == segmentID }) else {
            return false
        }
        let segment = history.remove(at: idx)

        // Drop the matching summary placeholder if it's still at the head of
        // the live messages. We compare on the marker prefix because the
        // exact text was wrapped at the time of compaction and may include a
        // newer subsuming summary by now.
        var msgs = conversation.messages
        if let firstIdx = msgs.firstIndex(where: { $0.role == .user && $0.text.hasPrefix(Self.summaryTag) }) {
            msgs.remove(at: firstIdx)
            msgs.insert(contentsOf: segment.originalMessages, at: firstIdx)
        } else {
            msgs.insert(contentsOf: segment.originalMessages, at: 0)
        }
        conversation.messages = msgs
        conversation.compactedHistory = history.isEmpty ? nil : history

        let snapshot = conversation
        let store = conversationStore
        Task {
            do {
                try await store.save(snapshot)
            } catch {
                BiscuitsLog.assistant.error(
                    "ContextCompactor: failed to persist restored conversation: \(error.localizedDescription)"
                )
            }
        }
        return true
    }

    // MARK: - Helpers

    /// How many recent messages to keep verbatim under each mode. Spec asks
    /// for "turns 1..N-10" so conservative = 10; aggressive halves it.
    private func recentToKeep(for mode: CompactionMode) -> Int {
        switch mode {
        case .off:          return 999_999
        case .conservative: return 10
        case .aggressive:   return 6
        }
    }

    /// Walk backwards from `start` until we find a position where splitting
    /// won't separate an assistant tool_call message from its tool result.
    private func safeSplitIndex(in messages: [AssistantMessage], startingAt start: Int) -> Int {
        var idx = max(0, min(start, messages.count))
        while idx > 0 {
            // Don't split immediately after an assistant tool_call (the next
            // message is likely the tool result we shouldn't strand).
            let prev = messages[idx - 1]
            if prev.role == .assistant && prev.hasToolCalls {
                idx -= 1
                continue
            }
            // Don't split right before a tool result (it would be orphaned).
            if idx < messages.count, messages[idx].role == .tool {
                idx -= 1
                continue
            }
            break
        }
        return idx
    }

    // (Pattern list moved to the canonical `Redactor`. This file used to
    // ship a hand-rolled list missing every modern token format —
    // `sk-ant-`, `ghp_`, `AKIA`, `eyJ` JWTs, etc. Now uses `Redactor.scrub`
    // for assistant-role passes so the regex matches actual tokens, not
    // dictionary-of-five generic words.)

    private func renderTranscript(_ messages: [AssistantMessage]) -> String {
        // Build toolCallID -> tool name map and the credentials-touched flag.
        // Same pattern as ConversationExporter.scrubSensitiveContent /
        // ConversationSearchIndex.insertMessages (fix #159) /
        // SelfLearningCoordinator.renderMessageTextRedacted (fix #157).
        var toolNameByCallID: [String: String] = [:]
        for m in messages {
            for call in m.toolCalls ?? [] {
                toolNameByCallID[call.id] = call.name
            }
        }
        let conversationTouchedCredentials: Bool = messages.contains { msg in
            (msg.toolCalls ?? []).contains { call in
                AssistantToolRouter.isCredentialsGatedTool(call.name)
            }
        }

        var lines: [String] = []
        for m in messages {
            let label: String
            switch m.role {
            case .user: label = "USER"
            case .assistant: label = "ASSISTANT"
            case .tool: label = "TOOL"
            case .system: label = "SYSTEM"
            }
            var text = m.text.trimmedBiscuitsValue

            // Tool-role redaction: a tool result whose call name is
            // credentials-gated must NOT reach the LLM compactor or the
            // memory extractor — both paths persist the bytes downstream.
            if m.role == .tool,
               let callID = m.toolResult?.toolCallID,
               let toolName = toolNameByCallID[callID],
               AssistantToolRouter.isCredentialsGatedTool(toolName) {
                text = "[REDACTED — credentials-gated tool output]"
            } else if !text.isEmpty {
                // Assistant- AND user-role token scrubbing. CRITICAL FIX:
                // the old guard only ran on assistant text AND only when
                // the conversation already touched a credentials-gated
                // tool. That left two leaks open:
                //   (a) user-pasted credentials ("test this for me — sk-…")
                //       flowed straight into the LLM summary and from
                //       there into memories.md every future system prompt.
                //   (b) assistant-echoed tokens BEFORE any credentials-tool
                //       call leaked through.
                // Apply the canonical Redactor universally on assistant +
                // user text, and use the wholesale replacement only when a
                // credentials-gated tool actually fired (to avoid the
                // summary explaining the user's own scrubbed paste).
                if m.role == .assistant || m.role == .user {
                    let scrubbed = Redactor.scrub(text)
                    if scrubbed != text {
                        text = conversationTouchedCredentials
                            ? "[REDACTED — assistant text echoed after credentials-gated tool call]"
                            : scrubbed
                    }
                }
            }

            if !text.isEmpty {
                lines.append("\(label): \(text)")
            }
            if let calls = m.toolCalls, !calls.isEmpty {
                let names = calls.map(\.name).joined(separator: ", ")
                lines.append("\(label) (tool calls): \(names)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Run a single batch memory extraction over the about-to-be-compacted
    /// turns so user-facts mentioned only in old turns get a chance to land
    /// in `memories.md` before the verbatim transcript is dropped.
    private func extractMemoriesIfEnabled(from messages: [AssistantMessage]) async {
        guard let extractor = memoryExtractor else { return }
        guard let mode = settingsStore?.settings.memoryUpdateMode, mode != .toolOnly else { return }
        let transcript = renderTranscript(messages)
        guard !transcript.isEmpty else { return }
        await extractor.extractFromBatch(transcript: transcript)
    }
}
