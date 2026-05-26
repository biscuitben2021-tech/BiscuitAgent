// AutonomyLevel.swift — Phase 1 of the Autonomy Levels system.
//
// AutonomyLevel is a USER-FACING dial that ratchets the existing PermissionMatrix
// decisions UP (more strict) for the duration of a turn. It NEVER ratchets down.
// Restricted/blocked tools stay restricted/blocked at every level.
//
// The matrix's per-tool tier (auto/confirm/restricted/blocked) is the floor.
// AutonomyLevel layers on top:
//   - Level 1 (assisted)       — strict: only read-only tools auto-run; everything
//                                else requires approval (subject to matrix floor).
//   - Level 2 (workspaceAuto)  — workspace mutations + sandboxed terminal auto-run;
//                                external side effects (network/email/host/credentials)
//                                still require approval.
//   - Level 3 (agentAuto)      — Phase 2 placeholder. Disabled in the picker.
//
// Storage: three layers, least-specific to most-specific.
//   - Global default      → BiscuitsSettings.autonomyLevel
//   - Project override    → ProjectAutonomyOverride (lives in .biscuits/projects/...)
//   - Conversation snapshot → Conversation.recordedAutonomyLevel (frozen on first turn)
//
// Resolution: snapshot ?? project override ?? global default.
//
// Wiring: AssistantToolRouter consults this BEFORE its existing tier logic via
// `AutonomyLevel.policyDecision(...)` so a turn whose effective level is `.assisted`
// flips workspace-write tools that the matrix marks `.auto` (the freedom-mode
// collapse) back to `.requireApproval`. The matrix itself stays unchanged.

import Foundation

// MARK: - AutonomyLevel

enum AutonomyLevel: String, Codable, Equatable, Hashable, CaseIterable, Sendable {
    /// Assisted — most cautious. Read-only tools auto-run; every mutation, send,
    /// fetch, or external action requires per-call approval.
    case assisted

    /// Workspace Auto — agent runs freely inside the workspace sandbox. File
    /// edits, terminal commands, local git, viz, document creation auto-run.
    /// External side effects (network sends, host control, credentials, SSH
    /// remote, gateway outbound) still require approval.
    case workspaceAuto

    /// Agent Auto — Phase 2 placeholder. Disabled in the UI picker. Kept in the
    /// enum so storage migrations don't have to dance around an "unset Phase 2"
    /// case once the higher-trust mapping ships. Phase 1 falls back to
    /// `workspaceAuto` semantics if a stored conversation/project somehow has
    /// this set, so we never weaken security.
    case agentAuto

    /// Short, user-facing label rendered in pickers and the chat header pill.
    var displayName: String {
        switch self {
        case .assisted:      return "Assisted"
        case .workspaceAuto: return "Workspace Auto"
        case .agentAuto:     return "Agent Auto"
        }
    }

    /// One-line user-facing description for tooltips / picker subtitles.
    var explanation: String {
        switch self {
        case .assisted:
            return "Read-only tools run automatically. Anything that writes, sends, or fetches asks for approval."
        case .workspaceAuto:
            return "Agent runs freely inside the workspace sandbox. External actions still require approval."
        case .agentAuto:
            return "Coming soon — full autonomy for trusted external actions."
        }
    }

    /// Whether the user can pick this level in the UI today. Phase 1 ships
    /// `assisted` and `workspaceAuto`; `agentAuto` is shown disabled.
    var isUserSelectable: Bool {
        switch self {
        case .assisted, .workspaceAuto: return true
        case .agentAuto:                return false
        }
    }

    /// Default when a fresh install or fresh conversation has no recorded level.
    static let defaultLevel: AutonomyLevel = .assisted
}

// MARK: - Policy decision

/// Effective decision for a single tool call after autonomy + matrix have been
/// composed. The router uses this to decide whether to dispatch immediately,
/// surface the existing `.confirm` approval prompt, or refuse outright.
enum AutonomyPolicyDecision: Equatable {
    /// Tool runs without prompting. Caller should still log the call.
    case autoAllow

    /// Surface the existing approval prompt (matrix `.confirm` flow) before
    /// running. The reason is shown to the user.
    case requireApproval(reason: String)

    /// Tool is blocked outright. Caller returns an error result.
    case block(reason: String)
}

/// Risk classification for the approval UI. Derived from the matrix tier and
/// the side-effect classifier.
enum AutonomyRiskLevel: String, Codable, Equatable {
    case low
    case medium
    case high

    var displayName: String {
        switch self {
        case .low:    return "Low"
        case .medium: return "Medium"
        case .high:   return "High"
        }
    }
}

// MARK: - Tool side-effect classifier
//
// The matrix doesn't carry "this tool reaches outside the workspace" or
// "this tool talks to a credential vault" as first-class flags — those facts
// are spread across glob patterns and the freedom-mode allowlist. The
// autonomy mapping needs them explicitly, so we keep a small data-driven
// classifier here and fall back to suffix heuristics. The classifier is
// intentionally conservative: any tool we don't recognise is treated as
// "external side effect" so unknown tools default to requiring approval at
// Level 1 and Level 2.

struct AutonomyToolFacts: Equatable {
    /// True if the tool only reads state (no writes, sends, or fetches).
    let isReadOnly: Bool
    /// True if the tool's worst-case action is bounded by the workspace
    /// sandbox (writes inside `<workspace>/`, sandboxed terminal, local git
    /// commit/branch/stash, db_exec on workspace DB, archive extract/zip,
    /// document_create_*, viz_*, code/notes/files mutations).
    let mutatesWorkspaceOnly: Bool
    /// True if the tool can produce side effects outside the workspace
    /// (email send, gateway outbound, host control, ssh remote, browser
    /// fetch/navigate, downloads, package installs, git push/pull/PR,
    /// payments, place_order, screen recording, finder tags, contacts/photos
    /// reads, container ops, cargo/brew/npm install, etc.).
    let externalSideEffect: Bool
    /// True if the tool is gated by the credentials lock (credentials_*,
    /// history_read, self_learn_request_credential).
    let usesCredentials: Bool
}

enum AutonomyToolClassifier {
    /// Hard list of read-only tools that should always auto-run unless the
    /// matrix has elevated them above `.auto`. Names taken from the brief.
    private static let readOnlyTools: Set<String> = [
        "files_read", "files_list", "files_search", "files_grep", "files_glob", "files_info",
        "notes_read", "notes_list", "notes_open", "notes_view",
        "code_view", "code_open",
        "db_schema", "db_list", "db_query", "db_open",
        "lsp_hover", "lsp_definition", "lsp_references",
        "lsp_document_symbols", "lsp_workspace_symbols",
        "lsp_diagnostics", "lsp_completion",
        "history_read", "history_search",
        "memory_read", "memory_search", "memory_list",
        "browser_history", "browser_back", "browser_read_page",
        "terminal_read", "terminal_env",
        "audio_info",
        "image_ocr", "image_ocr_structured",
        "pdf_read", "pdf_page_text", "pdf_info",
        "archive_list",
        "regex_test", "hash_compute", "uuid_generate",
        "password_generate", "qr_decode", "unit_convert",
        "translate_text", "translate_detect",
        "data_query_json", "data_convert", "data_jq",
        "system_info", "process_list", "process_info",
        "container_list", "container_logs", "container_inspect",
        "image_list", "image_inspect",
        "ssh_list_hosts",
        "shortcuts_list",
        "photos_albums",
        "reminders_list", "reminders_lists",
        "screen_record_list_active",
        "download_progress",
        "finder_tag_list",
        "vm_clipboard_history_read",
        "decision_record", "decision_recall", "decision_review", "decision_list",
        "rss_unread",
        "weather_now", "stock_quote",
        "maps_geocode", "maps_reverse_geocode", "maps_search",
        "maps_directions", "maps_distance",
        "files_preview",
        "vm_status", "vm_get_state",
        "wide_scratchpad_append",
        "plan_read", "plan_update_subtask", "plan_log_decision",
        "verify_completion",
        "list_mcp_connections", "request_mcp_connection",
        "task", "wide_research", "fast_mode",
        "self_learn_propose_tool", "self_learn_list_drafts",
        "self_learn_discard_draft",
        "network_list_peers", "network_receive_messages", "network_set_status",
        "semdiff_highlight_risks",
        "timer_set",
        "goal_push", "goal_pop", "goal_backtrack", "goal_status"
    ]

    /// Tools that mutate state but stay confined to the workspace (so
    /// Level 2 can auto-run them).
    private static let workspaceScopedTools: Set<String> = [
        "files_write", "files_edit", "files_append", "files_delete", "files_move", "files_mkdir",
        "notes_create", "notes_edit", "notes_append", "notes_save",
        "code_create", "code_write", "code_edit", "code_insert", "code_save",
        "terminal_run", "terminal_clear", "terminal_echo",
        "handoff_append",
        "python_act",
        "db_exec", "db_import_csv",
        "archive_extract", "archive_create_zip", "archive_create_tar",
        "pdf_extract_images", "pdf_render", "pdf_merge", "pdf_split", "pdf_fill_form", "pdf_ocr",
        "document_create_pdf", "document_create_docx", "document_create_rtf",
        "document_create_xlsx", "document_create_pptx", "document_create_text",
        "qr_encode",
        "ffmpeg_trim", "ffmpeg_extract_audio",
        "workspace_organize",
        "ide_git_commit", "ide_git_branch", "ide_git_stash",
        // NOTE: claude_code_delegate, image_screenshot, image_screenshot_window,
        // and image_generate are intentionally NOT listed here — they access
        // host state (screenshots leak host screen) or spawn network-bound
        // subprocesses (Claude Code). image_analyze_screenshot reads workspace only.
        "audio_transcribe",
        "semdiff_compare", "semdiff_suggest_migration_notes"
    ]

    /// Tools that produce credential / history vault access.
    private static let credentialTools: Set<String> = [
        "credentials_read", "credentials_write", "credentials_delete",
        "credentials_list",
        "history_read",
        "self_learn_request_credential"
    ]

    /// Resolve facts about a tool name. The classifier always returns a
    /// fully populated `AutonomyToolFacts` — unknown tools are conservatively
    /// labelled "external side effect" so Level 1 + Level 2 fall through to
    /// `requireApproval`.
    static func facts(for toolName: String) -> AutonomyToolFacts {
        let isCred = credentialTools.contains(toolName)
            || toolName.hasPrefix("credentials_")
            || toolName == "self_learn_request_credential"

        if isCred {
            return AutonomyToolFacts(
                isReadOnly: false,
                mutatesWorkspaceOnly: false,
                externalSideEffect: false,
                usesCredentials: true
            )
        }

        if readOnlyTools.contains(toolName) {
            return AutonomyToolFacts(
                isReadOnly: true,
                mutatesWorkspaceOnly: false,
                externalSideEffect: false,
                usesCredentials: false
            )
        }

        if workspaceScopedTools.contains(toolName) {
            return AutonomyToolFacts(
                isReadOnly: false,
                mutatesWorkspaceOnly: true,
                externalSideEffect: false,
                usesCredentials: false
            )
        }

        // BUG FIX: tool families that reach the network but whose suffix
        // (`_search`, `_read`, `_info`) would be misclassified as read-only
        // by the heuristic below. Force-classify as external so the autonomy
        // gate matches the brief ("fetches ask for approval").
        let networkFetchPrefixes = [
            "browser_", "browseruse_",
            "web_", "rss_",
            "linux_browser_",
            "brew_", "npm_", "pip_", "cargo_",
        ]
        for prefix in networkFetchPrefixes {
            if toolName.hasPrefix(prefix) {
                return AutonomyToolFacts(
                    isReadOnly: false,
                    mutatesWorkspaceOnly: false,
                    externalSideEffect: true,
                    usesCredentials: false
                )
            }
        }

        // Suffix heuristics for read-only and workspace-only families. Match
        // the matrix's glob conventions so a new tool with a `_read` /
        // `_search` / `_list` / `_status` / `_info` suffix automatically
        // becomes read-only without a code change. Network-fetch families
        // are caught by the prefix block above before reaching this point.
        if toolName.hasSuffix("_read")
            || toolName.hasSuffix("_search")
            || toolName.hasSuffix("_list")
            || toolName.hasSuffix("_status")
            || toolName.hasSuffix("_info")
            || toolName.hasSuffix("_view") {
            return AutonomyToolFacts(
                isReadOnly: true,
                mutatesWorkspaceOnly: false,
                externalSideEffect: false,
                usesCredentials: false
            )
        }

        // viz_* tools render into the sandboxed workspace.
        if toolName.hasPrefix("viz_") {
            return AutonomyToolFacts(
                isReadOnly: false,
                mutatesWorkspaceOnly: true,
                externalSideEffect: false,
                usesCredentials: false
            )
        }

        // Unknown tool — fail closed. We mark it external-side-effect so both
        // Level 1 and Level 2 drop into the approval path. Never auto-run a
        // tool we don't recognise.
        return AutonomyToolFacts(
            isReadOnly: false,
            mutatesWorkspaceOnly: false,
            externalSideEffect: true,
            usesCredentials: false
        )
    }

    /// Risk level for the approval UI. Derived from matrix tier and facts.
    static func risk(toolName: String, baseTier: PermissionLevel,
                     facts: AutonomyToolFacts) -> AutonomyRiskLevel {
        if baseTier == .restricted || baseTier == .blocked { return .high }
        if facts.usesCredentials { return .high }
        if facts.externalSideEffect { return .medium }
        if facts.mutatesWorkspaceOnly { return .low }
        return .low
    }
}

// MARK: - Policy mapping

extension AutonomyLevel {
    /// Resolve the autonomy-layer decision for one tool call. The router
    /// composes this with the matrix decision: if the matrix says `.confirm`
    /// or stricter, that floor wins. If the matrix says `.auto`, this method
    /// can ratchet up to `.requireApproval` based on the autonomy level.
    ///
    /// `restrictedOrBlocked` is preserved EXACTLY as the matrix decided —
    /// AutonomyLevel never weakens those tiers. Callers must check the matrix
    /// floor first.
    func policyDecision(toolName: String,
                        baseTier: PermissionLevel,
                        facts: AutonomyToolFacts) -> AutonomyPolicyDecision {
        // Hard floors that AutonomyLevel never weakens.
        if baseTier == .blocked {
            return .block(reason: "Tool is blocked by permission policy.")
        }
        if baseTier == .restricted {
            return .requireApproval(
                reason: "Restricted tier — credential unlock or re-authentication required."
            )
        }

        switch self {
        case .assisted:
            // Read-only auto-runs. Everything else requires approval.
            if facts.isReadOnly { return .autoAllow }
            if facts.usesCredentials {
                return .requireApproval(reason: "Credential access requires approval.")
            }
            if facts.mutatesWorkspaceOnly {
                return .requireApproval(reason: "Assisted level requires approval before workspace edits.")
            }
            if facts.externalSideEffect {
                return .requireApproval(reason: "Assisted level requires approval before external actions.")
            }
            return .requireApproval(reason: "Assisted level requires approval for this tool.")

        case .workspaceAuto:
            if facts.isReadOnly { return .autoAllow }
            if facts.usesCredentials {
                return .requireApproval(reason: "Credential access always requires approval.")
            }
            if facts.mutatesWorkspaceOnly { return .autoAllow }
            if facts.externalSideEffect {
                return .requireApproval(reason: "External action requires approval at this level.")
            }
            // Unknown / unclassified → require approval (fail closed).
            return .requireApproval(reason: "Unrecognised tool — approval required at this level.")

        case .agentAuto:
            // Phase 2 placeholder — fall back to workspaceAuto semantics so
            // we never silently weaken security if a stored conversation has
            // this set.
            return AutonomyLevel.workspaceAuto.policyDecision(
                toolName: toolName,
                baseTier: baseTier,
                facts: facts
            )
        }
    }
}
