// AgentAutoToolKinds.swift — Phase 2 helper. Classifies tool calls by the
// kind of resource they consume so the cap counters know which budget to
// charge. Kept separate from `AutonomyToolClassifier` so we don't touch
// Phase 1's public surface (the bug-hunter agent owns the classifier
// during this phase).

import Foundation

enum AgentAutoToolKind {
    /// Generic external fetch — counts toward `maxExternalFetches`.
    case externalFetch
    /// File delete — counts toward `maxFileDeletes`.
    case fileDelete
    /// Workspace mutation that creates / writes / appends / moves a file —
    /// counts toward `maxChangedFiles` (set semantics, by path).
    case fileMutate
    /// Outbound message send — counted under `maxToolCalls` only.
    case messageSend
    /// Anything else — counted under `maxToolCalls` only.
    case other
}

enum AgentAutoToolKindClassifier {

    // BUG FIX: previously omitted browser_search, browser_extract_links,
    // rss_subscribe, rss_unread — every fetch path that surfaces external
    // content to the model must charge `maxExternalFetches` AND must run
    // through the prompt-injection guard, so they all need to classify as
    // .externalFetch.
    private static let externalFetchTools: Set<String> = [
        "browser_navigate", "browser_fetch", "browser_read_page",
        "browser_search", "browser_extract_links",
        "browseruse_navigate", "browseruse_get_dom", "browseruse_screenshot",
        "browseruse_evaluate", "browseruse_click", "browseruse_type",
        "browseruse_scroll_to_text", "browseruse_send_keys",
        "rss_read", "rss_subscribe", "rss_unread",
        "web_search",
    ]

    private static let fileDeleteTools: Set<String> = [
        "files_delete",
    ]

    private static let fileMutateTools: Set<String> = [
        "files_write", "files_append", "files_mkdir", "files_move", "files_edit",
        "handoff_append",
        "notes_create", "notes_edit", "notes_append", "notes_save",
        "code_create", "code_write", "code_edit", "code_insert", "code_save",
        "ide_create", "ide_write", "ide_edit", "ide_multi_edit", "ide_insert",
        "ide_delete_lines", "ide_save", "ide_save_all", "ide_search_replace",
        "document_create_pdf", "document_create_docx", "document_create_rtf",
        "document_create_xlsx", "document_create_pptx", "document_create_text",
        "archive_extract", "archive_create_zip", "archive_create_tar",
        "qr_encode",
        "claude_code_delegate",
    ]

    // Cross-ref: AgentAutoPolicy.gatewaySendTools and Agent/Security/DomainAllowlist.swift
    private static let messageSendTools: Set<String> = [
        "telegram_send", "slack_send", "discord_send", "whatsapp_send",
        "email_send", "email_reply", "email_forward",
        "network_send_message", "network_send_file",
    ]

    static func classify(_ name: String) -> AgentAutoToolKind {
        if externalFetchTools.contains(name) { return .externalFetch }
        if fileDeleteTools.contains(name) { return .fileDelete }
        if fileMutateTools.contains(name) { return .fileMutate }
        if messageSendTools.contains(name) { return .messageSend }
        return .other
    }

    /// Best-effort path extraction for a mutation. Used to populate the
    /// `changedFiles` set so the ratchet trips after `maxChangedFiles`
    /// distinct files have been touched. Returns nil when the tool didn't
    /// emit a path argument the classifier knows about.
    static func extractPath(toolName: String,
                            arguments: [String: ToolValue]) -> String? {
        // For archive_extract, the mutation destination is dest_dir, not path (the source).
        if toolName == "archive_extract" {
            if let s = arguments["dest_dir"]?.stringValue, !s.isEmpty { return s }
        }
        let pathKeys = ["path", "to", "file", "filename", "destination",
                        "output_path", "dest_dir", "name", "project_path"]
        for k in pathKeys {
            if let s = arguments[k]?.stringValue, !s.isEmpty {
                return s
            }
        }
        return nil
    }
}
