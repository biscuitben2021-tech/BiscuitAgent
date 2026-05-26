import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - TrainingDataMiner
//
// Passive collector that watches finished assistant turns and exports the
// "high-quality" ones as JSONL fine-tuning examples. Quality bar:
//   - Single-turn self-critique score >= 8 (or critique disabled).
//   - No tool errors among the calls inside the turn.
//   - The user's NEXT message contains no frustration markers.
//
// Output format is OpenAI fine-tuning JSONL — one JSON object per line:
//   {"messages": [{"role": "system", "content": "..."},
//                 {"role": "user", "content": "..."},
//                 {"role": "assistant", "content": "...", "tool_calls": [...]}]}
//
// Files are written to ~/Library/Application Support/Biscuits/v2/TrainingData/
// one file per day, and never leave the device on their own. The settings
// panel exposes Export / Delete-all so the user is in full control.

@MainActor
final class TrainingDataMiner: ObservableObject {

    // MARK: - Pending turn buffer

    /// One pending example per active conversation. We hold the latest finished
    /// turn until either the user sends a follow-up (so we can scan that text
    /// for frustration markers) or the staleness flush fires.
    private struct PendingTurn {
        let conversationID: UUID
        let userMessageID: UUID
        let assistantMessageID: UUID
        let recordedAt: Date
        let snapshot: TurnSnapshot
        let critiqueScore: Double
        let hadToolErrors: Bool
    }

    private struct TurnSnapshot {
        let systemPrompt: String
        let userMessage: String
        let assistantText: String
        let toolCalls: [ToolCall]
    }

    // MARK: - Public state

    /// Total examples persisted across all on-disk JSONL files. Recomputed
    /// after every successful append and after `deleteAll()` so the settings
    /// panel always reflects the current count without extra polling.
    @Published private(set) var collectedExampleCount: Int = 0
    /// Last write/export error surfaced to the settings panel.
    @Published private(set) var lastError: String?

    // MARK: - Wiring

    private let settingsStore: BiscuitsSettingsStore
    private let baseDirectory: URL
    private let fm = FileManager.default

    private var pendingByConversation: [UUID: PendingTurn] = [:]
    private var flushTimer: Timer?

    /// How long a buffered example waits for a follow-up before being promoted
    /// anyway. The user just walked away — absence of a follow-up is a clean
    /// signal in itself.
    private let pendingTTL: TimeInterval = 300

    /// Words the miner treats as frustration markers when they appear at the
    /// start of the next user message. Kept short and conservative so a
    /// long instruction that happens to mention "wrong" later doesn't burn
    /// the previous turn.
    private let frustrationMarkers: [String] = [
        "no", "nope", "wrong", "incorrect", "actually", "fix", "stop",
        "cancel", "redo", "ugh", "wtf", "broken", "fail", "failed",
        "didn't work", "doesnt work", "doesn't work", "that didn't work",
        "try again", "not what i", "you missed", "you forgot", "still wrong"
    ]

    init(
        settingsStore: BiscuitsSettingsStore,
        baseDirectory: URL = BiscuitsStorage.directory(named: "v2/TrainingData")
    ) {
        self.settingsStore = settingsStore
        self.baseDirectory = baseDirectory
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        recountFromDisk()
        startFlushTimer()
    }

    deinit { flushTimer?.invalidate() }

    var isEnabled: Bool { settingsStore.settings.collectTrainingData }
    var storageDirectory: URL { baseDirectory }

    // MARK: - Hook surface (called from ChatViewModel)

    /// Buffer the latest finished turn for evaluation. Called after every
    /// committed assistant response in any path (single-step, autonomous,
    /// platform gateway). Cheap — does not touch disk.
    ///
    /// - Parameters:
    ///   - conversation: The conversation as it stands at end of turn.
    ///   - systemPrompt: The system prompt that was sent to the model on the
    ///     final model call (read from `AssistantService.lastSystemPromptSnapshot`).
    ///   - critiqueScore: The most recent self-critique score (0–10), or
    ///     `nil` if self-critique was off — in which case the miner treats
    ///     the score as 10 and relies on the tool-error gate.
    func recordTurn(
        conversation: Conversation,
        systemPrompt: String,
        critiqueScore: Double?
    ) {
        guard isEnabled else { return }
        guard !isEphemeral(conversation) else { return }

        guard let pending = buildPendingTurn(
            conversation: conversation,
            systemPrompt: systemPrompt,
            critiqueScore: critiqueScore
        ) else { return }

        // Replace any older buffered turn for the same conversation — refinement
        // iterations call recordTurn multiple times and the latest one wins.
        pendingByConversation[pending.conversationID] = pending
    }

    /// Called when a brand new user message arrives. Scans it for frustration
    /// markers and either promotes the prior pending turn to disk or drops it.
    func evaluateFollowUp(conversationID: UUID, newUserText: String) {
        guard isEnabled else { return }
        guard let pending = pendingByConversation[conversationID] else { return }
        pendingByConversation[conversationID] = nil

        if containsFrustrationMarker(newUserText) {
            // Drop. The user wasn't happy with the prior turn — treat as
            // negative signal and don't pollute the dataset with it.
            return
        }
        promoteToDisk(turn: pending)
    }

    // MARK: - Building a pending turn

    private func buildPendingTurn(
        conversation: Conversation,
        systemPrompt: String,
        critiqueScore: Double?
    ) -> PendingTurn? {
        // Walk back from the end to find the latest user → assistant turn.
        guard let lastAssistantIdx = conversation.messages.lastIndex(where: {
            $0.role == .assistant && !$0.text.trimmedBiscuitsValue.isEmpty
        }) else { return nil }
        let lastAssistant = conversation.messages[lastAssistantIdx]

        // Find the user message that triggered this turn — last user message
        // before `lastAssistantIdx`.
        guard let lastUserIdx = conversation.messages[..<lastAssistantIdx]
            .lastIndex(where: { $0.role == .user }) else { return nil }
        let lastUser = conversation.messages[lastUserIdx]

        // Collect every tool call AND every tool result that fired between the
        // user message and the final assistant text. Multiple intermediate
        // assistant messages can issue tool calls before the final summary
        // message — accumulate them all so the JSONL line carries the full set.
        var aggregatedToolCalls: [ToolCall] = lastAssistant.toolCalls ?? []
        var sawToolError = false
        if lastUserIdx + 1 < lastAssistantIdx {
            for msg in conversation.messages[(lastUserIdx + 1)..<lastAssistantIdx] {
                if let calls = msg.toolCalls {
                    for call in calls where !aggregatedToolCalls.contains(where: { $0.id == call.id }) {
                        aggregatedToolCalls.append(call)
                    }
                }
                if msg.role == .tool, msg.toolResult?.isError == true {
                    sawToolError = true
                }
            }
        }

        let rawSnapshot = TurnSnapshot(
            systemPrompt: systemPrompt,
            userMessage: lastUser.text,
            assistantText: lastAssistant.text,
            toolCalls: aggregatedToolCalls
        )
        // BUG FIX: pass through credentials-gated assistant-text redaction
        // before the snapshot is buffered so the in-memory pendingByConversation
        // never holds the unredacted echo either.
        let snapshot = sanitizedSnapshot(for: rawSnapshot, conversation: conversation)
        return PendingTurn(
            conversationID: conversation.id,
            userMessageID: lastUser.id,
            assistantMessageID: lastAssistant.id,
            recordedAt: Date(),
            snapshot: snapshot,
            critiqueScore: critiqueScore ?? 10.0,
            hadToolErrors: sawToolError
        )
    }

    // MARK: - Quality gate

    private func meetsQualityBar(_ turn: PendingTurn) -> Bool {
        if turn.hadToolErrors { return false }
        if turn.critiqueScore < 8.0 { return false }
        if turn.snapshot.assistantText.trimmedBiscuitsValue.isEmpty { return false }
        if turn.snapshot.userMessage.trimmedBiscuitsValue.isEmpty { return false }
        // BUG FIX: any turn whose tool calls touched a credentials-gated tool
        // is dropped wholesale. Training-data JSONL persists indefinitely in
        // Application Support and ships out via `makeExportArchive`; mirroring
        // the redact-and-keep approach used by `ChatAutoSaver` /
        // `MemoryIngestionPipeline` would still leak the assistant's surrounding
        // prose (which can echo the secret). The OpenAI fine-tuning format also
        // serializes `tool_calls.function.arguments` verbatim, which for
        // credentials_write would carry the plaintext value. Defense-in-depth:
        // drop the entire turn. Per the project guardrails security posture, this miner
        // belongs in the persistent-leak-channel set alongside ReplayStore /
        // export / FTS5 / Memory / SLL.
        if turn.snapshot.toolCalls.contains(where: { AssistantToolRouter.isCredentialsGatedTool($0.name) }) {
            return false
        }
        return true
    }

    // MARK: - Credentials-gated text redaction

    private static let assistantRedactedPlaceholder = "[REDACTED — assistant text echoed after credentials-gated tool call]"

    /// Build a sanitized snapshot copy: when any tool call in the conversation
    /// is credentials-gated AND the assistant text matches a sensitive pattern,
    /// swap the assistant text for the redacted placeholder. The tool-call
    /// drop in `meetsQualityBar` already excludes turns that fire the gated
    /// tools directly — this catches the parallel case where the gated call
    /// fired earlier in the conversation and the assistant later prose echoes
    /// the decrypted value.
    private func sanitizedSnapshot(
        for snapshot: TurnSnapshot,
        conversation: Conversation
    ) -> TurnSnapshot {
        let conversationTouchedCredentials = conversation.messages.contains { msg in
            (msg.toolCalls ?? []).contains { call in
                AssistantToolRouter.isCredentialsGatedTool(call.name)
            }
        }

        let assistantText = conversationTouchedCredentials
            ? Redactor.scrubOrRedactSensitiveText(
                snapshot.assistantText,
                replacement: Self.assistantRedactedPlaceholder
            )
            : Redactor.scrubSensitiveLines(
                snapshot.assistantText,
                replacement: "[REDACTED — possible secret in training assistant message]"
            )

        return TurnSnapshot(
            systemPrompt: Redactor.scrubSensitiveLines(
                snapshot.systemPrompt,
                replacement: "[REDACTED — possible secret in training system prompt]"
            ),
            userMessage: Redactor.scrubSensitiveLines(
                snapshot.userMessage,
                replacement: "[REDACTED — possible secret in training user message]"
            ),
            assistantText: assistantText,
            toolCalls: snapshot.toolCalls.map { call in
                ToolCall(
                    id: call.id,
                    name: call.name,
                    arguments: Redactor.scrubToolCallArguments(
                        toolName: call.name,
                        arguments: call.arguments
                    )
                )
            }
        )
    }

    // MARK: - Promotion / disk write

    private func promoteToDisk(turn: PendingTurn) {
        guard meetsQualityBar(turn) else { return }
        guard let line = encodeOpenAIFineTuningLine(turn: turn) else { return }

        let url = currentDailyFile(date: turn.recordedAt)
        do {
            if !fm.fileExists(atPath: url.path) {
                // TOCTOU guard (drift from fix #91 pattern): each daily JSONL
                // file accumulates full OpenAI fine-tuning records — user
                // messages verbatim, tool call arguments, and assistant
                // responses. High sensitivity: users paste credentials,
                // PII, proprietary source into their turns. Narrow the
                // initial seed write's birth mode to 0600; subsequent
                // FileHandle appends inherit the file's mode.
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try Data().write(to: url)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
            collectedExampleCount += 1
            lastError = nil
        } catch {
            lastError = "Failed to append: \(error.localizedDescription)"
            BiscuitsLog.storage.error("TrainingDataMiner write failed: \(error.localizedDescription)")
        }
    }

    /// Public entry point for the idle scheduler. Promotes any pending turns
    /// regardless of TTL — when called from idle the user has clearly stopped
    /// adding follow-ups, so there's no reason to wait for the staleness timer.
    func flushPendingTurns() {
        guard isEnabled else { return }
        let allTurns = Array(pendingByConversation.values)
        pendingByConversation.removeAll()
        for turn in allTurns {
            promoteToDisk(turn: turn)
        }
    }

    /// Promote any pending entries older than `pendingTTL` even though no
    /// follow-up arrived. Absence of a follow-up after 5 minutes is a clean
    /// signal in itself — better to keep the example than lose it.
    private func flushStale() {
        guard isEnabled else { return }
        let cutoff = Date().addingTimeInterval(-pendingTTL)
        var stale: [PendingTurn] = []
        for (cid, turn) in pendingByConversation {
            if turn.recordedAt < cutoff {
                stale.append(turn)
                pendingByConversation[cid] = nil
            }
        }
        for turn in stale {
            promoteToDisk(turn: turn)
        }
    }

    private func startFlushTimer() {
        flushTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.flushStale() }
        }
    }

    // MARK: - Daily file path

    private func currentDailyFile(date: Date) -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        return baseDirectory.appendingPathComponent("\(f.string(from: date)).jsonl")
    }

    // MARK: - Frustration heuristics

    /// Returns true if the leading words of `text` look like a frustrated
    /// reaction to the previous assistant turn. Only the first ~12 words are
    /// scanned so a long unrelated instruction that happens to contain
    /// "wrong" later doesn't accidentally burn the prior turn.
    private func containsFrustrationMarker(_ text: String) -> Bool {
        let lower = text.lowercased().trimmedBiscuitsValue
        guard !lower.isEmpty else { return false }
        let head = lower.split(whereSeparator: { $0.isWhitespace })
            .prefix(12)
            .joined(separator: " ")
        for marker in frustrationMarkers {
            if head == marker { return true }
            if head.hasPrefix(marker + " ") { return true }
            if head.contains(" " + marker + " ") { return true }
            if head.hasSuffix(" " + marker) { return true }
        }
        return false
    }

    // MARK: - Ephemeral / incognito gate

    /// Hook for a future incognito-mode flag. Biscuits has no incognito mode
    /// today, so this always returns false — but the gate stays so the wiring
    /// doesn't have to change when one is added.
    private func isEphemeral(_ conversation: Conversation) -> Bool {
        false
    }

    // MARK: - JSONL encoding

    private func encodeOpenAIFineTuningLine(turn: PendingTurn) -> String? {
        var messages: [[String: Any]] = []
        let trimmedSystem = turn.snapshot.systemPrompt.trimmedBiscuitsValue
        if !trimmedSystem.isEmpty {
            messages.append(["role": "system", "content": trimmedSystem])
        }
        messages.append(["role": "user", "content": turn.snapshot.userMessage])

        var assistant: [String: Any] = [
            "role": "assistant",
            "content": turn.snapshot.assistantText
        ]
        if !turn.snapshot.toolCalls.isEmpty {
            assistant["tool_calls"] = turn.snapshot.toolCalls.map { call -> [String: Any] in
                [
                    "id": call.id,
                    "type": "function",
                    "function": [
                        "name": call.name,
                        "arguments": jsonString(from: call.arguments)
                    ]
                ]
            }
        }
        messages.append(assistant)

        let payload: [String: Any] = ["messages": messages]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    private func jsonString(from arguments: [String: ToolValue]) -> String {
        let obj = arguments.mapValues(\.jsonObject)
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    // MARK: - Settings panel API

    /// Recompute the example count by walking every JSONL file on disk and
    /// summing line counts. Cheap — runs at startup and after each delete.
    func recountFromDisk() {
        var total = 0
        if let urls = try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil) {
            for url in urls where url.pathExtension == "jsonl" {
                if let data = try? Data(contentsOf: url),
                   let s = String(data: data, encoding: .utf8) {
                    total += s.split(separator: "\n", omittingEmptySubsequences: true).count
                }
            }
        }
        collectedExampleCount = total
    }

    /// Every JSONL file currently on disk, sorted oldest → newest by filename
    /// (filenames are ISO dates so alphabetic == chronological).
    var dataFiles: [URL] {
        ((try? fm.contentsOfDirectory(at: baseDirectory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Concatenate every JSONL file into a single export bundle in the temp
    /// directory and return its URL. The settings panel hands this to a
    /// save panel so the user can drop the dataset wherever they like.
    func makeExportArchive() throws -> URL {
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("biscuits-training-\(UUID().uuidString.prefix(8)).jsonl")
        var combined = Data()
        for file in dataFiles {
            guard let d = try? Data(contentsOf: file), !d.isEmpty else { continue }
            combined.append(d)
            if combined.last != UInt8(ascii: "\n") {
                combined.append(UInt8(ascii: "\n"))
            }
        }
        // TOCTOU guard (drift from fix #91 pattern): exported combined JSONL
        // aggregates every promoted turn — user messages + tool args +
        // assistant output — into a single file in the system tmp directory
        // (broader reader surface than Application Support). Narrow the
        // birth mode to 0600 so concurrent tmp scanners never see it
        // world-readable.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try combined.write(to: tmp)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        return tmp
    }

    /// Wipe every JSONL file and clear the buffered queue. Used by the
    /// "Delete all" button in the settings panel.
    func deleteAll() {
        for file in dataFiles {
            try? fm.removeItem(at: file)
        }
        pendingByConversation.removeAll()
        collectedExampleCount = 0
        lastError = nil
    }

    /// Total bytes used by all JSONL files. Surfaced in the settings panel.
    var diskUsageBytes: Int64 {
        var total: Int64 = 0
        for file in dataFiles {
            if let attrs = try? fm.attributesOfItem(atPath: file.path),
               let size = attrs[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }
}
