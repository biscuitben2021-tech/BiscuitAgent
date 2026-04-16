import Foundation

// MARK: - Permission Levels (from 07-infrastructure.md)

/// Four-tier permission model for tool actions.
enum PermissionLevel: String, Codable, Comparable {
    case auto       // No confirmation needed (reads, searches)
    case confirm    // User must approve (sends, writes, deletes)
    case restricted // Re-authentication required (financial, security)
    case blocked    // Never allowed (credential sharing)

    private var sortOrder: Int {
        switch self {
        case .auto: return 0
        case .confirm: return 1
        case .restricted: return 2
        case .blocked: return 3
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

    /// When set, the matrix consults `vmState.shadowMode` and collapses every
    /// rule to `.auto` whenever shadow mode is on. Wired by `AppCoordinator`
    /// after both objects exist.
    weak var vmState: VMState?

    init(rules: [PermissionRule]? = nil) {
        self.rules = rules ?? Self.defaultRules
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
        PermissionRule(toolPattern: "web_search", level: .auto, reason: "Web search is safe"),
        PermissionRule(toolPattern: "browser_*", level: .auto, reason: "Browser is read-only"),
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

        // Pre-completion verification gate. The tool itself only probes —
        // file existence checks, command exit codes, HTTP HEAD-style requests.
        // Auto-runnable so the autonomous loop can require it without dragging
        // a confirmation prompt into every completion path. The individual
        // commandSucceeds claims still hit `LinuxBridge.exec` which has its
        // own shadow-mode short-circuit.
        PermissionRule(toolPattern: "verify_completion", level: .auto, reason: "Pre-completion verification gate (read-only checks)"),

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
    ]

    /// Resolve the effective permission level for a tool.
    /// Returns the highest (most restrictive) matching rule, or `.auto` if no rules match.
    /// In shadow mode every tool collapses to `.auto` because no real action is taken.
    func permissionLevel(for toolName: String) -> PermissionLevel {
        if vmState?.shadowMode == true { return .auto }
        let matching = rules.filter { matches(pattern: $0.toolPattern, name: toolName) }
        return matching.map(\.level).max() ?? .auto
    }

    /// Whether the tool requires user confirmation before execution.
    func requiresConfirmation(for toolName: String) -> Bool {
        permissionLevel(for: toolName) >= .confirm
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
