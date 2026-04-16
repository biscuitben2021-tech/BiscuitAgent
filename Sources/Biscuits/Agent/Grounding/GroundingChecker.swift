import Foundation

// MARK: - Models

/// Kinds of factual claim the checker knows how to verify.
enum GroundingClaimKind: String, Codable {
    /// "I created /root/foo.txt", "the file at /etc/hosts", etc. Verified by
    /// `LinuxBridge.fileInfo`.
    case filePath = "file_path"
    /// "the function `foo` is at line 42 of bar.swift". Verified by reading
    /// the file and checking the symbol on that line.
    case lineNumber = "line_number"
    /// "the command printed `Hello world`". Verified loosely by checking
    /// whether any recent terminal_run-class tool was actually invoked.
    case commandOutput = "command_output"
    /// "I read https://example.com/x and found …". Verified loosely by
    /// checking whether any recent browser_/web_search tool was invoked.
    case url
}

/// One factual claim extracted from an assistant message. Decoded directly
/// from the LLM extractor's JSON output — every field is optional because
/// different claim kinds populate different fields.
struct GroundingClaim: Codable {
    let kind: GroundingClaimKind
    let path: String?
    let line: Int?
    let symbol: String?
    let url: String?
    let snippet: String?
    let detail: String?
}

/// Verification verdict for a single claim.
enum GroundingResultStatus { case verified, failed, unknown }

struct GroundingResult {
    let claim: GroundingClaim
    let status: GroundingResultStatus
    /// Human-readable explanation suitable for showing to the user.
    let message: String

    static func verified(_ claim: GroundingClaim, _ msg: String) -> GroundingResult {
        GroundingResult(claim: claim, status: .verified, message: msg)
    }
    static func failed(_ claim: GroundingClaim, _ msg: String) -> GroundingResult {
        GroundingResult(claim: claim, status: .failed, message: msg)
    }
    static func unknown(_ claim: GroundingClaim, _ msg: String) -> GroundingResult {
        GroundingResult(claim: claim, status: .unknown, message: msg)
    }
}

/// Aggregate outcome for one assistant message.
enum GroundingOutcomeStatus { case verified, corrected, unknown }

struct GroundingOutcome {
    let status: GroundingOutcomeStatus
    let results: [GroundingResult]
    /// Concatenated correction note. Non-nil when `status == .corrected`.
    let note: String?
}

// MARK: - Checker

/// Anti-hallucination ground checker. After the agent emits a final assistant
/// message, this service:
///   1. Asks a small LLM extractor for the *factual claims* in the message
///      (file paths, line numbers, command outputs, URLs).
///   2. Runs cheap deterministic checks via `LinuxBridge` and the event store
///      to confirm or refute each claim.
///   3. Either marks the message as "✓ verified" or replaces / annotates it
///      with a correction note, depending on the configured grounding mode.
///   4. Appends every correction event to a persistent `lessons.md` so a
///      future calibration pass can learn from past fabrications.
@MainActor
final class GroundingChecker {
    /// Weak ref to the assistant service so we can use its lightweight
    /// `utilityCompletion` (no tools, no streaming) for the extractor LLM call.
    weak var assistantService: AssistantService?

    /// Linux VM bridge — required for file existence + line-number checks.
    weak var linuxBridge: LinuxBridge?

    /// Event store. Used to scan recent tool calls for evidence backing
    /// command-output / URL claims.
    weak var eventStore: AgentEventStore?

    /// Append-only log of every correction event. The calibrator (or a future
    /// fine-tune pipeline) can read this back to learn what the agent has
    /// fabricated before.
    let lessonsURL: URL = BiscuitsStorage.directory(named: "v2/Grounding")
        .appendingPathComponent("lessons.md")

    /// How far back (seconds) to scan event-store entries for command/URL
    /// provenance. Wide enough to cover a multi-tool turn but tight enough to
    /// rule out claims pulled from old context.
    var recentEventWindow: TimeInterval = 120

    init() {}

    /// Run a grounding check on a candidate assistant message text. Returns
    /// the aggregate outcome — the caller (AssistantService) decides whether
    /// to mutate the message text in place (`pre_send`) or just append a note
    /// (`post_check`).
    func check(messageText: String) async -> GroundingOutcome {
        let trimmed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return GroundingOutcome(status: .unknown, results: [], note: nil)
        }
        guard let extractor = assistantService else {
            return GroundingOutcome(status: .unknown, results: [], note: nil)
        }

        let claims = await extractClaims(from: trimmed, using: extractor)
        if claims.isEmpty {
            // No verifiable claims found — nothing to flag, but also nothing
            // to verify. Treat as `.verified` so the bubble can show the pill
            // for "no fabrication risk on this turn".
            return GroundingOutcome(status: .verified, results: [], note: nil)
        }

        var results: [GroundingResult] = []
        for claim in claims {
            let result = await verify(claim: claim)
            results.append(result)
        }

        let failed = results.filter { $0.status == .failed }
        if failed.isEmpty {
            return GroundingOutcome(status: .verified, results: results, note: nil)
        }

        let note = failed
            .map { "• " + $0.message }
            .joined(separator: "\n")
        appendLesson(originalText: trimmed, failures: failed)
        return GroundingOutcome(status: .corrected, results: results, note: note)
    }

    // MARK: - Claim Extraction

    private static let extractionSystemPrompt = """
    You are a claim extractor. Your job is to read an assistant message and \
    extract verifiable factual claims about filesystem and VM state.

    Return ONLY a JSON array of claim objects. No prose. No markdown fence. \
    No explanations. If there are zero claims, return [].

    Each claim object has:
      "kind": one of "file_path", "line_number", "command_output", "url"
      "path": absolute or relative file path (for kind=file_path or kind=line_number)
      "line": integer line number (only for kind=line_number)
      "symbol": function/class/identifier name claimed to be at that line (only for kind=line_number)
      "url": the URL claimed (only for kind=url)
      "snippet": short snippet of the command output claimed (only for kind=command_output)
      "detail": short human description of what was claimed

    Extract:
      - Claims that a specific file exists, was created, modified, or read.
      - Claims that a specific symbol is on a specific line of a specific file.
      - Claims that a command produced a specific output.
      - Claims that a specific URL was visited or returned specific data.

    Skip:
      - Hypothetical examples ("you could write…", "for instance…").
      - Pure code blocks meant as illustration.
      - General knowledge ("Python uses indentation").
      - Suggestions, instructions, or future tense.
    """

    private func extractClaims(from message: String, using assistant: AssistantService) async -> [GroundingClaim] {
        let user = "Message to analyze:\n\n\"\"\"\n\(message)\n\"\"\""
        guard let response = await assistant.utilityCompletion(
            system: GroundingChecker.extractionSystemPrompt,
            user: user
        ) else { return [] }

        let cleaned = stripCodeFence(response)
        guard let data = cleaned.data(using: .utf8) else { return [] }
        do {
            return try JSONDecoder().decode([GroundingClaim].self, from: data)
        } catch {
            BiscuitsLog.assistant.warning("Grounding: claim extraction JSON decode failed: \(error.localizedDescription)")
            return []
        }
    }

    /// Tolerantly strip ```json or ``` fences from the LLM response so we can
    /// pass the inner JSON straight to JSONDecoder. Some weaker models still
    /// wrap JSON in fences even when told not to.
    private func stripCodeFence(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if !lines.isEmpty { lines.removeFirst() }  // drop opening ``` line
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Verification

    private func verify(claim: GroundingClaim) async -> GroundingResult {
        switch claim.kind {
        case .filePath:
            return await verifyFilePath(claim)
        case .lineNumber:
            return await verifyLineNumber(claim)
        case .commandOutput:
            return verifyCommandOutput(claim)
        case .url:
            return verifyURL(claim)
        }
    }

    private func verifyFilePath(_ claim: GroundingClaim) async -> GroundingResult {
        guard let bridge = linuxBridge, let path = claim.path, !path.isEmpty else {
            return .unknown(claim, "No bridge or path; cannot verify file existence")
        }
        do {
            let info = try await bridge.fileInfo(path)
            return .verified(claim, "Path \(info.path) exists (\(info.size) bytes)")
        } catch {
            return .failed(claim, "Path \(path) does not exist on the VM")
        }
    }

    private func verifyLineNumber(_ claim: GroundingClaim) async -> GroundingResult {
        guard let bridge = linuxBridge, let path = claim.path, let line = claim.line, line > 0 else {
            return .unknown(claim, "Missing bridge / path / line number")
        }
        do {
            let content = try await bridge.readFile(path)
            let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
            guard line <= lines.count else {
                return .failed(claim, "\(path) only has \(lines.count) lines; \(line) is out of range")
            }
            let actual = String(lines[line - 1])
            if let symbol = claim.symbol, !symbol.isEmpty {
                if actual.contains(symbol) {
                    return .verified(claim, "`\(symbol)` is at \(path):\(line)")
                }
                // Search for the symbol elsewhere in the file so the correction
                // points to the real location instead of a flat "wrong".
                if let idx = lines.firstIndex(where: { $0.contains(symbol) }) {
                    let realLine = idx + 1
                    return .failed(claim, "`\(symbol)` is actually at \(path):\(realLine), not \(line)")
                }
                return .failed(claim, "`\(symbol)` is not present in \(path)")
            }
            return .verified(claim, "\(path):\(line) exists")
        } catch {
            return .failed(claim, "Could not read \(path): \(error.localizedDescription)")
        }
    }

    private func verifyCommandOutput(_ claim: GroundingClaim) -> GroundingResult {
        guard let store = eventStore else {
            return .unknown(claim, "No event store; cannot trace command outputs")
        }
        let since = Date().addingTimeInterval(-recentEventWindow)
        let events = store.query(type: .toolCall, since: since, limit: 100)
        let ran = events.contains { event in
            guard let name = event.toolName else { return false }
            return name.contains("terminal") || name.contains("run") || name.contains("exec") || name.contains("shell")
        }
        if ran {
            return .verified(claim, "A recent terminal/run tool call backs this output claim")
        }
        return .failed(claim, "No recent terminal_run produced any output to back this claim")
    }

    private func verifyURL(_ claim: GroundingClaim) -> GroundingResult {
        guard let store = eventStore else {
            return .unknown(claim, "No event store; cannot trace URL provenance")
        }
        let since = Date().addingTimeInterval(-recentEventWindow)
        let events = store.query(type: .toolCall, since: since, limit: 100)
        let fetched = events.contains { event in
            guard let name = event.toolName else { return false }
            return name.hasPrefix("browser_") || name.contains("search") || name.contains("fetch") || name.contains("web_")
        }
        if fetched {
            return .verified(claim, "A recent browser/search tool call backs this URL claim")
        }
        return .failed(claim, "No recent browser_* or web_search produced any URL to back this claim")
    }

    // MARK: - Lessons log

    /// Append a single corrected-message entry to `lessons.md`. Best-effort —
    /// errors are logged and swallowed so a flaky disk write never breaks a
    /// real chat turn.
    private func appendLesson(originalText: String, failures: [GroundingResult]) {
        let formatter = ISO8601DateFormatter()
        let stamp = formatter.string(from: Date())
        let snippet = originalText.count > 280 ? String(originalText.prefix(280)) + "…" : originalText
        var entry = "## \(stamp) — corrected\n"
        entry += "**Original:** \(snippet.replacingOccurrences(of: "\n", with: " "))\n"
        for f in failures {
            entry += "- \(f.message)\n"
        }
        entry += "---\n\n"
        do {
            let dir = lessonsURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: lessonsURL.path) {
                let handle = try FileHandle(forWritingTo: lessonsURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                if let data = entry.data(using: .utf8) {
                    try handle.write(contentsOf: data)
                }
            } else {
                try entry.write(to: lessonsURL, atomically: true, encoding: .utf8)
            }
        } catch {
            BiscuitsLog.assistant.warning("Grounding: failed to append lesson: \(error.localizedDescription)")
        }
    }
}
