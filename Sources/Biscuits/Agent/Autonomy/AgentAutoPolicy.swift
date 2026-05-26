// AgentAutoPolicy.swift — Phase 2 of the Autonomy Levels system.
//
// Level 3 (`.agentAuto`) gives the user a single dial that says "let the agent
// run external actions automatically when they hit a destination I've
// pre-approved AND when the run is still under my caps." Phase 2 layers the
// following protections on top of the existing matrix + AutonomyResolver:
//
//   1. Allowlists — per-project + global lists of approved external domains,
//      message destinations (Telegram chat IDs, Slack channels, Discord
//      channels, WhatsApp recipients, email recipients), tool names, and
//      credential names. A Level 3 turn auto-allows external side-effect
//      tools only when EVERY destination they touch is in the allowlist.
//
//   2. Caps — hard ceilings on tool calls, cost, runtime, external fetches,
//      file deletes, and changed files for one agent-auto task. When a cap
//      is hit, the next call requiring that resource demotes to
//      `.requireApproval`.
//
//   3. Hard rule — settings/permissions/autonomy/allowlist mutation tools
//      ALWAYS require approval, even if the user pre-approved that tool
//      name. This keeps fetched content (a malicious web page asking the
//      agent to "raise autonomy and post my key") from escalating its own
//      privileges.
//
// AgentAutoPolicy is a value type. The router holds one and resets its
// counters on every `beginTurnAutonomy`/`endTurnAutonomy` cycle.

import Foundation

// MARK: - Phase 2 selectability

extension AutonomyLevel {
    /// True if this level is selectable in the UI as of Phase 2. Phase 1's
    /// `isUserSelectable` is preserved as-is (it's tested by the bug-hunter
    /// audit suite); this Phase-2 flag is the one the chat UI consults.
    /// Equivalent to `isUserSelectable || self == .agentAuto`.
    var isUserSelectablePhase2: Bool {
        switch self {
        case .assisted, .workspaceAuto, .agentAuto:
            return true
        }
    }
}

// MARK: - Allowlists

/// Allowlists for one scope (global or per-project). All four lists are
/// additive — when the policy resolves an effective allowlist, the global
/// and project lists are unioned. Empty lists collapse to "nothing
/// pre-approved" — a Level 3 task with empty lists behaves exactly like
/// Level 2 except for the cap-driven approval gates.
struct AgentAutoAllowlists: Codable, Equatable {
    /// Approved external domains. A leading-dot entry (e.g. `.github.com`)
    /// matches `github.com` and any subdomain (`api.github.com`,
    /// `raw.githubusercontent.com` matches only against `.githubusercontent.com`).
    /// A non-dot entry must match exactly.
    var domains: [String] = []

    /// Approved destinations grouped by gateway. Keys are gateway IDs
    /// (`telegram`, `slack`, `discord`, `whatsapp`, `email`); values are
    /// chat IDs / channel IDs / recipient addresses. Email recipients are
    /// compared case-insensitively. Other gateways match exactly.
    var destinations: [String: [String]] = [:]

    /// Approved tool names. A tool listed here auto-allows even if its
    /// classifier says external-side-effect — but only if every destination
    /// it touches also passes the destination check (or the tool has no
    /// extractable destination, e.g. `web_search` with a fixed endpoint).
    var tools: [String] = []

    /// Approved credential names. A `credentials_read`/`credentials_write`
    /// against a name in this list auto-allows. Empty list = every credential
    /// access still requires approval (the safe default).
    var credentials: [String] = []

    static let empty = AgentAutoAllowlists()

    /// True if the domain `host` is approved. Leading-dot entries match the
    /// host itself plus any subdomain. Non-dot entries match exactly,
    /// case-insensitively.
    func allowsDomain(_ host: String) -> Bool {
        let lower = host.lowercased()
        for entry in domains {
            let e = entry.lowercased()
            if e.hasPrefix(".") {
                let bare = String(e.dropFirst())
                if lower == bare || lower.hasSuffix(e) {
                    return true
                }
            } else if lower == e {
                return true
            }
        }
        return false
    }

    /// True if the gateway destination is approved. Email comparisons are
    /// case-insensitive; everything else matches exactly.
    func allowsDestination(gateway: String, recipient: String) -> Bool {
        guard let approved = destinations[gateway] else { return false }
        if gateway == "email" {
            let lower = recipient.lowercased()
            return approved.contains { $0.lowercased() == lower }
        }
        return approved.contains(recipient)
    }

    func allowsTool(_ name: String) -> Bool {
        tools.contains(name)
    }

    func allowsCredential(_ name: String) -> Bool {
        credentials.contains(name)
    }

    /// Union with another allowlist. Used to compose project lists on top of
    /// global lists. Order is preserved within each input list; cross-input
    /// duplicates are de-duplicated.
    func merged(with other: AgentAutoAllowlists) -> AgentAutoAllowlists {
        var out = AgentAutoAllowlists()
        out.domains = AgentAutoAllowlists.dedup(self.domains + other.domains)
        out.tools = AgentAutoAllowlists.dedup(self.tools + other.tools)
        out.credentials = AgentAutoAllowlists.dedup(self.credentials + other.credentials)
        var dests: [String: [String]] = self.destinations
        for (k, v) in other.destinations {
            let existing = dests[k] ?? []
            dests[k] = AgentAutoAllowlists.dedup(existing + v)
        }
        out.destinations = dests
        return out
    }

    private static func dedup(_ xs: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for x in xs where !seen.contains(x) {
            seen.insert(x)
            out.append(x)
        }
        return out
    }
}

// MARK: - Caps

/// Per-task ceilings the Level 3 policy enforces. Anything <= 0 means
/// "no cap" for that field. The defaults are deliberately conservative —
/// a long-horizon Level 3 run that hits any of these probably warrants a
/// check-in with the user.
struct AgentAutoCaps: Codable, Equatable {
    /// Wall-clock seconds the task is allowed to run before the next call
    /// requires approval. 0 = no cap.
    var maxRuntimeSeconds: Int = 30 * 60

    /// Total tool calls the task may dispatch before the next call requires
    /// approval. 0 = no cap.
    var maxToolCalls: Int = 200

    /// Maximum cumulative model cost in USD before the next call requires
    /// approval. 0 = no cap. CostGovernor still enforces its own per-day /
    /// per-month budgets on top of this.
    var maxModelCostUSD: Double = 5.0

    /// Maximum number of external fetches (browser_*/web_search/rss_*) the
    /// task may dispatch before the next external fetch requires approval.
    /// 0 = no cap.
    var maxExternalFetches: Int = 50

    /// Maximum number of file deletes the task may perform before the next
    /// delete requires approval. 0 = no cap. This is a hard guardrail
    /// against a runaway agent wiping out an unlimited number of files.
    var maxFileDeletes: Int = 10

    /// Maximum number of distinct changed files before every subsequent
    /// mutation requires approval. 0 = no cap. The counter ratchets — once
    /// the threshold is crossed, all further mutations require approval
    /// for the rest of the task.
    var maxChangedFiles: Int = 50

    static let `default` = AgentAutoCaps()
}

// MARK: - Counters

/// Per-task counters tracked by `AssistantToolRouter`. Reset on
/// `beginTurnAutonomy`. Mutated only on the main actor via the router.
struct AgentAutoCounters: Equatable {
    var toolCalls: Int = 0
    var modelCostUSD: Double = 0
    var externalFetches: Int = 0
    var fileDeletes: Int = 0
    var changedFiles: Set<String> = []
    var startedAt: Date = Date()
    /// True once `maxChangedFiles` has been crossed — the ratchet that
    /// forces approval on every subsequent mutation.
    var changedFilesRatchetTripped: Bool = false

    mutating func reset() {
        toolCalls = 0
        modelCostUSD = 0
        externalFetches = 0
        fileDeletes = 0
        changedFiles = []
        startedAt = Date()
        changedFilesRatchetTripped = false
    }

    /// Wall-clock seconds elapsed since `startedAt`.
    var elapsedSeconds: Int {
        Int(Date().timeIntervalSince(startedAt).rounded(.down))
    }
}

// MARK: - Cap kinds

/// Identifier for a specific cap. Used by the router to log which cap was
/// hit and surface a human-readable reason on the approval prompt.
enum AgentAutoCap: String {
    case runtime
    case toolCalls
    case modelCost
    case externalFetches
    case fileDeletes
    case changedFiles

    var displayName: String {
        switch self {
        case .runtime:          return "max runtime"
        case .toolCalls:        return "max tool calls"
        case .modelCost:        return "max model cost"
        case .externalFetches:  return "max external fetches"
        case .fileDeletes:      return "max file deletes"
        case .changedFiles:     return "max changed files"
        }
    }
}

// MARK: - AgentAutoPolicy

/// Stateless policy object. Combines allowlists + caps + the hard "settings
/// mutation always requires approval" rule into one decision per tool call.
/// The router owns the live counters and consults this policy via pure
/// methods.
struct AgentAutoPolicy {

    let allowlists: AgentAutoAllowlists
    let caps: AgentAutoCaps

    init(allowlists: AgentAutoAllowlists = .empty,
         caps: AgentAutoCaps = .default) {
        self.allowlists = allowlists
        self.caps = caps
    }

    // MARK: Hard-rule tool list

    /// Tools that can change autonomy, permissions, allowlists, matrix
    /// rules, secrets, or any other policy surface. These ALWAYS require
    /// approval at Level 3 — the allowlist cannot demote them, even when
    /// the tool name is listed under `tools:`. This is the load-bearing
    /// defense against a fetched page or a credential blob convincing the
    /// agent to escalate its own permission.
    static let policyMutatingTools: Set<String> = [
        "credentials_write", "credentials_delete",
        "self_learn_request_credential",
        // Self-learn tool builders that add new external surface.
        "self_learn_propose_tool", "self_learn_install_tool",
        // Settings/UI mutation surfaces — none of these exist as MCP tools
        // today, but the list is here to document the hard rule and to keep
        // future settings-mutating tools from quietly leaking past it.
        "settings_write", "settings_set",
        "permissions_set", "permissions_grant",
        "autonomy_set", "autonomy_grant",
        "allowlist_add", "allowlist_set",
        "matrix_rule_set",
    ]

    /// Returns true if the tool is on the policy-mutating hard list. Always
    /// requires approval at Level 3 regardless of allowlist membership.
    static func isPolicyMutatingTool(_ name: String) -> Bool {
        if policyMutatingTools.contains(name) { return true }
        // Suffix heuristic for any future additions named
        // `*_set_permission`, `*_grant`, `*_install`, `*_set_policy`.
        if name.hasSuffix("_grant") { return true }
        if name.hasSuffix("_set_policy") { return true }
        if name.hasSuffix("_set_permission") { return true }
        return false
    }

    // MARK: Cap evaluation

    /// Evaluate the caps against the current counters. Returns the first
    /// tripped cap (if any) so the router can surface it on the approval
    /// prompt. The check is stateless — it does not mutate `counters`.
    func tripped(_ counters: AgentAutoCounters,
                 willBeExternalFetch: Bool,
                 willBeDelete: Bool,
                 willMutateFile: Bool) -> AgentAutoCap? {
        if caps.maxToolCalls > 0 && counters.toolCalls >= caps.maxToolCalls {
            return .toolCalls
        }
        if caps.maxRuntimeSeconds > 0 && counters.elapsedSeconds >= caps.maxRuntimeSeconds {
            return .runtime
        }
        if caps.maxModelCostUSD > 0 && counters.modelCostUSD >= caps.maxModelCostUSD {
            return .modelCost
        }
        if willBeExternalFetch
            && caps.maxExternalFetches > 0
            && counters.externalFetches >= caps.maxExternalFetches {
            return .externalFetches
        }
        if willBeDelete
            && caps.maxFileDeletes > 0
            && counters.fileDeletes >= caps.maxFileDeletes {
            return .fileDeletes
        }
        if willMutateFile && counters.changedFilesRatchetTripped {
            return .changedFiles
        }
        return nil
    }

    /// Given a tool's facts and arguments, decide whether the destinations
    /// it would touch are pre-approved. Returns `(allowed, reason)` so the
    /// caller can build a precise audit reason.
    func allowsDestinations(toolName: String,
                            arguments: [String: ToolValue]) -> (Bool, String) {
        // Destination extraction. We do this conservatively per known
        // tool family. An unknown tool with an external side effect falls
        // through to "not allowed" — safer than guessing.
        if let host = AgentAutoDestinations.extractHost(toolName: toolName, arguments: arguments) {
            if allowlists.allowsDomain(host) {
                return (true, "domain \(host) is in the allowlist")
            }
            return (false, "domain \(host) is not in the allowlist")
        }
        // BUG FIX: a known fetch-family tool that fails to surface a host
        // (file:///, data:, malformed URL, missing key) MUST fail closed.
        // Without this guard, a `browser_fetch` whose URL parses as nil-host
        // would fall through to the tool-name allowlist and auto-allow when
        // the user listed `browser_fetch` under approved tools — bypassing
        // the destination check entirely.
        if AgentAutoDestinations.isHostBearingFetchTool(toolName) {
            return (false, "tool \(toolName) requires a destination host, but none could be extracted from the arguments")
        }
        if let (gateway, recipient) = AgentAutoDestinations.extractGatewayRecipient(
            toolName: toolName, arguments: arguments
        ) {
            if allowlists.allowsDestination(gateway: gateway, recipient: recipient) {
                return (true, "\(gateway) recipient \(recipient) is in the allowlist")
            }
            return (false, "\(gateway) recipient \(recipient) is not in the allowlist")
        }
        // BUG FIX: known gateway-send tools with a missing recipient must
        // also fail closed for the same reason.
        if AgentAutoDestinations.isGatewaySendTool(toolName) {
            return (false, "tool \(toolName) requires a recipient, but none could be extracted from the arguments")
        }
        // Fallback — check if the tool name itself is on the explicit
        // approved-tools list (e.g. `web_search` whose query is LLM-driven
        // but the endpoint host is fixed by the user's settings).
        if allowlists.allowsTool(toolName) {
            return (true, "tool \(toolName) is on the approved-tools allowlist")
        }
        return (false, "no extractable destination and tool not on approved-tools list")
    }
}

// MARK: - Destination extraction

/// Conservative extractor mapping tool name + arguments to the host or
/// gateway recipient the tool will reach. Unknown tools fall through to
/// `nil` — the caller treats that as "no extractable destination" and the
/// allowlist check fails closed.
enum AgentAutoDestinations {

    /// Tool families whose policy decision REQUIRES a host. The router
    /// fails closed on these when host extraction returns nil — the user
    /// invoked a fetcher with a malformed / file:// / data: URL, which we
    /// must not let slip through to a tool-name allowlist auto-allow.
    //
    // BUG FIX: removed `browser_read_page`, `browser_search`,
    // `browser_extract_links`, and `rss_unread` from this set — none of
    // them take a URL argument. `browser_read_page` / `_extract_links`
    // operate on whatever page the WKWebView is currently showing,
    // `browser_search` accepts only a query string (the host is fixed by
    // the user-configured search engine), and `rss_unread` reads against
    // saved subscriptions (the URL was approved at subscribe time). With
    // the previous list, host extraction always returned nil for these
    // tools, the host-bearing-fail-closed branch fired, and the
    // tool-name allowlist check on line 363 was bypassed — so even a
    // user who explicitly added `browser_search` to the approved tools
    // list got denied at Level 3.
    static let hostBearingFetchTools: Set<String> = [
        "browser_navigate", "browser_fetch",
        "rss_read", "rss_subscribe",
    ]

    /// Tool families whose policy decision REQUIRES a gateway recipient.
    /// Same fail-closed reasoning as `hostBearingFetchTools`.
    static let gatewaySendTools: Set<String> = [
        "telegram_send", "slack_send", "discord_send", "whatsapp_send",
        "wecom_send",
        "email_send",
        "network_send_message", "network_send_file",
    ]

    static func isHostBearingFetchTool(_ name: String) -> Bool {
        hostBearingFetchTools.contains(name)
    }

    static func isGatewaySendTool(_ name: String) -> Bool {
        gatewaySendTools.contains(name)
    }

    /// External-fetch tool families. The host is read from the most likely
    /// argument key for each family.
    static func extractHost(toolName: String,
                            arguments: [String: ToolValue]) -> String? {
        let urlKeys = ["url", "uri", "endpoint", "address", "feed_url", "page", "link"]
        // BUG FIX: reject empty-host URLs (file://, data:, malformed) so
        // the caller can fail closed instead of silently falling through
        // to the tool-name allowlist with an empty host string.
        let extractFromUrlKeys: () -> String? = {
            for k in urlKeys {
                guard let s = arguments[k]?.stringValue,
                      let u = URL(string: s),
                      let h = u.host,
                      !h.isEmpty
                else { continue }
                return h
            }
            return nil
        }
        switch toolName {
        case "browser_navigate", "browser_fetch":
            return extractFromUrlKeys()
        case "rss_read", "rss_subscribe":
            return extractFromUrlKeys()
        case "browser_read_page", "browser_search", "browser_extract_links",
             "rss_unread":
            // BUG FIX: these tools have no URL parameter (see
            // hostBearingFetchTools above). Return nil explicitly so the
            // policy falls through to the tool-name allowlist check.
            return nil
        case "verify_completion":
            // urlReturns claim — argument shape is per-claim; we don't try
            // to introspect into the claim list here. Verification stays
            // gated by the existing matrix tier.
            return nil
        default:
            // Unknown — try a generic url/host argument before giving up.
            if let h = extractFromUrlKeys() { return h }
            if let h = arguments["host"]?.stringValue, !h.isEmpty {
                return h
            }
            return nil
        }
    }

    /// Gateway send tool families. Returns (gateway-id, recipient-id).
    static func extractGatewayRecipient(toolName: String,
                                        arguments: [String: ToolValue]) -> (String, String)? {
        switch toolName {
        case "telegram_send":
            if let r = arguments["chat_id"]?.stringValue ?? arguments["recipient"]?.stringValue {
                return ("telegram", r)
            }
        case "slack_send":
            if let r = arguments["channel_id"]?.stringValue ?? arguments["channel"]?.stringValue {
                return ("slack", r)
            }
        case "discord_send":
            if let r = arguments["channel_id"]?.stringValue ?? arguments["recipient"]?.stringValue {
                return ("discord", r)
            }
        case "whatsapp_send":
            if let r = arguments["phone"]?.stringValue ?? arguments["recipient"]?.stringValue {
                return ("whatsapp", r)
            }
        case "wecom_send":
            if let r = arguments["user_id"]?.stringValue {
                return ("wecom", r)
            }
        case "email_send":
            if let r = arguments["to"]?.stringValue ?? arguments["recipient"]?.stringValue {
                return ("email", r)
            }
        case "network_send_message", "network_send_file":
            if let r = arguments["peer_id"]?.stringValue ?? arguments["recipient"]?.stringValue {
                return ("network", r)
            }
        default:
            return nil
        }
        return nil
    }
}
