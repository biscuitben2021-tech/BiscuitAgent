import Foundation

// MARK: - Memory Extractor
// Lightweight post-turn fact extractor. Hooks into AssistantService.onTurnComplete,
// runs a small utility LLM call to pull out new facts about the user, and writes
// them into memories.md via UserProfileStore.
//
// Mode is controlled by BiscuitsSettings.memoryUpdateMode:
//   .llmExtract — every turn, run the extractor (best quality, costs tokens)
//   .hybrid     — run every 3rd turn (middle ground)
//   .toolOnly   — never auto-extract; only the agent's user_profile_remember tool writes
//
// Regardless of mode, every turn appends a one-line summary to the events section
// (cheap, local-only, no LLM call).

@MainActor
final class MemoryExtractor {
    private weak var assistantService: AssistantService?
    private let profileStore: UserProfileStore
    private let settingsStore: BiscuitsSettingsStore

    /// Counts completed turns; used by the hybrid mode to fire every 3rd turn.
    private var turnCounter: Int = 0

    init(assistantService: AssistantService, profileStore: UserProfileStore, settingsStore: BiscuitsSettingsStore) {
        self.assistantService = assistantService
        self.profileStore = profileStore
        self.settingsStore = settingsStore
    }

    /// Wires this extractor into the assistant service so it fires after every turn.
    func attach() {
        assistantService?.delegates.add(self)
    }

    // MARK: - Turn Handling

    private func handleTurn(userText: String, assistantText: String) async {
        turnCounter += 1

        // Always log a one-line event summary regardless of mode (cheap, local-only).
        await logEvent(userText: userText)

        // Decide whether to run the LLM extractor based on mode.
        let mode = settingsStore.settings.memoryUpdateMode
        let shouldExtract: Bool
        switch mode {
        case .llmExtract: shouldExtract = true
        case .hybrid:     shouldExtract = (turnCounter % 3 == 0)
        case .toolOnly:   shouldExtract = false
        }

        guard shouldExtract else { return }
        await runExtraction(userText: userText, assistantText: assistantText)
    }

    private func logEvent(userText: String) async {
        // Truncate to a single line, max ~120 chars
        let line = userText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        let capped = line.count > 120 ? String(line.prefix(120)) + "…" : line
        let short = Redactor.scrubOrRedactSensitiveText(
            capped,
            replacement: "[REDACTED — possible secret in memory event]"
        )
        let date = Self.dateFormatter.string(from: Date())
        let entry = "\(date): \(short)"
        try? await profileStore.appendMemory(entry, section: .events)
    }

    /// Run extraction over a multi-turn transcript instead of a single
    /// user/assistant pair. Called by `ContextCompactor` right before it
    /// drops the verbatim turns so any user facts mentioned only in old
    /// messages still land in `memories.md`.
    func extractFromBatch(transcript: String) async {
        guard let svc = assistantService else { return }
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let currentMemories = await profileStore.loadMemories()
        let system = """
        You are a memory extraction assistant. Read the multi-turn conversation \
        transcript below and extract NEW facts about the user worth remembering \
        long-term. Output STRICT JSON only — no preamble, no commentary, no markdown fences.

        Schema:
        {
          "identity": ["facts about who the user is"],
          "projects": ["projects/work the user is currently doing"],
          "preferences": ["the user's stated likes, dislikes, working style"],
          "people": ["people mentioned in the user's life"],
          "facts": ["other concrete facts worth remembering"]
        }

        Rules:
        - Only include genuinely NEW facts not already present in the existing memories.
        - Use short third-person declarative sentences ("Uses Gmail.", "Lives in Tokyo.").
        - Skip ephemeral content (one-off questions, debugging back-and-forth).
        - If nothing is new, return all empty arrays.
        - Output MUST be parseable JSON. No prose, no code fences.
        """

        let user = """
        Existing memories:
        \(currentMemories)

        ---

        Conversation transcript (multi-turn, oldest first):

        \(Redactor.scrubSensitiveLines(trimmed, replacement: "[REDACTED — possible secret in compacted transcript]"))

        Extract any new facts as JSON.
        """

        guard let raw = await svc.utilityCompletion(system: system, user: user) else {
            BiscuitsLog.assistant.warning("MemoryExtractor.extractFromBatch: utilityCompletion returned nil")
            return
        }
        await applyExtraction(raw)
    }

    private func runExtraction(userText: String, assistantText: String) async {
        guard let svc = assistantService else { return }

        let currentMemories = await profileStore.loadMemories()
        let system = """
        You are a memory extraction assistant. Your job is to read a single conversation \
        turn and extract NEW facts about the user worth remembering long-term. \
        Output STRICT JSON only — no preamble, no commentary, no markdown fences.

        Schema:
        {
          "identity": ["facts about who the user is"],
          "projects": ["projects/work the user is currently doing"],
          "preferences": ["the user's stated likes, dislikes, working style"],
          "people": ["people mentioned in the user's life"],
          "facts": ["other concrete facts worth remembering"]
        }

        Rules:
        - Only include genuinely NEW facts not already present in the existing memories.
        - Use short third-person declarative sentences ("Uses Gmail.", "Lives in Tokyo.").
        - Skip ephemeral content (one-off questions, debugging back-and-forth).
        - If nothing is new, return all empty arrays.
        - Output MUST be parseable JSON. No prose, no code fences.
        """

        let user = """
        Existing memories:
        \(currentMemories)

        ---

        New conversation turn:

        USER: \(Redactor.scrubOrRedactSensitiveText(userText, replacement: "[REDACTED — possible secret in user turn]"))

        ASSISTANT: \(Redactor.scrubOrRedactSensitiveText(assistantText, replacement: "[REDACTED — possible secret in assistant turn]"))

        Extract any new facts as JSON.
        """

        guard let raw = await svc.utilityCompletion(system: system, user: user) else {
            BiscuitsLog.assistant.warning("MemoryExtractor: utilityCompletion returned nil — model produced no output or auth/network failed")
            return
        }
        await applyExtraction(raw)
    }

    // MARK: - JSON Parsing

    private func applyExtraction(_ raw: String) async {
        // Strip code fences if the model added them despite instructions
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            // Drop first fence line
            if let firstNewline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: firstNewline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // BUG FIX (HIGH): the raw LLM output was logged at `privacy: .public`,
            // which leaks user-pasted secrets into the unified system log. The
            // model's input interpolates raw `userText` and `assistantText`
            // verbatim, and when JSON instructions break the model often echoes
            // user-supplied tokens. Run the same canonical Redactor.scrub before
            // logging to match every other persistence sink.
            let safePrefix = Redactor.scrub(String(text.prefix(500)))
            BiscuitsLog.assistant.warning("MemoryExtractor: failed to parse JSON (first 500 chars): \(safePrefix, privacy: .public)")
            return
        }

        let mapping: [(String, UserProfileSection)] = [
            ("identity", .identity),
            ("projects", .projects),
            ("preferences", .preferences),
            ("people", .people),
            ("facts", .facts)
        ]

        for (key, section) in mapping {
            guard let arr = json[key] as? [Any] else { continue }
            for item in arr {
                guard let str = item as? String else { continue }
                let trimmed = Redactor.scrubOrRedactSensitiveText(
                    str.trimmingCharacters(in: .whitespacesAndNewlines),
                    replacement: "[REDACTED — possible secret in extracted memory]"
                )
                guard !trimmed.isEmpty else { continue }
                try? await profileStore.appendMemory(trimmed, section: section)
            }
        }
    }

    // MARK: - Helpers

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}

// MARK: - AssistantServiceDelegate

extension MemoryExtractor: AssistantServiceDelegate {
    func assistantService(_ service: AssistantService, turnCompletedWith userText: String, assistantText: String) {
        Task { @MainActor in
            await self.handleTurn(userText: userText, assistantText: assistantText)
        }
    }
}
