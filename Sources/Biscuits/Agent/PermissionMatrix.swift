import Foundation

// MARK: - Permission Levels (from 07-infrastructure.md)

/// Five-tier permission model for tool actions.
///
/// Tier 4 introduces `.background`, slotted between `.confirm` and `.restricted`.
/// Semantics: a tool whose resolved level is `.background` requires explicit
/// user approval at LAUNCH time (so the original tool surface should be
/// `.restricted` or `.confirm`), but subsequent daemon-fire invocations with a
/// pre-authorized token in their `ToolCall` metadata resolve down to `.auto`.
/// Every background fire is still written to the activity log so the user can
/// audit what ran while unattended.
enum PermissionLevel: String, Codable, Comparable {
    case auto       // No confirmation needed (reads, searches)
    case confirm    // User must approve (sends, writes, deletes)
    case background // Pre-authorized daemon fire (see note above)
    case restricted // Re-authentication required (financial, security)
    case blocked    // Never allowed (credential sharing)

    private var sortOrder: Int {
        switch self {
        case .auto: return 0
        case .confirm: return 1
        case .background: return 2
        case .restricted: return 3
        case .blocked: return 4
        }
    }

    static func < (lhs: PermissionLevel, rhs: PermissionLevel) -> Bool {
        lhs.sortOrder < rhs.sortOrder
    }
}

// MARK: - Permission Rule

/// A single permission rule with glob-pattern matching.
struct PermissionRule: Codable, Equatable, Identifiable {
    let id: UUID
    let toolPattern: String
    let level: PermissionLevel
    let reason: String

    init(toolPattern: String, level: PermissionLevel, reason: String) {
        self.id = UUID()
        self.toolPattern = toolPattern
        self.level = level
        self.reason = reason
    }
}

// MARK: - Permission Matrix

/// Manages permission rules and resolves the effective permission level for any tool.
/// Rules are matched using glob patterns against tool names.
@MainActor
final class PermissionMatrix: ObservableObject {
    @Published private(set) var rules: [PermissionRule]

    /// Held for legacy reasons (originally the matrix collapsed every rule
    /// to `.auto` when `vmState.planMode` was on, since shadow mode was
    /// a synthetic-response dry-run). Plan Mode runs tools for real, so
    /// the collapse is gone — this stays purely so subsystems that already
    /// pass `vmState` to the matrix don't have to re-thread.
    weak var vmState: VMState?

    /// When set, the matrix consults `settings.agentWorkspaceFreedomMode` and
    /// collapses workspace-scoped mutating tools to `.auto` while the user has
    /// freedom mode enabled. The sandbox profile is still containing the
    /// agent to the workspace folder + denying the credentials vault, so this
    /// is a UX collapse, not a security collapse. Wired by `AppCoordinator`.
    weak var settingsStore: BiscuitsSettingsStore?

    /// Pre-authorized background tokens. Tier 4 daemons (investigations,
    /// watchers, scrape campaigns) that the user approved at launch time
    /// hand their token through `ToolCall.arguments["_background_token"]`
    /// (or similar); a matching token collapses `.background` to `.auto`
    /// for that specific invocation. Tokens live until explicit
    /// `revokeBackground` or process restart — they are NOT persisted.
    @Published private(set) var preAuthorizedBackgroundTokens: Set<String> = []

    init(rules: [PermissionRule]? = nil) {
        self.rules = rules ?? Self.defaultRules
    }

    /// Authorize a background token. Called by the Tier 4 launch surface
    /// (e.g. `investigation_launch`, `vision_watch_launch`, `receipt_watch_folder`)
    /// after the user has approved the specific job parameters. Subsequent
    /// daemon fires that present this token bypass the `.background` prompt.
    func authorizeBackground(token: String) {
        guard !token.isEmpty else { return }
        preAuthorizedBackgroundTokens.insert(token)
    }

    /// Revoke a background token. Called when the user stops/cancels the
    /// owning investigation/watcher/campaign.
    func revokeBackground(token: String) {
        preAuthorizedBackgroundTokens.remove(token)
    }

    /// True iff the given call carries a pre-authorized background token.
    /// Tier 4 background fires inject `"_background_token"` into their
    /// `ToolCall.arguments`; call sites that don't go through the agent tool
    /// loop can supply the token via the explicit overload below.
    ///
    /// BUG FIX: token comparison was using `Set<String>.contains`, which
    /// short-circuits on the first byte mismatch. That leaks the matching
    /// prefix length to any attacker who can time the call (e.g. a
    /// prompt-injected loop that submits chosen-prefix tokens and observes
    /// per-call latency). Iterate the full token set with `constantTimeEquals`
    /// so wall-clock cost is independent of the value tested.
    func isPreAuthorizedBackgroundCall(_ arguments: [String: ToolValue]) -> Bool {
        guard let token = arguments["_background_token"]?.stringValue,
              !token.isEmpty else { return false }
        var matched = false
        for authorized in preAuthorizedBackgroundTokens {
            if CryptoUtilities.constantTimeEquals(authorized, token) {
                matched = true
                // Do NOT break — keep iterating so total work is independent
                // of which (if any) token matched.
            }
        }
        return matched
    }

    /// Default rules derived from the design spec.
    static let defaultRules: [PermissionRule] = [
        // Auto: read-only operations
        PermissionRule(toolPattern: "*_read", level: .auto, reason: "Read operations are safe"),
        PermissionRule(toolPattern: "*_list", level: .auto, reason: "List operations are safe"),
        PermissionRule(toolPattern: "*_search", level: .auto, reason: "Search operations are safe"),
        PermissionRule(toolPattern: "*_view", level: .auto, reason: "View operations are safe"),
        PermissionRule(toolPattern: "*_status", level: .auto, reason: "Status checks are safe"),
        PermissionRule(toolPattern: "*_info", level: .auto, reason: "Info queries are safe"),
        // files_preview opens a workspace file in the user's default Mac
        // app (browser for HTML, Preview for PDF, etc.). It does not
        // mutate the file. The user only sees an app of theirs come to
        // the foreground — same blast radius as the user double-clicking
        // the file in Finder.
        PermissionRule(toolPattern: "files_preview", level: .auto, reason: "Opens a workspace file in the user's default app — read-only handoff"),
        // Explicit rules for ripgrep-backed read-only file tools. The
        // `*_search` catch-all earlier in this matrix would also resolve
        // `files_grep` to `.auto`, but we add explicit rules per the
        // "no glob-rule reliance for tools we care about" convention.
        PermissionRule(toolPattern: "files_grep", level: .auto, reason: "Ripgrep content search across workspace — read-only"),
        PermissionRule(toolPattern: "files_glob", level: .auto, reason: "Ripgrep path glob across workspace — read-only"),
        // Explicit rule for `files_edit` even though the `*_edit` glob below
        // would catch it. Per the project guardrails: "explicit rules for every tool name,
        // never rely on glob catch-alls for mutating tools."
        PermissionRule(toolPattern: "files_edit", level: .confirm, reason: "Modifies workspace file content via exact string replacement"),
        PermissionRule(toolPattern: "web_search", level: .auto, reason: "Web search is safe"),
        PermissionRule(toolPattern: "browser_*", level: .auto, reason: "Browser is read-only"),
        PermissionRule(toolPattern: "linux_browser_fetch", level: .auto, reason: "Linux-VM chromium fetch — read-only DOM + SSRF-guarded"),
        PermissionRule(toolPattern: "linux_browser_screenshot", level: .auto, reason: "Linux-VM chromium screenshot — read-only + SSRF-guarded"),
        PermissionRule(toolPattern: "linux_browser_pdf", level: .auto, reason: "Linux-VM chromium PDF render — read-only + SSRF-guarded"),
        PermissionRule(toolPattern: "linux_browser_text", level: .auto, reason: "Linux-VM chromium plain-text — read-only + SSRF-guarded"),
        PermissionRule(toolPattern: "linux_browser_search", level: .auto, reason: "Linux-VM chromium search — read-only + SSRF-guarded"),
        PermissionRule(toolPattern: "linux_browser_eval", level: .confirm, reason: "Linux-VM chromium JS eval — executes attacker-suppliable script in the VM"),
        PermissionRule(toolPattern: "vm_status", level: .auto, reason: "Status check"),
        PermissionRule(toolPattern: "vm_get_state", level: .auto, reason: "State read"),

        // Confirm: write and external actions
        PermissionRule(toolPattern: "*_write", level: .confirm, reason: "Modifies data"),
        PermissionRule(toolPattern: "*_create", level: .confirm, reason: "Creates new data"),
        PermissionRule(toolPattern: "*_edit", level: .confirm, reason: "Edits existing data"),
        PermissionRule(toolPattern: "*_append", level: .confirm, reason: "Appends data"),
        PermissionRule(toolPattern: "*_delete", level: .confirm, reason: "Destructive operation"),
        PermissionRule(toolPattern: "*_send", level: .confirm, reason: "Sends data externally"),
        PermissionRule(toolPattern: "*_move", level: .confirm, reason: "Moves data"),
        PermissionRule(toolPattern: "*_save", level: .confirm, reason: "Saves changes"),
        PermissionRule(toolPattern: "email_list", level: .auto, reason: "List emails (read-only)"),
        PermissionRule(toolPattern: "email_read", level: .auto, reason: "Read email (read-only)"),
        PermissionRule(toolPattern: "email_search", level: .auto, reason: "Search emails (read-only)"),
        PermissionRule(toolPattern: "email_folders", level: .auto, reason: "List folders (read-only)"),
        PermissionRule(toolPattern: "email_send", level: .confirm, reason: "Sends email"),
        PermissionRule(toolPattern: "email_reply", level: .confirm, reason: "Sends email reply"),
        PermissionRule(toolPattern: "calendar_*", level: .confirm, reason: "Calendar modifications"),
        PermissionRule(toolPattern: "terminal_run", level: .confirm, reason: "Runs commands"),
        PermissionRule(toolPattern: "python_act", level: .confirm, reason: "Executes arbitrary Python in the workspace VM"),

        // Database app — db_query/db_open/db_schema/db_list are read-only;
        // db_exec and db_import_csv mutate the database file.
        PermissionRule(toolPattern: "db_open", level: .auto, reason: "Opens or creates a database (no data change)"),
        PermissionRule(toolPattern: "db_query", level: .auto, reason: "SELECT queries are read-only"),
        PermissionRule(toolPattern: "db_schema", level: .auto, reason: "Schema inspection is read-only"),
        PermissionRule(toolPattern: "db_list", level: .auto, reason: "Lists open databases"),
        PermissionRule(toolPattern: "db_exec", level: .confirm, reason: "Mutates database state"),
        PermissionRule(toolPattern: "db_import_csv", level: .confirm, reason: "Bulk-loads data into a table"),

        // Restricted: sensitive operations
        PermissionRule(toolPattern: "payment_*", level: .restricted, reason: "Financial action"),
        PermissionRule(toolPattern: "order_*", level: .restricted, reason: "Purchase action"),
        PermissionRule(toolPattern: "*_security_*", level: .restricted, reason: "Security setting"),

        // ActionBridge verb-first tools (audit #21 Finding 2). The `order_*` and
        // `payment_*` globs above were authored for noun-prefixed names but the
        // ActionBridge subsystem exposes VERB-prefixed tools (`place_order`,
        // `restaurant_reserve`, `appointment_book`, `physical_mail_send`) that
        // commit irreversible real-world actions — spend money, mail letters,
        // make reservations. Without explicit rules these fall through to the
        // fail-closed `.confirm` default (one-tap dialog) instead of the stricter
        // `.restricted` posture (confirm + credentials-vault unlock) the author
        // clearly intended for the sibling noun-prefix rules. Prompt-injection
        // driven calls should require the vault-unlock ceremony, not a single OK.
        PermissionRule(toolPattern: "place_order", level: .restricted, reason: "Commits a real-world purchase"),
        PermissionRule(toolPattern: "physical_mail_send", level: .restricted, reason: "Mails a physical letter (irreversible, costs money)"),
        PermissionRule(toolPattern: "appointment_book", level: .restricted, reason: "Books an appointment on the user's behalf"),
        PermissionRule(toolPattern: "restaurant_reserve", level: .restricted, reason: "Makes a restaurant reservation on the user's behalf"),

        // Visualization tools (FEATURE 2) — render PNGs to sandboxed
        // workspace. Safe to auto-run. Glob covers every viz_* tool.
        PermissionRule(toolPattern: "viz_*", level: .auto, reason: "Renders chart/diagram to sandboxed workspace"),

        // Universal Export tools (FEATURE 4) — copy files OUT of the
        // sandbox to the host filesystem. Confirm is the default so the
        // user can't be blindsided. Workspace copy is always preserved
        // (two-place rule) but the host copy leaves the sandbox.
        PermissionRule(toolPattern: "export_file", level: .confirm, reason: "Copies file to host destination"),
        PermissionRule(toolPattern: "export_bulk", level: .confirm, reason: "Bulk copy to host destination"),
        PermissionRule(toolPattern: "export_chart", level: .confirm, reason: "Copies chart to host destination"),
        PermissionRule(toolPattern: "export_image", level: .confirm, reason: "Copies image to host destination"),

        // Workspace organizer (FEATURE 3) — moves files between folders
        // inside the VM. The ops are reversible but can break links that
        // other tools/artifacts reference, so we ask first.
        PermissionRule(toolPattern: "workspace_organize", level: .confirm, reason: "Moves files into category folders"),

        // Credentials vault (OS files plan §8.5). `credentials_list` is
        // safe to auto-run because it only exposes NAMES, not values. The
        // other three always require user confirmation on top of the
        // `CredentialsLock` unlock prompt — belt and braces, because a
        // compromised turn could try to chain lock-unlock + rapid reads
        // while the user is already looking at another prompt.
        PermissionRule(toolPattern: "credentials_list", level: .auto, reason: "Lists secret names only — values are never returned"),
        PermissionRule(toolPattern: "credentials_read", level: .restricted, reason: "Reads a stored secret — user must confirm AND unlock the vault"),
        PermissionRule(toolPattern: "credentials_write", level: .restricted, reason: "Stores/overwrites a secret — user must confirm AND unlock the vault"),
        PermissionRule(toolPattern: "credentials_delete", level: .restricted, reason: "Removes a secret — user must confirm AND unlock the vault"),
        PermissionRule(toolPattern: "history_read", level: .restricted, reason: "Searches past-chat content from the encrypted vault — user must confirm AND unlock"),

        // Edit-snapshot history (VMHistoryApp). Distinct from `history_read`
        // (encrypted past-chat vault). These tools return metadata or full
        // file content for any file the agent has ever edited. Metadata-only
        // tools stay `.auto`. Content-returning tools (`history_diff`,
        // `history_snapshot`) are `.confirm` AND redacted across every
        // persistence sink via `AssistantToolRouter.isCredentialsGatedTool`.
        // Explicit rules so the generic `*_search` glob doesn't accidentally
        // resolve `history_search` to `.auto` and the fail-closed default
        // doesn't accidentally elevate harmless metadata to `.confirm`.
        PermissionRule(toolPattern: "history_timeline", level: .auto, reason: "Metadata-only edit timeline (no file content)"),
        PermissionRule(toolPattern: "history_file", level: .auto, reason: "Metadata-only per-file edit list (no content)"),
        PermissionRule(toolPattern: "history_search", level: .auto, reason: "Metadata-only edit search (no content)"),
        PermissionRule(toolPattern: "history_diff", level: .confirm, reason: "Returns full unified diff of a prior edit — may contain plaintext secrets the agent touched"),
        PermissionRule(toolPattern: "history_snapshot", level: .confirm, reason: "Returns full before/after content of a prior edit — may contain plaintext secrets"),
        PermissionRule(toolPattern: "history_revert", level: .confirm, reason: "Reverts a workspace file to a previous state — mutates user-visible files"),

        // Active human approval channel. The agent calls
        // `agent_request_human_approval` to proactively pause before an
        // irreversible or high-stakes action. The `.confirm` tier routes the
        // call through the existing confirmation dialog so the user sees the
        // agent's `reason` + `action_description` and chooses approve/deny.
        // The tool's own `reportsAuthoritativeMutationStatus` is `true` so
        // even if a future glob rule accidentally lowers this to `.auto` the
        // router will still escalate to `.confirm` — defense in depth.
        PermissionRule(toolPattern: "agent_request_human_approval", level: .confirm,
            reason: "Active pause-and-ask channel — surfaces the agent's question to the user"),

        // Blocked: never allowed
        PermissionRule(toolPattern: "share_credentials", level: .blocked, reason: "Never share credentials"),
        PermissionRule(toolPattern: "export_passwords", level: .blocked, reason: "Never export passwords"),

        // MCP tool defaults
        PermissionRule(toolPattern: "mcp__*__*_read", level: .auto, reason: "MCP read operations"),
        PermissionRule(toolPattern: "mcp__*__*_list", level: .auto, reason: "MCP list operations"),
        PermissionRule(toolPattern: "mcp__*__*_search", level: .auto, reason: "MCP search operations"),
        PermissionRule(toolPattern: "mcp__*__*_get", level: .auto, reason: "MCP get operations"),
        PermissionRule(toolPattern: "mcp__*__*_view", level: .auto, reason: "MCP view operations"),
        PermissionRule(toolPattern: "mcp__*__*_create", level: .confirm, reason: "MCP create operations"),
        PermissionRule(toolPattern: "mcp__*__*_update", level: .confirm, reason: "MCP update operations"),
        PermissionRule(toolPattern: "mcp__*__*_write", level: .confirm, reason: "MCP write operations"),
        PermissionRule(toolPattern: "mcp__*__*_send", level: .confirm, reason: "MCP external action"),
        PermissionRule(toolPattern: "mcp__*__*_delete", level: .confirm, reason: "MCP destructive operation"),
        PermissionRule(toolPattern: "request_mcp_connection", level: .auto, reason: "User approves in dialog"),
        PermissionRule(toolPattern: "list_mcp_connections", level: .auto, reason: "Read-only listing"),
        PermissionRule(toolPattern: "describe_mcp_tool", level: .auto, reason: "Read-only MCP tool schema lookup"),
        PermissionRule(toolPattern: "call_mcp_tool", level: .confirm, reason: "Generic MCP call may mutate external state"),

        // Sub-agent dispatcher. The `task` tool itself is auto — it spawns an
        // isolated sub-agent. The sub-agent's individual tool calls still go
        // through this same matrix, so confirm/blocked rules below still apply
        // inside the sub-agent's context.
        PermissionRule(toolPattern: "task", level: .auto, reason: "Sub-agent dispatcher (inner tools still gated)"),

        // Wide-research dispatcher. Fans out parallel slots; each slot's
        // individual tool calls still flow through this matrix, so the same
        // confirm/blocked rules apply inside slots. The write-only scratchpad
        // tool is also `.auto` because it can't escape the in-memory buffer.
        PermissionRule(toolPattern: "wide_research", level: .auto, reason: "Parallel research dispatcher (inner tools still gated)"),
        PermissionRule(toolPattern: "wide_scratchpad_append", level: .auto, reason: "Write-only in-memory scratchpad inside a wide_research slot"),

        // Pre-completion verification gate. fileExists / urlReturns claims
        // are pure probes, but `commandSucceeds` shells out via
        // `bridge.exec(cmd, timeout: 60)` — a poorly-chosen claim can run
        // arbitrary shell. The umbrella tool is gated `.confirm` (rather
        // than `.auto`) so a model that opts in to `commandSucceeds`
        // pays the same confirmation cost it would pay for `terminal_run`.
        // Long-term fix is a per-claim shape gate; this matches the
        // tool's `isReadOnly(_) == false` self-report.
        PermissionRule(toolPattern: "verify_completion", level: .confirm, reason: "Verification gate can shell out via commandSucceeds — require user confirmation"),

        // Plan file tools (Manus-style live plan re-read). All three only touch
        // the dedicated plan file under /root/Workspace/.biscuits/, never user
        // content, so they're auto. Pattern is explicit per tool because the
        // generic *_read / *_write rules above would otherwise route
        // plan_update_subtask through the .confirm path.
        PermissionRule(toolPattern: "plan_read", level: .auto, reason: "Reads the live plan file (agent metadata)"),
        PermissionRule(toolPattern: "plan_update_subtask", level: .auto, reason: "Marks subtask status in the agent's own plan file"),
        PermissionRule(toolPattern: "plan_log_decision", level: .auto, reason: "Append-only entry in the plan file's decisions log"),

        // Goal stack tools (hierarchical planning + backtracking). Pure
        // in-memory state mutations on the AutonomousAgentLoop's goal tree —
        // no external side effects, no filesystem touches beyond the
        // append-only lessons.md ledger which is itself best-effort. Single
        // glob covers goal_push / goal_pop / goal_backtrack / goal_status.
        // (goal_status is also caught by the *_status catch-all earlier in
        // this matrix; both rules return .auto and `max()` resolves cleanly.)
        PermissionRule(toolPattern: "goal_*", level: .auto, reason: "Goal stack operations are state-only"),

        // User-installed custom HTTP tools. Names follow the convention
        // `custom__<manifestID>__<actionName>`. The matrix uses `max()` so we
        // default the catch-all to `.auto` and add specific `.confirm` rules
        // for action-name prefixes that imply mutation. The bridge also reports
        // `isReadOnly == false` for non-GET methods, which surfaces the
        // approval prompt independently for any user who has
        // `alwaysRequireApproval` enabled.
        PermissionRule(toolPattern: "custom__*__create_*", level: .confirm, reason: "Custom create operation"),
        PermissionRule(toolPattern: "custom__*__update_*", level: .confirm, reason: "Custom update operation"),
        PermissionRule(toolPattern: "custom__*__delete_*", level: .confirm, reason: "Custom delete operation"),
        PermissionRule(toolPattern: "custom__*__remove_*", level: .confirm, reason: "Custom remove operation"),
        PermissionRule(toolPattern: "custom__*__send_*", level: .confirm, reason: "Custom send operation"),
        PermissionRule(toolPattern: "custom__*__post_*", level: .confirm, reason: "Custom POST operation"),
        PermissionRule(toolPattern: "custom__*__put_*", level: .confirm, reason: "Custom PUT operation"),
        PermissionRule(toolPattern: "custom__*__patch_*", level: .confirm, reason: "Custom PATCH operation"),
        PermissionRule(toolPattern: "custom__*__set_*", level: .confirm, reason: "Custom set operation"),
        PermissionRule(toolPattern: "custom__*__write_*", level: .confirm, reason: "Custom write operation"),
        PermissionRule(toolPattern: "custom__*__execute_*", level: .confirm, reason: "Custom execute operation"),
        PermissionRule(toolPattern: "custom__*__run_*", level: .confirm, reason: "Custom run operation"),
        PermissionRule(toolPattern: "custom__*__*", level: .auto, reason: "Custom tool action (default read-safe)"),

        // self_learn — agent-driven tool builder (Killer Feature 1).
        // `propose` and `list_drafts` and `discard_draft` are auto: state-only.
        // `request_credential` is .confirm because it surfaces a UI sheet that
        //   captures user input. Tagged credentials-gated in
        //   `AssistantToolRouter.isCredentialsGatedTool` so its arguments AND
        //   results are redacted from every persistence sink (replay/export/SLL).
        // `install_tool` is .confirm because installing adds a brand-new
        //   callable surface to the agent — must be a deliberate user choice.
        // `test_tool` is .confirm because the smoke call may have side effects
        //   on the upstream service (rate-limit consumption, even on GET).
        PermissionRule(toolPattern: "self_learn_propose_tool",       level: .auto,
            reason: "Drafts a tool manifest in memory — no install yet"),
        PermissionRule(toolPattern: "self_learn_list_drafts",        level: .auto,
            reason: "Reads in-flight drafts (read-only)"),
        PermissionRule(toolPattern: "self_learn_discard_draft",      level: .auto,
            reason: "Removes a draft (no real-world effect)"),
        PermissionRule(toolPattern: "self_learn_request_credential", level: .confirm,
            reason: "Surfaces credential capture sheet — user enters secret value"),
        PermissionRule(toolPattern: "self_learn_install_tool",       level: .confirm,
            reason: "Installs new HTTP tool into the agent's call surface"),
        PermissionRule(toolPattern: "self_learn_test_tool",          level: .confirm,
            reason: "Runs smoke call against the user's API endpoint"),

        // Native macOS host control (HostControlToolProvider) — every tool that
        // can read or drive the user's real Mac is `confirm` tier. The matrix
        // uses `max()` so the catch-all `host_*` rule below covers any tool we
        // haven't named explicitly. The HostControlService also enforces a
        // per-bundle session allowlist on top of this — confirm here gives the
        // user the per-call dialog, the allowlist gives them the per-app one.
        PermissionRule(toolPattern: "host_list_apps", level: .confirm, reason: "Reads the user's running macOS apps"),
        PermissionRule(toolPattern: "host_list_windows", level: .confirm, reason: "Reads native window metadata"),
        PermissionRule(toolPattern: "host_read_window", level: .confirm, reason: "Dumps the AX tree of a real Mac window"),
        PermissionRule(toolPattern: "host_click", level: .confirm, reason: "Drives a click on the user's real Mac"),
        PermissionRule(toolPattern: "host_type", level: .confirm, reason: "Types into a focused Mac field"),
        PermissionRule(toolPattern: "host_applescript", level: .confirm, reason: "Runs AppleScript on the user's Mac"),
        PermissionRule(toolPattern: "host_open_url", level: .confirm, reason: "Opens a URL in the user's default browser"),
        PermissionRule(toolPattern: "host_open_file", level: .confirm, reason: "Opens a file with its default Mac app"),
        PermissionRule(toolPattern: "host_*", level: .confirm, reason: "Native macOS host control"),

        // Fast Mode dispatcher. Spawns a coordinated team of sub-agents that
        // share the VM workspace. Auto-runnable because each inner agent's
        // individual tool calls still flow through this permission matrix.
        PermissionRule(toolPattern: "fast_mode", level: .auto, reason: "Fast Mode team dispatcher (inner tools still gated)"),

        // Agent Network tools. Listing and receiving are read-only. Sending
        // messages and files to external people requires confirmation so the
        // user can review what the agent is about to share. Setting status is
        // cosmetic and safe to auto-run.
        PermissionRule(toolPattern: "network_list_peers", level: .auto, reason: "Lists configured network peers (read-only)"),
        PermissionRule(toolPattern: "network_receive_messages", level: .auto, reason: "Reads pending messages from network peers"),
        PermissionRule(toolPattern: "network_set_status", level: .auto, reason: "Updates agent status text (cosmetic)"),
        PermissionRule(toolPattern: "network_send_message", level: .confirm, reason: "Sends text to an external person"),
        PermissionRule(toolPattern: "network_send_file", level: .confirm, reason: "Shares workspace file with an external person"),

        // Language Server Protocol (LSP) tools. The read-side tools are
        // auto-runnable because they only probe the language server — no
        // file mutations, no network calls, no command execution. The
        // `lsp_rename` and `lsp_code_action` tools COMPUTE the preview but
        // never apply it; the permission prompt is the user's chance to
        // accept/reject the WorkspaceEdit before any file is touched.
        PermissionRule(toolPattern: "lsp_hover", level: .auto, reason: "Reads hover info from the language server"),
        PermissionRule(toolPattern: "lsp_definition", level: .auto, reason: "Navigates to symbol definition via LSP"),
        PermissionRule(toolPattern: "lsp_references", level: .auto, reason: "Finds symbol references via LSP"),
        PermissionRule(toolPattern: "lsp_document_symbols", level: .auto, reason: "Lists symbols in a file via LSP"),
        PermissionRule(toolPattern: "lsp_workspace_symbols", level: .auto, reason: "Fuzzy-searches workspace symbols via LSP"),
        PermissionRule(toolPattern: "lsp_diagnostics", level: .auto, reason: "Reads language-server diagnostics"),
        PermissionRule(toolPattern: "lsp_completion", level: .auto, reason: "Reads completion suggestions from the language server"),
        PermissionRule(toolPattern: "lsp_rename", level: .confirm, reason: "Computes rename preview; user confirms before the edit is applied"),
        PermissionRule(toolPattern: "lsp_code_action", level: .confirm, reason: "Lists code actions; user confirms before applying any action"),

        // IDE git tools. The `ide_git_*` tools reach real remotes (push/pull),
        // rewrite project history (tag create/delete, cherry-pick), or publish
        // user work externally (PR create). None of them matched an existing
        // pattern, so they fell through to `.auto` — a low-reputation prompt
        // injection could silently push to the user's GitHub account or
        // delete tags. All git mutations now require confirmation. The
        // read-only git status/diff/log path remains auto via `*_status`/
        // catch-all rules.
        PermissionRule(toolPattern: "ide_git_push", level: .confirm, reason: "Pushes commits to a remote (external side effect)"),
        PermissionRule(toolPattern: "ide_git_pull", level: .confirm, reason: "Pulls and merges changes from a remote"),
        PermissionRule(toolPattern: "ide_git_tag", level: .confirm, reason: "Creates or deletes tags (rewrites history)"),
        PermissionRule(toolPattern: "ide_git_cherry_pick", level: .confirm, reason: "Applies a commit from elsewhere in history"),
        PermissionRule(toolPattern: "ide_git_remote", level: .confirm, reason: "Adds/lists remote configuration"),
        PermissionRule(toolPattern: "ide_git_pr_create", level: .confirm, reason: "Opens a pull/merge request publicly"),
        PermissionRule(toolPattern: "ide_git_commit", level: .confirm, reason: "Commits changes to the local repo"),
        PermissionRule(toolPattern: "ide_git_branch", level: .confirm, reason: "Creates or switches branches"),
        PermissionRule(toolPattern: "ide_git_stash", level: .confirm, reason: "Stash push/pop mutates working tree"),

        // Claude Code worker. It can edit many workspace files and run
        // commands, so Assisted mode should ask first. Workspace/Agent Auto
        // may demote this through the workspace-scoped catalog below because
        // the run stays inside AgentOS and returns a reviewable diff.
        PermissionRule(toolPattern: "claude_code_delegate", level: .confirm, reason: "Delegates workspace code edits to Claude Code"),

        // Tier 1 tool additions (tooladd4-22-4:16plan.md §1.1 PDF).
        PermissionRule(toolPattern: "pdf_read", level: .auto, reason: "Reads PDF text from workspace"),
        PermissionRule(toolPattern: "pdf_page_text", level: .auto, reason: "Reads single PDF page"),
        PermissionRule(toolPattern: "pdf_info", level: .auto, reason: "PDF metadata only"),
        PermissionRule(toolPattern: "pdf_extract_images", level: .confirm, reason: "Writes image files"),
        PermissionRule(toolPattern: "pdf_render", level: .confirm, reason: "Writes a single-page PNG render to the workspace"),
        PermissionRule(toolPattern: "pdf_merge", level: .confirm, reason: "Writes merged PDF"),
        PermissionRule(toolPattern: "pdf_split", level: .confirm, reason: "Writes split PDFs"),
        PermissionRule(toolPattern: "pdf_fill_form", level: .confirm, reason: "Writes filled PDF"),
        PermissionRule(toolPattern: "pdf_ocr", level: .confirm, reason: "OCR is CPU-expensive"),

        // Document creation (PDF, DOCX, RTF, XLSX, PPTX, plain-text family).
        // All write to Workspace/Downloads/ via WorkspaceHandle.resolveSubpath
        // so containment is enforced at the path layer; matrix-level confirm
        // gives the user a chance to veto a doc the agent shouldn't be
        // generating without consent.
        PermissionRule(toolPattern: "document_create_pdf",  level: .confirm, reason: "Writes a PDF to Workspace/Downloads/"),
        PermissionRule(toolPattern: "document_create_docx", level: .confirm, reason: "Writes a Word document"),
        PermissionRule(toolPattern: "document_create_rtf",  level: .confirm, reason: "Writes a Rich Text document"),
        PermissionRule(toolPattern: "document_create_xlsx", level: .confirm, reason: "Writes an Excel workbook"),
        PermissionRule(toolPattern: "document_create_pptx", level: .confirm, reason: "Writes a PowerPoint deck"),
        PermissionRule(toolPattern: "document_create_text", level: .confirm, reason: "Writes a plain-text file"),

        // Tier 1 §1.2 Archive.
        PermissionRule(toolPattern: "archive_list", level: .auto, reason: "Reads archive metadata only"),
        PermissionRule(toolPattern: "archive_extract", level: .confirm, reason: "Writes extracted files"),
        PermissionRule(toolPattern: "archive_create_zip", level: .confirm, reason: "Creates archive file"),
        PermissionRule(toolPattern: "archive_create_tar", level: .confirm, reason: "Creates archive file"),

        // Tier 1 §1.3 OCR (on VMImageApp).
        PermissionRule(toolPattern: "image_ocr", level: .auto, reason: "Extracts text from image"),
        PermissionRule(toolPattern: "image_ocr_structured", level: .auto, reason: "Structured OCR"),

        // Tier 1 §1.4 Audio.
        PermissionRule(toolPattern: "audio_transcribe", level: .confirm, reason: "CPU-heavy on-device transcription"),
        PermissionRule(toolPattern: "audio_info", level: .auto, reason: "Reads audio metadata"),
        PermissionRule(toolPattern: "audio_detect_language", level: .confirm, reason: "Samples audio for language ID"),

        // Tier 1 §1.5 Notifications.
        PermissionRule(toolPattern: "notify_user", level: .confirm, reason: "Sends desktop notification — first-call consent"),
        PermissionRule(toolPattern: "notify_list", level: .auto, reason: "Reads pending notifications"),
        PermissionRule(toolPattern: "notify_cancel", level: .auto, reason: "Cancels pending notification"),

        // Tier 2 §2.1 Reminders.app CRUD.
        PermissionRule(toolPattern: "reminders_list", level: .auto, reason: "Lists reminders from Apple Reminders (read-only)"),
        PermissionRule(toolPattern: "reminders_lists", level: .auto, reason: "Enumerates Reminders lists (read-only)"),
        PermissionRule(toolPattern: "reminders_create", level: .confirm, reason: "Creates a new reminder"),
        PermissionRule(toolPattern: "reminders_update", level: .confirm, reason: "Updates an existing reminder"),
        PermissionRule(toolPattern: "reminders_complete", level: .confirm, reason: "Marks reminder complete"),
        PermissionRule(toolPattern: "reminders_delete", level: .confirm, reason: "Deletes a reminder"),

        // Tier 2 §2.2 Contacts (read-only, all .confirm because PII).
        PermissionRule(toolPattern: "contacts_search", level: .confirm, reason: "Searches user's Contacts (PII)"),
        PermissionRule(toolPattern: "contacts_get", level: .confirm, reason: "Reads full contact record (PII)"),
        PermissionRule(toolPattern: "contacts_by_email", level: .confirm, reason: "Looks up contact by email address (PII)"),

        // Tier 2 §2.3 Outbound gateway messaging. All five .confirm — never auto.
        PermissionRule(toolPattern: "slack_send", level: .confirm, reason: "Sends outbound Slack message"),
        PermissionRule(toolPattern: "discord_send", level: .confirm, reason: "Sends outbound Discord message"),
        PermissionRule(toolPattern: "telegram_send", level: .confirm, reason: "Sends outbound Telegram message"),
        PermissionRule(toolPattern: "whatsapp_send", level: .confirm, reason: "Sends outbound WhatsApp message"),
        PermissionRule(toolPattern: "wecom_send", level: .confirm, reason: "Sends outbound WeCom message"),

        // Tier 2 §2.4 SSH / remote exec.
        PermissionRule(toolPattern: "ssh_run", level: .confirm, reason: "Executes command on remote host"),
        PermissionRule(toolPattern: "ssh_copy_to", level: .confirm, reason: "Uploads file to remote host"),
        PermissionRule(toolPattern: "ssh_copy_from", level: .confirm, reason: "Downloads file from remote host"),
        PermissionRule(toolPattern: "ssh_list_hosts", level: .auto, reason: "Lists pre-registered host aliases"),

        // Tier 2 §2.5 Shortcuts.app integration.
        PermissionRule(toolPattern: "shortcuts_list", level: .auto, reason: "Lists user's Shortcuts"),
        PermissionRule(toolPattern: "shortcuts_run", level: .confirm, reason: "Executes user Shortcut on host"),

        // Tier 2 §2.6 Photos.
        PermissionRule(toolPattern: "photos_search", level: .confirm, reason: "Searches user's photo library"),
        PermissionRule(toolPattern: "photos_export", level: .confirm, reason: "Exports photos to workspace"),
        PermissionRule(toolPattern: "photos_albums", level: .auto, reason: "Lists album names only"),

        // Tier 2 §2.7 Translation.
        // BUG FIX: translate_text always calls the configured LLM (the Apple
        // Translation framework path was never implemented). Re-tier to .confirm
        // since it egresses user text to the LLM provider.
        PermissionRule(toolPattern: "translate_text", level: .confirm, reason: "Calls configured LLM provider for translation"),
        PermissionRule(toolPattern: "translate_detect", level: .auto, reason: "On-device language detection (NLLanguageRecognizer)"),

        // Tier 2 §2.8 Data transform. Pure computation, no side effects.
        PermissionRule(toolPattern: "data_query_json", level: .auto, reason: "JSONPath subset query (pure compute)"),
        PermissionRule(toolPattern: "data_convert", level: .auto, reason: "Format conversion (pure compute)"),
        PermissionRule(toolPattern: "data_jq", level: .auto, reason: "jq-subset filter (pure compute)"),

        // Tier 2 §2.9 GitHub/GitLab API.
        PermissionRule(toolPattern: "gh_issue_list", level: .auto, reason: "Lists forge issues (read-only)"),
        PermissionRule(toolPattern: "gh_issue_get", level: .auto, reason: "Reads issue (read-only)"),
        PermissionRule(toolPattern: "gh_issue_create", level: .confirm, reason: "Creates forge issue"),
        PermissionRule(toolPattern: "gh_issue_comment", level: .confirm, reason: "Comments on forge issue"),
        PermissionRule(toolPattern: "gh_issue_close", level: .confirm, reason: "Closes forge issue"),
        PermissionRule(toolPattern: "gh_pr_list", level: .auto, reason: "Lists pull requests (read-only)"),
        PermissionRule(toolPattern: "gh_pr_get", level: .auto, reason: "Reads pull request (read-only)"),
        PermissionRule(toolPattern: "gh_pr_review", level: .confirm, reason: "Submits PR review"),
        PermissionRule(toolPattern: "gh_pr_merge", level: .restricted, reason: "Merges PR — irreversible"),

        // Tier 2 §2.10 Package manager.
        PermissionRule(toolPattern: "brew_search", level: .auto, reason: "Searches Homebrew (read-only)"),
        PermissionRule(toolPattern: "brew_info", level: .auto, reason: "Reads Homebrew formula info (read-only)"),
        PermissionRule(toolPattern: "brew_outdated", level: .auto, reason: "Lists outdated formulae (read-only)"),
        PermissionRule(toolPattern: "brew_install", level: .confirm, reason: "Installs via Homebrew (global)"),
        PermissionRule(toolPattern: "brew_uninstall", level: .confirm, reason: "Uninstalls via Homebrew"),
        PermissionRule(toolPattern: "brew_upgrade", level: .restricted, reason: "Brew upgrade can rewrite global state"),
        PermissionRule(toolPattern: "npm_search", level: .auto, reason: "Searches npm registry (read-only)"),
        PermissionRule(toolPattern: "npm_info", level: .auto, reason: "Reads npm package info (read-only)"),
        PermissionRule(toolPattern: "npm_audit", level: .auto, reason: "Runs npm audit (read-only report)"),
        PermissionRule(toolPattern: "npm_install", level: .confirm, reason: "Installs npm package (workspace-scoped)"),
        PermissionRule(toolPattern: "npm_uninstall", level: .confirm, reason: "Uninstalls npm package"),
        PermissionRule(toolPattern: "pip_search", level: .auto, reason: "Searches PyPI via JSON API (read-only)"),
        PermissionRule(toolPattern: "pip_info", level: .auto, reason: "Reads Python package info (read-only)"),
        PermissionRule(toolPattern: "pip_install", level: .confirm, reason: "Installs Python package"),
        PermissionRule(toolPattern: "pip_uninstall", level: .confirm, reason: "Uninstalls Python package"),
        PermissionRule(toolPattern: "cargo_search", level: .auto, reason: "Searches crates.io (read-only)"),
        PermissionRule(toolPattern: "cargo_info", level: .auto, reason: "Reads crate info (read-only)"),
        PermissionRule(toolPattern: "cargo_add", level: .confirm, reason: "Adds crate to Cargo.toml"),
        PermissionRule(toolPattern: "cargo_remove", level: .confirm, reason: "Removes crate from Cargo.toml"),

        // Tier 2 §2.11 Maps / geocoding. Pure on-device / Apple-API read operations.
        PermissionRule(toolPattern: "maps_geocode", level: .auto, reason: "Geocodes an address (read-only)"),
        PermissionRule(toolPattern: "maps_reverse_geocode", level: .auto, reason: "Reverse-geocodes coords (read-only)"),
        PermissionRule(toolPattern: "maps_search", level: .auto, reason: "Searches places (read-only)"),
        PermissionRule(toolPattern: "maps_directions", level: .auto, reason: "Computes route (read-only)"),
        PermissionRule(toolPattern: "maps_distance", level: .auto, reason: "Computes distance + duration"),

        // Tier 2 §2.12 Docker / container.
        PermissionRule(toolPattern: "container_list", level: .auto, reason: "Lists containers (read-only)"),
        PermissionRule(toolPattern: "container_logs", level: .auto, reason: "Reads container logs"),
        PermissionRule(toolPattern: "container_inspect", level: .auto, reason: "Inspects container (read-only)"),
        PermissionRule(toolPattern: "container_run", level: .confirm, reason: "Runs a new container"),
        PermissionRule(toolPattern: "container_exec", level: .confirm, reason: "Executes command inside container"),
        PermissionRule(toolPattern: "container_stop", level: .confirm, reason: "Stops container"),
        PermissionRule(toolPattern: "container_rm", level: .confirm, reason: "Removes container"),
        PermissionRule(toolPattern: "image_pull", level: .confirm, reason: "Pulls container image (network)"),
        PermissionRule(toolPattern: "image_list", level: .auto, reason: "Lists container images (read-only)"),
        PermissionRule(toolPattern: "image_inspect", level: .auto, reason: "Inspects container image (read-only)"),

        // Tier 2 §2.13 Screen recording.
        PermissionRule(toolPattern: "screen_record_start", level: .confirm, reason: "Starts screen recording (sensitive)"),
        PermissionRule(toolPattern: "screen_record_stop", level: .confirm, reason: "Stops screen recording"),
        PermissionRule(toolPattern: "screen_record_list_active", level: .auto, reason: "Lists active recordings (read-only)"),

        // Tier 2 §2.14 Download manager.
        PermissionRule(toolPattern: "download_url", level: .confirm, reason: "Downloads URL to workspace"),
        PermissionRule(toolPattern: "download_progress", level: .auto, reason: "Reads download progress"),
        PermissionRule(toolPattern: "download_cancel", level: .confirm, reason: "Cancels active download"),

        // Tier 2 §2.15 System info & processes.
        PermissionRule(toolPattern: "system_info", level: .auto, reason: "Reads system snapshot (read-only)"),
        PermissionRule(toolPattern: "process_list", level: .auto, reason: "Lists host processes (read-only)"),
        PermissionRule(toolPattern: "process_info", level: .auto, reason: "Reads process info (read-only)"),
        PermissionRule(toolPattern: "process_kill", level: .confirm, reason: "Sends signal to host process"),

        // VM CLI tools — raw shell execution surface. Every `vm_cli_*` tool
        // concatenates args into a shell command, so all shell metacharacters
        // are live. Require .restricted so the full command line is surfaced
        // to the user before each call.
        PermissionRule(toolPattern: "vm_cli_*", level: .restricted, reason: "Raw shell execution in VM — full command line must be user-visible"),

        // Tier 2 §2.16 Finder tags / metadata.
        PermissionRule(toolPattern: "finder_tag_list", level: .auto, reason: "Reads Finder tags"),
        PermissionRule(toolPattern: "finder_tag_set", level: .confirm, reason: "Modifies Finder tags"),
        PermissionRule(toolPattern: "finder_tag_add", level: .confirm, reason: "Adds Finder tag"),
        PermissionRule(toolPattern: "finder_tag_remove", level: .confirm, reason: "Removes Finder tag"),

        // Tier 3 utility bundle (tooladd4-22-4:16plan.md §Tier 3).
        PermissionRule(toolPattern: "regex_test", level: .auto, reason: "Pure computation"),
        PermissionRule(toolPattern: "hash_compute", level: .auto, reason: "Pure computation on workspace files"),
        PermissionRule(toolPattern: "uuid_generate", level: .auto, reason: "Pure generation"),
        PermissionRule(toolPattern: "password_generate", level: .auto, reason: "Pure generation"),
        PermissionRule(toolPattern: "qr_encode", level: .confirm, reason: "Writes image file"),
        PermissionRule(toolPattern: "qr_decode", level: .auto, reason: "Reads image file"),
        PermissionRule(toolPattern: "unit_convert", level: .auto, reason: "Pure computation"),
        PermissionRule(toolPattern: "timer_set", level: .auto, reason: "Schedules local notification"),

        // Tier 3 FFmpeg wrapper.
        PermissionRule(toolPattern: "ffmpeg_probe", level: .auto, reason: "Reads media metadata"),
        PermissionRule(toolPattern: "ffmpeg_trim", level: .confirm, reason: "Writes trimmed video"),
        PermissionRule(toolPattern: "ffmpeg_extract_audio", level: .confirm, reason: "Writes audio file"),

        // Tier 3 weather + stock.
        PermissionRule(toolPattern: "weather_now", level: .auto, reason: "Apple WeatherKit lookup"),
        PermissionRule(toolPattern: "stock_quote", level: .auto, reason: "Finance API lookup"),

        // Tier 3 RSS subscriber.
        PermissionRule(toolPattern: "rss_read", level: .auto, reason: "Reads RSS feed via SSRF-validated fetch"),
        PermissionRule(toolPattern: "rss_subscribe", level: .confirm, reason: "Persists subscription"),
        PermissionRule(toolPattern: "rss_unread", level: .auto, reason: "Reads cached entries"),

        // Tier 3 VM clipboard history.
        PermissionRule(toolPattern: "vm_clipboard_history_read", level: .auto, reason: "Reads in-process clipboard ring"),

        // Tier 4 starter: decision journal.
        PermissionRule(toolPattern: "decision_record", level: .auto, reason: "Agent self-reasoning log"),
        PermissionRule(toolPattern: "decision_recall", level: .auto, reason: "Queries own decision log"),
        PermissionRule(toolPattern: "decision_review", level: .auto, reason: "Updates own decision log"),
        PermissionRule(toolPattern: "decision_list", level: .auto, reason: "Reads own decision log"),

        // Tier 4 starter: semantic diff.
        PermissionRule(toolPattern: "semdiff_compare", level: .confirm, reason: "Compares two git refs"),
        PermissionRule(toolPattern: "semdiff_highlight_risks", level: .auto, reason: "Reads cached semdiff result"),
        PermissionRule(toolPattern: "semdiff_suggest_migration_notes", level: .confirm, reason: "Generates migration notes"),

        // BrowserUse VM app — companion to VMBrowserApp's HTTP-only surface.
        // Tool names are namespaced `browseruse_*`. Per BROWSER_USE_PORT_PLAN.md
        // §4, every action gets an EXPLICIT rule (no glob catch-alls for
        // mutating tools, per the project guardrails "Adding a New Tool" §5). Mutating tools
        // (navigate, click, type, send_keys, close_tab, select_dropdown,
        // upload_file, evaluate, refresh) sit at .auto here and are escalated
        // to .confirm by AssistantToolRouter via VMBrowserUseApp's
        // reportsAuthoritativeMutationStatus(for:) hook. evaluate is the
        // arbitrary-JS surface and goes straight to .restricted in the matrix
        // so the user must vault-unlock before any JS injection.
        PermissionRule(toolPattern: "browseruse_navigate",         level: .auto, reason: "Navigation; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_back",             level: .auto, reason: "History navigation (read-only)"),
        PermissionRule(toolPattern: "browseruse_forward",          level: .auto, reason: "History navigation (read-only)"),
        PermissionRule(toolPattern: "browseruse_refresh",          level: .auto, reason: "Page reload; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_wait",             level: .auto, reason: "Sleep with hard cap; no side effects"),
        PermissionRule(toolPattern: "browseruse_tabs",             level: .auto, reason: "List tabs (read-only)"),
        PermissionRule(toolPattern: "browseruse_switch_tab",       level: .auto, reason: "Activate a tab (no remote effect)"),
        PermissionRule(toolPattern: "browseruse_close_tab",        level: .auto, reason: "Close a tab; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_get_dom",          level: .auto, reason: "Read DOM snapshot"),
        PermissionRule(toolPattern: "browseruse_screenshot",       level: .auto, reason: "Capture viewport image (read-only)"),
        PermissionRule(toolPattern: "browseruse_click",            level: .auto, reason: "Click element; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_type",             level: .auto, reason: "Type text; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_send_keys",        level: .auto, reason: "Send key event; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_scroll",           level: .auto, reason: "Scroll page (no remote effect)"),
        PermissionRule(toolPattern: "browseruse_find_text",        level: .auto, reason: "Scroll to text (read-only)"),
        PermissionRule(toolPattern: "browseruse_find_elements",    level: .auto, reason: "CSS selector lookup (read-only)"),
        PermissionRule(toolPattern: "browseruse_search_page",      level: .auto, reason: "Page text search (read-only)"),
        PermissionRule(toolPattern: "browseruse_dropdown_options", level: .auto, reason: "Read <select> options (read-only)"),
        PermissionRule(toolPattern: "browseruse_select_dropdown",  level: .auto, reason: "Select option; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_upload_file",      level: .auto, reason: "Upload file; router escalates via authoritative-mutation flag"),
        PermissionRule(toolPattern: "browseruse_evaluate",         level: .restricted, reason: "Arbitrary JavaScript injection — vault unlock required"),

        // Multi-Session coordination (Phase E). All three tools are
        // informational — `coord_announce_intent` writes a claim line
        // into the shared `progress.md` and reports conflicts;
        // `coord_read_progress` returns a sanitized snapshot of all
        // sessions' claims; `coord_mark_complete` flips a claim's
        // completion timestamp from `nil` to `Date()`. None touch user
        // data, none call out externally. Explicit per-tool rules per
        // the project guardrails "Adding a New Tool" §5 (no glob catch-all reliance).
        PermissionRule(toolPattern: "coord_announce_intent", level: .auto, reason: "Declares this session's file-edit intent in the shared multi-session tracker"),
        PermissionRule(toolPattern: "coord_read_progress",   level: .auto, reason: "Reads the shared multi-session tracker snapshot (sanitized, read-only)"),
        PermissionRule(toolPattern: "coord_mark_complete",   level: .auto, reason: "Marks a session's previously-claimed file as completed in the shared tracker"),
    ]

    /// Resolve the effective permission level for a tool.
    ///
    /// Returns the highest (most restrictive) matching rule. When no rule
    /// matches, this method FAILS CLOSED to `.confirm` — a change from the
    /// prior `.auto` default (flipped per tooladd4-22-4:16plan.md §"Fail-closed
    /// permission default"). Rationale: `.auto` on unknown tools made it
    /// possible for a brand-new tool — or a user-installed MCP tool whose
    /// glob didn't match any rule — to silently auto-execute without the
    /// user ever seeing it. `.confirm` as the default means the user
    /// always has the chance to notice and make an explicit decision.
    ///
    /// In shadow mode every tool still collapses to `.auto` because no real
    /// action is taken — this is a user-visible dry-run, not a new call
    /// surface.
    func permissionLevel(for toolName: String) -> PermissionLevel {
        let matching = rules.filter { matches(pattern: $0.toolPattern, name: toolName) }
        let resolved = matching.map(\.level).max() ?? .confirm

        // Agent Workspace Freedom — collapse `.confirm` on tools that only
        // affect workspace-internal state. The sandbox profile keeps the
        // agent contained to the workspace + denies the credentials vault,
        // so the UX cost of a confirmation per file write outweighs the
        // safety value here. Tools that reach OUTSIDE the workspace (email
        // sends, host control, credentials, payments, ssh remote, gateway
        // outbound, etc.) are NOT in `Self.workspaceScopedToolNames` so they
        // stay at their original level.
        // BUG FIX (HIGH): Freedom-mode collapse now requires an explicit rule.
        // Previously, a brand-new tool with no matching rule would fail-closed
        // to `.confirm` (correct) but then immediately collapse to `.auto` if
        // its name passed `isWorkspaceScopedTool`. This silently defeated the
        // fail-closed default for any `_write`/`_create`/etc. suffix tool whose
        // prefix wasn't in the deny list — the exact class of unknown tools the
        // fail-closed default was designed to catch.
        if let store = settingsStore,
           store.settings.agentWorkspaceFreedomMode,
           resolved == .confirm,
           hasExplicitRule(for: toolName),
           Self.isWorkspaceScopedTool(name: toolName) {
            return .auto
        }
        return resolved
    }

    /// Same as `permissionLevel(for:)` but consults the call's arguments for
    /// a pre-authorized background token. A resolved level of `.background`
    /// collapses to `.auto` iff the token matches one already authorized via
    /// `authorizeBackground(token:)`. Used by the agent tool router when it
    /// dispatches a tool call rather than looking up the bare name.
    func permissionLevel(for toolName: String, arguments: [String: ToolValue]) -> PermissionLevel {
        let base = permissionLevel(for: toolName)
        if base == .background, isPreAuthorizedBackgroundCall(arguments) {
            return .auto
        }
        return base
    }

    /// Whether any rule's glob actually matches this tool name. Used by the
    /// startup assertion in `AppCoordinator` to detect tools that would
    /// otherwise rely on the `.confirm` fail-closed default (i.e., have no
    /// explicit rule).
    func hasExplicitRule(for toolName: String) -> Bool {
        rules.contains { matches(pattern: $0.toolPattern, name: toolName) }
    }

    /// Whether the tool requires user confirmation before execution.
    func requiresConfirmation(for toolName: String) -> Bool {
        permissionLevel(for: toolName) >= .confirm
    }

    /// Argument-aware variant that respects pre-authorized background tokens.
    func requiresConfirmation(for toolName: String, arguments: [String: ToolValue]) -> Bool {
        permissionLevel(for: toolName, arguments: arguments) >= .confirm
    }

    /// Whether the tool is blocked and should never execute.
    func isBlocked(for toolName: String) -> Bool {
        permissionLevel(for: toolName) == .blocked
    }

    /// Add a custom rule. Custom rules take priority.
    func addRule(_ rule: PermissionRule) {
        rules.insert(rule, at: 0)
    }

    /// Remove a rule by ID.
    func removeRule(id: UUID) {
        rules.removeAll { $0.id == id }
    }

    /// Reset to default rules.
    func resetToDefaults() {
        rules = Self.defaultRules
    }

    // MARK: - Glob Pattern Matching

    // MARK: - Workspace-scoped tool catalog
    //
    // The Agent Workspace Freedom collapse only fires for tools in this
    // catalog. Anything not listed here keeps its original `.confirm` level
    // even when freedom mode is on. The catalog is conservative on purpose:
    // it lists tools whose worst-case action is bounded by the sandbox
    // profile (workspace subpath, deny credentials vault, no host write).
    //
    // What is INTENTIONALLY NOT in here:
    //   - email_send / email_reply / *_send (gateway / chat outbound)
    //   - host_*  (clicks, types, AppleScript on the user's real Mac)
    //   - credentials_* / history_read (vault access — stays restricted)
    //   - place_order / payment_* / order_* / appointment_book / etc.
    //   - ssh_run / ssh_copy_* (remote machine, not the workspace)
    //   - export_* (copies OUT of the workspace to host)
    //   - ide_git_push / ide_git_pull / ide_git_pr_create (publishes to remote)
    //   - photos_* / contacts_* (host PII)
    //   - reminders_* / shortcuts_run (host integrations)
    //   - finder_tag_set / process_kill (host filesystem / processes)
    //   - download_url (network fetch with workspace write)
    //   - rss_subscribe (persists subscription)
    //   - notify_user (desktop notification)
    //   - audio_transcribe (CPU heavy)
    //
    // What IS in here: workspace-internal mutations under sandbox containment.
    private static func isWorkspaceScopedTool(name: String) -> Bool {
        // Suffix-style globs from `defaultRules` that resolve to `.confirm`
        // when the tool actually mutates workspace state.
        if name.hasSuffix("_write") || name.hasSuffix("_create")
            || name.hasSuffix("_edit") || name.hasSuffix("_append")
            || name.hasSuffix("_delete") || name.hasSuffix("_move")
            || name.hasSuffix("_save") {
            // Reject the cross-host write/delete/move/edit calls that don't
            // belong here. These are matched by the same suffix globs in
            // `defaultRules` but reach outside the workspace.
            let reachesOutsideWorkspace = name.hasPrefix("export_")
                || name.hasPrefix("host_")
                || name.hasPrefix("credentials_")
                || name.hasPrefix("ssh_")
                || name.hasPrefix("photos_")
                || name.hasPrefix("contacts_")
                || name.hasPrefix("reminders_")
                || name.hasPrefix("finder_")
                || name.hasPrefix("payment_")
                || name.hasPrefix("order_")
                || name.hasPrefix("place_")
                || name.hasPrefix("appointment_")
                || name.hasPrefix("restaurant_")
                || name.hasPrefix("physical_")
                || name.hasPrefix("email_")
                || name.hasPrefix("calendar_")
                || name.hasPrefix("network_")
                || name.hasPrefix("slack_")
                || name.hasPrefix("discord_")
                || name.hasPrefix("telegram_")
                || name.hasPrefix("whatsapp_")
                || name.hasPrefix("wecom_")
                || name.hasPrefix("gh_")
                || name.hasPrefix("brew_")
                || name.hasPrefix("npm_")
                || name.hasPrefix("pip_")
                || name.hasPrefix("cargo_")
                || name.hasPrefix("container_")
                || name.hasPrefix("image_pull")
                || name.hasPrefix("rss_")
                || name.hasPrefix("notify_")
            return !reachesOutsideWorkspace
        }
        // Explicit allowlist of named tools that don't end in the suffixes
        // above but are still workspace-internal.
        let workspaceNames: Set<String> = [
            "terminal_run",
            "terminal_clear",
            "python_act",
            "db_exec",
            "db_import_csv",
            "ide_git_commit",
            "ide_git_branch",
            "ide_git_stash",
            "archive_extract",
            "archive_create_zip",
            "archive_create_tar",
            "pdf_extract_images",
            "pdf_render",
            "pdf_merge",
            "pdf_split",
            "pdf_fill_form",
            "pdf_ocr",
            "document_create_pdf",
            "document_create_docx",
            "document_create_rtf",
            "document_create_xlsx",
            "document_create_pptx",
            "document_create_text",
            "qr_encode",
            "ffmpeg_trim",
            "ffmpeg_extract_audio",
            "workspace_organize",
            "semdiff_compare",
            "semdiff_suggest_migration_notes",
            "self_learn_propose_tool",
            "claude_code_delegate"
        ]
        if workspaceNames.contains(name) { return true }

        // MCP plugins (`mcp__<id>__<action>`) and user-installed HTTP tools
        // (`custom__<id>__<action>`) are deliberately collapsed too — the
        // user has explicitly installed them, the sandbox still bounds where
        // the resulting filesystem writes can land, and the
        // `AssistantToolRouter` already escalates back to `.confirm` if the
        // provider authoritatively reports a destructive HTTP method via
        // `reportsAuthoritativeMutationStatus`. So benign GET-style MCP
        // tools auto-run; mutating HTTP customs still surface a prompt
        // through the second-line check.
        if name.hasPrefix("mcp__") { return true }
        if name.hasPrefix("custom__") { return true }
        return false
    }

    /// Simple glob matching: `*` matches any sequence of characters within a segment.
    private func matches(pattern: String, name: String) -> Bool {
        if pattern == "*" { return true }

        let patternParts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)

        if patternParts.count == 1 {
            // No wildcard — exact match
            return pattern == name
        }

        var remaining = name[name.startIndex...]

        for (index, part) in patternParts.enumerated() {
            if part.isEmpty { continue }

            if index == 0 {
                // Pattern starts with literal — must be a prefix match
                guard remaining.hasPrefix(part) else { return false }
                remaining = remaining.dropFirst(part.count)
            } else if index == patternParts.count - 1 {
                // Pattern ends with literal — must be a suffix match
                guard remaining.hasSuffix(part) else { return false }
                remaining = remaining.dropLast(part.count)
            } else {
                // Middle literal — find it anywhere in remaining
                guard let range = remaining.range(of: part) else { return false }
                remaining = remaining[range.upperBound...]
            }
        }

        return true
    }
}
