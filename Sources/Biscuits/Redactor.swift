import Foundation

/// Canonical credentials/PII scrubber used by every persistent leak channel.
/// the project guardrails documents that ReplayStore, FTS5, ChatHistoryMarkdownExporter,
/// ConversationExporter, MemoryExtractor, MemoryIngestionPipeline,
/// ContextCompactor, SkillReflector, SkillEvolver, SelfLearningCoordinator,
/// AuditListView, SelfCritiqueService, and EgressLog CSV export are ALL
/// supposed to apply the same redaction rules — but the audit found 10+ sites
/// with hand-rolled, subtly-divergent pattern lists. This file is the single
/// source of truth.
///
/// Two-arm policy per the project guardrails "Security Considerations":
///   1. When a conversation touched a credentials-gated tool, replace
///      tool-role text with `[REDACTED — credentials-gated tool output]`.
///   2. Replace assistant-role text matching sensitive patterns with
///      `[REDACTED — assistant text echoed after credentials-gated tool call]`.
///
/// Independent of conversation context, modern access-token shapes are
/// scrubbed everywhere — `sk-`, `sk-ant-`, `ghp_`, `gho_`, `ghs_`, `xoxb-`,
/// `xoxp-`, `AKIA`, `ASIA`, AWS secrets, `eyJ` JWTs, basic-auth in URLs,
/// SSH private keys, etc.
enum Redactor {

    // MARK: - Public API

    /// Scrub a free-form string for sensitive token patterns. Safe to call
    /// on any text — pure regex replacement, no I/O, no allocations beyond
    /// the result string.
    static func scrub(_ text: String) -> String {
        var result = text
        for pattern in tokenPatterns {
            result = pattern.applying(to: result)
        }
        return result
    }

    /// Returns true when `text` contains either a modern token shape handled by
    /// `scrub(_:)` or a legacy prose marker ("password", "PRIVATE KEY",
    /// "Authorization: Bearer", etc.) that should trigger wholesale redaction
    /// in persistence sinks.
    static func containsSensitiveContent(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if scrub(text) != text { return true }
        return containsLegacySensitiveKeyword(text)
    }

    /// Scrub token-shaped secrets and, when any token/legacy marker is present,
    /// replace the whole text with the supplied placeholder. Use this when a
    /// partial scrub would leave too much context around a secret-bearing
    /// assistant/user/tool line.
    static func scrubOrRedactSensitiveText(_ text: String, replacement: String) -> String {
        guard !text.isEmpty else { return text }
        let scrubbed = scrub(text)
        if scrubbed != text || containsLegacySensitiveKeyword(scrubbed) {
            return replacement
        }
        return scrubbed
    }

    /// Per-line variant for generated documents such as SKILL.md. Preserves
    /// safe surrounding context while replacing only the lines that carry a
    /// secret marker.
    static func scrubSensitiveLines(_ text: String, replacement: String) -> String {
        guard !text.isEmpty else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.map { line in
            scrubOrRedactSensitiveText(String(line), replacement: replacement)
        }.joined(separator: "\n")
    }

    /// Recursively scrub a structured tool argument/result value. Tool
    /// arguments are often objects (headers, env vars, request bodies), so
    /// callers must not rely on top-level string-only handling.
    static func scrub(_ value: ToolValue) -> ToolValue {
        switch value {
        case .string(let text):
            return .string(scrub(text))
        case .array(let values):
            return .array(values.map(scrub))
        case .object(let object):
            return .object(object.mapValues(scrub))
        case .number, .boolean, .null:
            return value
        }
    }

    /// Scrub arguments for persistent surfaces. Non-gated tools keep their
    /// shape with token-like strings redacted recursively. Credentials-gated
    /// tools drop the argument map entirely (except `credentials_list`, whose
    /// args do not include secret material) because short passwords and secret
    /// names often do not match any token regex.
    static func scrubToolCallArguments(toolName: String, arguments: [String: ToolValue]) -> [String: ToolValue] {
        let scrubbed = arguments.mapValues(scrub)
        guard isCredentialsGatedTool(toolName), toolName != "credentials_list" else {
            return scrubbed
        }
        return [:]
    }

    /// Convenience wrapper for the conversation-history redaction policy.
    /// Returns the redaction placeholder for credentials-gated tool output;
    /// runs the token-pattern scrub on assistant text that follows.
    static func redact(role: RoleHint, text: String, conversationTouchedCredentials: Bool) -> String {
        switch role {
        case .tool:
            if conversationTouchedCredentials {
                return "[REDACTED — credentials-gated tool output]"
            }
            return scrub(text)
        case .assistant:
            let scrubbed = scrub(text)
            if conversationTouchedCredentials
                && (scrubbed != text || containsLegacySensitiveKeyword(scrubbed)) {
                return "[REDACTED — assistant text echoed after credentials-gated tool call]"
            }
            return scrubbed
        case .user, .system:
            // User and system text are scrubbed for tokens (a user might
            // paste a key by accident) but never replaced wholesale.
            return scrub(text)
        }
    }

    /// Role hint for the two-arm redaction policy. Matches `AssistantMessage`'s
    /// own `.role` cases but doesn't depend on it so this file stays
    /// import-light and reusable from non-chat persistence sinks.
    enum RoleHint {
        case user, assistant, tool, system
    }

    // MARK: - Pattern Table

    /// Each entry is a regex + replacement template. Patterns are intentionally
    /// permissive on prefix recognition — the goal is to redact *too aggressively*
    /// rather than miss a real secret. Compiled once at first use.
    private struct Pattern {
        let regex: NSRegularExpression
        let replacement: String

        init(_ source: String, options: NSRegularExpression.Options = [], replacement: String) {
            // Force-try here is justified — the table is a compile-time
            // constant, a malformed pattern is a programmer error caught
            // by the unit test below.
            self.regex = try! NSRegularExpression(pattern: source, options: options)
            self.replacement = replacement
        }

        func applying(to s: String) -> String {
            let ns = s as NSString
            let range = NSRange(location: 0, length: ns.length)
            return regex.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: replacement)
        }
    }

    /// Token patterns scrubbed everywhere. Order matters — longest/most-specific
    /// prefixes first so shorter catch-alls can't preempt them.
    private static let tokenPatterns: [Pattern] = [
        // Anthropic API keys
        Pattern(#"sk-ant-[a-zA-Z0-9_\-]{20,}"#, replacement: "[REDACTED:anthropic-key]"),
        // Stripe live / test keys (must precede generic sk- to avoid collision)
        Pattern(#"sk_(?:live|test)_[A-Za-z0-9]{20,}"#, replacement: "[REDACTED:stripe-key]"),
        Pattern(#"rk_(?:live|test)_[A-Za-z0-9]{20,}"#, replacement: "[REDACTED:stripe-restricted-key]"),
        // BUG FIX: OpenRouter (sk-or-) must precede the generic OpenAI pattern,
        // which otherwise catches sk-or-* via its optional prefix group.
        Pattern(#"sk-or-[a-zA-Z0-9_\-]{20,}"#, replacement: "[REDACTED:openrouter-key]"),
        // OpenAI API keys (sk-…, sk-proj-…, sk-svcacct-…, sk-admin-…).
        // This intentionally acts as the sk-* catch-all for any provider not
        // matched above.
        Pattern(#"sk-(?:proj-|svcacct-|admin-)?[a-zA-Z0-9_\-]{20,}"#, replacement: "[REDACTED:openai-key]"),
        // GitHub PATs (ghp_, gho_, ghs_, ghu_, ghr_) and fine-grained (github_pat_)
        Pattern(#"gh[pousr]_[A-Za-z0-9_]{30,}"#, replacement: "[REDACTED:github-token]"),
        Pattern(#"github_pat_[A-Za-z0-9_]{30,}"#, replacement: "[REDACTED:github-pat]"),
        // Slack tokens — xox[abprs]- and xapp- (app-level tokens for Socket Mode)
        Pattern(#"xox[abprs]-[A-Za-z0-9\-]{20,}"#, replacement: "[REDACTED:slack-token]"),
        // BUG FIX: Slack xapp- app-level tokens were not covered.
        Pattern(#"xapp-[A-Za-z0-9\-]{20,}"#, replacement: "[REDACTED:slack-app-token]"),
        // AWS access keys + secrets
        Pattern(#"(?:AKIA|ASIA)[A-Z0-9]{16}"#, replacement: "[REDACTED:aws-access-key]"),
        Pattern(#"aws_secret_access_key\s*[=:]\s*["']?[A-Za-z0-9/+]{40}"#, options: .caseInsensitive, replacement: "aws_secret_access_key=[REDACTED:aws-secret]"),
        // Google API keys (AIza…) and OAuth refresh tokens
        Pattern(#"AIza[A-Za-z0-9_\-]{30,}"#, replacement: "[REDACTED:google-api-key]"),
        Pattern(#"ya29\.[A-Za-z0-9_\-]{40,}"#, replacement: "[REDACTED:google-oauth-token]"),
        // JWT (header.payload.signature). Only the JSON header is guaranteed
        // to start with `eyJ`; payloads and signatures are arbitrary base64url.
        Pattern(#"eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#, replacement: "[REDACTED:jwt]"),
        // BUG FIX: SSH/PGP private key blocks — allow tokens both before AND after
        // `PRIVATE KEY` to match PGP (`BEGIN PGP PRIVATE KEY BLOCK-----`).
        Pattern(#"-----BEGIN [A-Z ]*PRIVATE KEY[A-Z ]*-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY[A-Z ]*-----"#, replacement: "[REDACTED:private-key]"),
        // Basic-auth in URLs — broadened to match non-HTTP schemes (postgresql://, mysql://, etc.)
        Pattern(#"([a-zA-Z][a-zA-Z0-9+.\-]*://)[^:\s/@]+:[^@\s/]+@"#, replacement: "$1[REDACTED:basic-auth]@"),
        // BUG FIX: generic api_key/access_token/Authorization patterns made case-insensitive
        // and allowing optional JSON quotes around the value so `"api_key":"secret"` matches.
        Pattern(#"([Aa][Pp][Ii][_-]?[Kk][Ee][Yy]\s*["']?\s*[=:]\s*["']?)[\w\-\.]{16,}"#, replacement: "$1[REDACTED]"),
        Pattern(#"([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn]\s*:\s*[Bb][Ee][Aa][Rr][Ee][Rr]\s+)[\w\-\.]{16,}"#, replacement: "$1[REDACTED]"),
        Pattern(#"([Aa][Cc][Cc][Ee][Ss][Ss][_-]?[Tt][Oo][Kk][Ee][Nn]\s*["']?\s*[=:]\s*["']?)[\w\-\.]{16,}"#, replacement: "$1[REDACTED]"),
        // BUG FIX: DeepSeek keys use sk- prefix (same as OpenAI), not ds-.
        // The ds- pattern matched no real key. Removed — DeepSeek keys are
        // caught by the generic sk-* OpenAI pattern above.
        // Discord bot tokens (3 base64-ish segments separated by dots)
        // BUG FIX: middle segment can be 6 or 7 chars (grows with token age).
        Pattern(#"[MNO][A-Za-z\d]{23,30}\.[A-Za-z\d_\-]{6,7}\.[A-Za-z\d_\-]{27,}"#, replacement: "[REDACTED:discord-token]"),
        // Telegram bot tokens
        Pattern(#"\d{8,10}:[A-Za-z0-9_\-]{35}"#, replacement: "[REDACTED:telegram-token]"),
    ]

    private static let legacySensitiveKeywords: [String] = [
        "-----begin", "-----end",
        "private key", "secret",
        "password", "passwd", "api_key", "apikey", "token",
        "aws_secret", "aws_access",
        "authorization: bearer"
    ]

    private static func containsLegacySensitiveKeyword(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let lower = text.lowercased()
        return legacySensitiveKeywords.contains { lower.contains($0) }
    }

    // MARK: - Tool-name predicate

    /// Returns true when the tool is in the credentials-gated set. This is
    /// the canonical predicate; `AssistantToolRouter.isCredentialsGatedTool`
    /// delegates here so persistence sinks and dispatch policy cannot drift.
    static func isCredentialsGatedTool(_ name: String) -> Bool {
        if name.hasPrefix("credentials_") { return true }
        // BUG FIX: contacts_* returns full PII (names, emails, phones,
        // postal addresses). Without this gate, contact data leaks into
        // the replay store, FTS5 search index, memory graph, context
        // compactor, SLL reflector, and training data miner.
        if name.hasPrefix("contacts_") { return true }
        if name == "history_read" { return true }
        if name == "history_diff" || name == "history_snapshot" { return true }
        if name == "self_learn_request_credential" { return true }
        if name == "browseruse_evaluate" { return true }
        if name == "host_read_window" || name == "host_list_windows" || name == "host_applescript" { return true }
        // Screen recordings can capture passwords, banking sessions, 2FA codes.
        if name.hasPrefix("screen_record_") { return true }
        return false
    }
}
