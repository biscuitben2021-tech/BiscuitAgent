import Foundation
#if canImport(Darwin)
import Darwin
#endif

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
    /// Set when the checker actively self-corrected — e.g., the agent
    /// claimed a file at one path and we found it at another. Non-nil
    /// implies `status == .verified` (the claim is now de-facto true) but
    /// the correction is surfaced so the agent / UI can update its
    /// reference. Format: ("claimed", "actual").
    var corrected: (claimed: String, actual: String)?
    /// Set when the checker concluded the claim is genuinely false AND it
    /// has a concrete next-step instruction the agent should follow on its
    /// own to fix the gap (e.g., "the file is not in the workspace; call
    /// `document_create_pdf` with these args"). `AssistantService` reads
    /// this and re-enters the agent loop with the hint as a tool-result-
    /// style nudge instead of leaving the user to read a passive
    /// `Grounding check failed`.
    var selfHealHint: String?

    static func verified(_ claim: GroundingClaim, _ msg: String) -> GroundingResult {
        GroundingResult(claim: claim, status: .verified, message: msg, corrected: nil, selfHealHint: nil)
    }
    static func failed(_ claim: GroundingClaim, _ msg: String, selfHealHint: String? = nil) -> GroundingResult {
        GroundingResult(claim: claim, status: .failed, message: msg, corrected: nil, selfHealHint: selfHealHint)
    }
    static func unknown(_ claim: GroundingClaim, _ msg: String) -> GroundingResult {
        GroundingResult(claim: claim, status: .unknown, message: msg, corrected: nil, selfHealHint: nil)
    }
    static func corrected(_ claim: GroundingClaim, claimedPath: String, actualPath: String, _ msg: String) -> GroundingResult {
        GroundingResult(
            claim: claim, status: .verified, message: msg,
            corrected: (claimed: claimedPath, actual: actualPath), selfHealHint: nil
        )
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
    ///
    /// `conversationTouchedCredentials` flags whether ANY prior tool call in
    /// this conversation was a credentials-gated tool (the standard
    /// `AssistantToolRouter.isCredentialsGatedTool` predicate). When true the
    /// lesson-write path replaces the assistant snippet with a redaction
    /// placeholder so secrets the agent may have echoed never reach the
    /// cross-session `lessons.md` store. Matches the gate every other
    /// persistence channel applies.
    func check(messageText: String, conversationTouchedCredentials: Bool = false) async -> GroundingOutcome {
        let trimmed = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return GroundingOutcome(status: .unknown, results: [], note: nil)
        }
        guard let extractor = assistantService else {
            return GroundingOutcome(status: .unknown, results: [], note: nil)
        }

        // BUG FIX: Cap input size fed to the extractor LLM. A pathological
        // assistant message (10MB code dump, prompt-injection payload, etc.)
        // would otherwise push the extractor over the model's context window
        // and burn tokens. 32 KB is plenty to hold a typical multi-paragraph
        // turn while staying well inside common provider limits.
        let extractorInputCap = 32_768
        let boundedMessage = trimmed.count <= extractorInputCap
            ? trimmed
            : String(trimmed.prefix(extractorInputCap))

        let rawClaims = await extractClaims(from: boundedMessage, using: extractor)
        // BUG FIX: Cap claim count to prevent a runaway extractor (or a
        // prompt-injected message) from returning thousands of claims that
        // would all be verified sequentially against the bridge / event
        // store. 32 verifiable claims per turn is far above any realistic
        // ceiling for grounded prose.
        let claims = Array(rawClaims.prefix(32))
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
        appendLesson(originalText: trimmed, failures: failed, conversationTouchedCredentials: conversationTouchedCredentials)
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
        // Direct hit — claim agrees with reality.
        if let info = try? await bridge.fileInfo(path) {
            return .verified(claim, "Path \(info.path) exists (\(info.size) bytes)")
        }

        // Active self-correction layer 1: search by leaf name.
        // A common failure mode: the agent reports `/Documents/foo.pdf` but the
        // file actually landed at `/home/Workspace/Downloads/foo.pdf` (because
        // the document tools normalise unfamiliar paths under
        // `/home/Workspace/`). Find every file in the workspace tree whose
        // leaf matches and prefer one whose mtime is the most recent — that's
        // overwhelmingly the file the agent just wrote.
        let leaf = (path as NSString).lastPathComponent
        if !leaf.isEmpty, leaf != path {
            // Search from "/" so we cover all workspace-routed locations
            // (/home/Workspace/, /mnt/workspace/, /Workspace/, /root/) — not
            // just the agent's home dir which is the default when path is nil.
            if let actualPath = try? await bridge.search(query: leaf, path: "/", nameOnly: true)
                .first(where: { ($0.path as NSString).lastPathComponent == leaf })?.path {
                if let info = try? await bridge.fileInfo(actualPath) {
                    return .corrected(
                        claim,
                        claimedPath: path,
                        actualPath: actualPath,
                        "Path \(path) does not exist, but \(actualPath) does (\(info.size) bytes). Treating the claim as verified at the corrected path."
                    )
                }
            }
        }

        // Genuine miss. Emit an actionable self-heal hint so the agent can
        // retry on its own instead of leaving the user looking at a passive
        // "[X Grounding check failed]" line. The exact wording matters —
        // `AssistantService` injects this verbatim as a synthetic tool
        // result so the agent re-enters the loop with concrete next steps.
        let ext = (leaf as NSString).pathExtension.lowercased()
        let hint = Self.selfHealHint(forMissingPath: path, leaf: leaf, ext: ext)
        return .failed(
            claim,
            "Path \(path) does not exist in the workspace.",
            selfHealHint: hint
        )
    }

    /// Build a self-heal nudge that names the right tool for a missing file
    /// based on extension. Keeps the model from re-guessing wkhtmltopdf /
    /// pandoc / cupsfilter when there's a first-class document_create_*
    /// tool available. Returned text is dropped into the conversation as a
    /// synthetic tool result by `AssistantService` so it lands in the
    /// model's recent context window with high salience.
    static func selfHealHint(forMissingPath path: String, leaf: String, ext: String) -> String {
        let toolForExt: [String: String] = [
            "pdf": "document_create_pdf",
            "docx": "document_create_docx",
            "rtf": "document_create_rtf",
            "xlsx": "document_create_xlsx",
            "pptx": "document_create_pptx",
            "txt": "document_create_text", "md": "document_create_text",
            "html": "document_create_text", "htm": "document_create_text",
            "json": "document_create_text", "yaml": "document_create_text",
            "yml": "document_create_text", "xml": "document_create_text",
            "csv": "document_create_text", "tsv": "document_create_text",
            "ics": "document_create_text", "vcf": "document_create_text",
            "log": "document_create_text", "conf": "document_create_text"
        ]
        if let tool = toolForExt[ext] {
            return """
            The file \(path) you said you created does not exist in the workspace. Call `\(tool)` now with `filename: "\(leaf)"` and the full body content. The tool routes bare filenames to /home/Workspace/Downloads/ and writes through the bridge so the file appears in the Files app immediately. Do NOT shell out to wkhtmltopdf / pandoc / cupsfilter / libreoffice / chromium — those are blocked at terminal_run.
            """
        }
        return """
            The file \(path) you said you created does not exist in the workspace. Use `files_write` (for text) or the appropriate `document_create_*` tool (for binary formats) to actually create it. Then re-state the path so the user can locate it.
            """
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
    ///
    /// BUG FIX (2026-05-18 audit, HIGH): `lessons.md` is loaded into every
    /// future session's system prompt via the `lessonsBlock`. If the agent
    /// echoed a credentials-gated tool result (an OpenAI key, a private SSH
    /// pubkey, a vault entry) into its assistant text — even partially — the
    /// raw snippet would be persisted here and bled into every subsequent
    /// turn's context. This matches the threat model fix #98/#99/#150 closed
    /// for the replay store and SLL pipelines, reached through a fourth
    /// independent persistence channel. When the conversation has touched a
    /// credentials-gated tool, replace the assistant snippet with a fixed
    /// placeholder so the lesson is still recorded (the failure messages
    /// themselves are safe — they describe the kind of failure, not the
    /// assistant's prose) but the body is not.
    private func appendLesson(originalText: String, failures: [GroundingResult], conversationTouchedCredentials: Bool = false) {
        let formatter = ISO8601DateFormatter()
        let stamp = formatter.string(from: Date())
        let snippet: String
        if conversationTouchedCredentials {
            snippet = "[REDACTED — assistant text echoed after credentials-gated tool call]"
        } else {
            // BUG FIX (HIGH-3): even when the conversation never touched a
            // credentials-gated tool, the user may have pasted a credential
            // directly into chat ("use my OpenAI key sk-..."), and the
            // assistant message may echo or paraphrase it. Apply the same
            // sensitive-pattern scan that ConversationExporter uses — if any
            // marker appears in the snippet, redact rather than persist into
            // lessons.md (which is loaded into every future system prompt).
            let raw = originalText.count > 280 ? String(originalText.prefix(280)) + "…" : originalText
            snippet = Redactor.scrubOrRedactSensitiveText(
                raw,
                replacement: "[REDACTED — possible secret in failed-grounding message]"
            )
        }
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
                // BUG FIX: Tighten perms on existing files too. A legacy
                // lessons.md from a pre-fix-#91 install could still be
                // 0644; without this, every subsequent append would leave
                // the file world-readable even though new seed writes are
                // 0600. Cheap belt-and-suspenders setAttributes call.
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lessonsURL.path)
                let handle = try FileHandle(forWritingTo: lessonsURL)
                defer { try? handle.close() }
                try handle.seekToEnd()
                if let data = entry.data(using: .utf8) {
                    try handle.write(contentsOf: data)
                }
            } else {
                // TOCTOU guard (drift from fix #91 pattern): grounding lessons
                // quote observed tool outputs (file paths, URL responses,
                // shell stdout) that can include credentials or PII. Narrow
                // the seed write's birth mode to 0600 so the first-ever entry
                // is not briefly world-readable during rename→open.
                let oldMask = umask(0o077)
                defer { umask(oldMask) }
                try entry.write(to: lessonsURL, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: lessonsURL.path)
            }
        } catch {
            BiscuitsLog.assistant.warning("Grounding: failed to append lesson: \(error.localizedDescription)")
        }
    }
}
