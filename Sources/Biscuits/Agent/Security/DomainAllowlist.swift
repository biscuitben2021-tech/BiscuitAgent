import Foundation

/// Destination-aware egress policy. Works alongside the `PermissionMatrix` —
/// the matrix gates tools by NAME, this gates them by DESTINATION.
///
/// Rules (`patterns`) accept three shapes:
///   - `github.com`         → exact host match
///   - `*.github.com`       → subdomain wildcard (any depth)
///   - `@company.com`       → email domain match (for recipients)
///
/// An empty allowlist is treated as "no policy set" — nothing escalates. Once
/// the user adds even one pattern, any destination NOT covered triggers
/// escalation on external-write tools.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - The `patterns` array is private and the only writer is `setPatterns`,
//    which acquires `lock` before mutating.
//  - Every read accessor (`isActive`, `currentPatterns`, `allowsHost`,
//    `allowsRecipient`, `allowsAllDestinations`) acquires `lock` before
//    reading the array.
// All mutation is gated through the private `lock: NSLock`.
// Conversion to `actor` was considered but rejected: `EgressLogView`
// reads `DomainAllowlist.shared.isActive` from a SwiftUI computed
// property (synchronous), and `AssistantToolRouter` consults it in a
// synchronous permission-evaluation path.
final class DomainAllowlist: @unchecked Sendable {
    static let shared = DomainAllowlist()

    private let lock = NSLock()
    private var patterns: [String] = []

    private init() {}

    /// Replace the allowlist. Called by `AppCoordinator` whenever the user
    /// edits `settings.domainAllowlist`.
    func setPatterns(_ newPatterns: [String]) {
        lock.lock(); defer { lock.unlock() }
        patterns = newPatterns
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
            .map { p in
                // Strip leading "www." from patterns to match normalizeHost behavior.
                var normalized = p
                if normalized.hasPrefix("www.") { normalized = String(normalized.dropFirst(4)) }
                return normalized
            }
    }

    /// Returns the current snapshot. Useful for the settings UI.
    func currentPatterns() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return patterns
    }

    /// Is this allowlist configured? If false, the policy is "no opinion" —
    /// no escalation, no flagging. The user must opt in.
    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return !patterns.isEmpty
    }

    // MARK: - Matching

    /// True if the given hostname is covered by the allowlist.
    /// Case-insensitive. A leading `www.` is stripped before matching so
    /// `github.com` covers `www.github.com`.
    func allowsHost(_ host: String) -> Bool {
        let normalized = normalizeHost(host)
        guard !normalized.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        return patterns.contains { matchesHost(pattern: $0, host: normalized) }
    }

    /// True if the given recipient (bare email or "Name <addr>") is covered.
    /// Supports `@domain.com` patterns as well as full-host patterns.
    func allowsRecipient(_ recipient: String) -> Bool {
        let email = extractEmailAddress(recipient).lowercased()
        guard let at = email.lastIndex(of: "@") else { return false }
        let domain = String(email[email.index(after: at)...])
        lock.lock(); defer { lock.unlock() }
        return patterns.contains { pattern in
            if pattern.hasPrefix("@") {
                let bare = String(pattern.dropFirst()).lowercased()
                return matchesHost(pattern: bare, host: domain)
                    || matchesHost(pattern: "*." + bare, host: domain)
            }
            return matchesHost(pattern: pattern, host: domain)
        }
    }

    /// Check every destination referenced in a tool call. Returns true only
    /// when the call has at least one destination AND every destination is
    /// allowlisted. Missing destinations → false (caller shouldn't auto-demote).
    func allowsAllDestinations(in call: ToolCall) -> Bool {
        let destinations = DestinationExtractor.extract(from: call)
        guard !destinations.isEmpty else { return false }
        for d in destinations {
            switch d {
            case .host(let host):
                if !allowsHost(host) { return false }
            case .recipient(let rcpt):
                if !allowsRecipient(rcpt) { return false }
            }
        }
        return true
    }

    // MARK: - Helpers

    private func normalizeHost(_ host: String) -> String {
        var h = host.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("www.") { h = String(h.dropFirst(4)) }
        // Strip a trailing dot (FQDN form) so `github.com.` matches `github.com`.
        while h.hasSuffix(".") { h = String(h.dropLast()) }
        return h
    }

    private func extractEmailAddress(_ raw: String) -> String {
        // Handle "Name <addr@host>" form. Fail closed when multiple <...>
        // groups are present (prevents spoofing via decoration like
        // "<evil@evil.com> via <ok@safe.com>").
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lt = trimmed.firstIndex(of: "<"),
              let gt = trimmed.lastIndex(of: ">"),
              lt < gt else {
            return trimmed
        }
        let inner = String(trimmed[trimmed.index(after: lt)..<gt])
        // Reject if the inner text contains any embedded < or > — means
        // multiple groups or malformed input. Return the raw string so
        // the downstream lastIndex(of: "@") likely fails on garbage.
        if inner.contains("<") || inner.contains(">") || inner.contains(" ") || inner.contains(",") {
            return trimmed
        }
        return inner
    }

    private func matchesHost(pattern: String, host: String) -> Bool {
        if pattern == host { return true }
        // Bare pattern `github.com` covers `api.github.com` implicitly.
        if host.hasSuffix("." + pattern) { return true }
        // Explicit `*.github.com` wildcard.
        if pattern.hasPrefix("*.") {
            let suffix = String(pattern.dropFirst(2))
            if host == suffix { return true }
            if host.hasSuffix("." + suffix) { return true }
        }
        return false
    }
}

// MARK: - Destination extraction

enum ToolDestination: Hashable {
    case host(String)
    case recipient(String)
}

enum DestinationExtractor {
    /// Pull every user-visible destination out of a tool call. The list is
    /// used by `DomainAllowlist.allowsAllDestinations` and by the Phase 4 UI
    /// to render "agent wants to send data to X" prompts.
    static func extract(from call: ToolCall) -> [ToolDestination] {
        var out: [ToolDestination] = []

        // Email recipients — comma-separated in a single string.
        for key in ["to", "cc", "bcc", "recipient", "recipients"] {
            guard let raw = call.arguments[key]?.stringValue else { continue }
            let parts = raw.split(separator: ",")
            for p in parts {
                let trimmed = p.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    out.append(.recipient(trimmed))
                }
            }
        }

        // HTTP destinations.
        for key in ["url", "endpoint", "webhook", "webhook_url"] {
            guard let raw = call.arguments[key]?.stringValue else { continue }
            if let url = URL(string: raw), let host = url.host, !host.isEmpty {
                out.append(.host(host))
            }
        }

        // Outbound network peers (Agent Network tools) — peer platform+identifier.
        // The identifier may be an email, Telegram ID, Slack channel, etc. We
        // only record it if it parses as an email or URL — otherwise we don't
        // know the destination format to allowlist against.
        if let peer = call.arguments["peer_id"]?.stringValue
            ?? call.arguments["peer"]?.stringValue
            ?? call.arguments["peer_identifier"]?.stringValue {
            if peer.contains("@") {
                out.append(.recipient(peer))
            } else if let url = URL(string: peer), let host = url.host, !host.isEmpty {
                out.append(.host(host))
            }
        }

        return out
    }
}

// MARK: - External-write tool catalog

/// Catalog of tools that send data OUT of the user's environment. Used by the
/// egress chokepoint to decide whether destination matters. Complements the
/// `PermissionMatrix` (which gates by tool name glob) by adding a flag that
/// specifically means "this tool could exfiltrate."
///
/// Patterns here are glob-style just like the matrix. A tool matches if its
/// name satisfies any pattern.
enum ExternalWriteTools {
    static let patterns: [String] = [
        // Email
        "email_send", "email_reply", "email_forward",
        // Network peers
        "network_send_message", "network_send_file",
        // Gateway-originated sends (agent replying to platform user)
        "slack_send", "discord_send", "telegram_send", "whatsapp_send", "wecom_send",
        // Custom HTTP tools — the bridge handles specific verbs via
        // PermissionMatrix already, but POST/PUT/PATCH/DELETE are always
        // external-write. The `post_`/`put_`/etc. name-prefix rules in the
        // matrix mirror the same set.
        "custom__*__post_*", "custom__*__put_*",
        "custom__*__patch_*", "custom__*__delete_*",
        "custom__*__send_*", "custom__*__create_*",
        "custom__*__update_*", "custom__*__execute_*",
        // MCP external actions
        "mcp__*__*_send", "mcp__*__*_post", "mcp__*__*_publish",
        // Export tools — copy data out of the sandbox onto the host fs
        "export_file", "export_bulk", "export_chart", "export_image",
        // Host actions that can leak data
        "host_open_url",
        // Agent Network tools
        "network_send_*",
    ]

    /// True if this tool is classified as an external write (data leaves the
    /// user's machine).
    static func matches(_ toolName: String) -> Bool {
        for p in patterns where globMatches(pattern: p, name: toolName) {
            return true
        }
        return false
    }

    private static func globMatches(pattern: String, name: String) -> Bool {
        if pattern == name { return true }
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        if parts.count == 1 { return pattern == name }
        var remaining = name[name.startIndex...]
        for (idx, part) in parts.enumerated() {
            if part.isEmpty { continue }
            if idx == 0 {
                guard remaining.hasPrefix(part) else { return false }
                remaining = remaining.dropFirst(part.count)
            } else if idx == parts.count - 1 {
                guard remaining.hasSuffix(part) else { return false }
                remaining = remaining.dropLast(part.count)
            } else {
                guard let range = remaining.range(of: part) else { return false }
                remaining = remaining[range.upperBound...]
            }
        }
        return true
    }
}
