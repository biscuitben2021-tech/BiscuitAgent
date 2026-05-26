// CapabilityClassifier.swift — Shared verb-based capability classifier
// Location: Sources/Biscuits/Agent/
//
// Single source of truth for the one-word capability folder a skill or
// MCP plugin lands in on disk. The user-facing rule is "the folder is
// named a word that means what the tool does" — verbs over domains, so
// a `create_graph` tool ends up under `create/` and a `make_pdf` tool
// ends up under `format/`. Both `SkillStore` and `PluginManager` route
// through this so the vocabulary stays consistent across the workspace.
//
// Why a single classifier:
//   * The agent retrieval path (system prompt + skill catalog) can scope
//     to one capability when intent keywords match, dropping the token
//     cost of including every skill / MCP tool every turn.
//   * When the user installs a new MCP server or the SLL captures a new
//     skill, the same classifier picks the folder — no per-call-site drift.
//
// Design rules:
//   * **Pure, deterministic, offline.** Keyword map → first match wins.
//     No LLM call. Cheap enough to run on every skill save and every
//     plugin install.
//   * **Verb-first.** Folder names are short verbs/verb-nouns:
//     `create`, `format`, `search`, `analyze`, `communicate`, `manage`,
//     `transform`, `query`, `fetch`, `summarize`, plus a `other`
//     fallback. Order in the table matters — the FIRST entry whose
//     keyword list matches the input wins, so put the more specific
//     verbs above their generic siblings.
//   * **Single-word.** Folder names contain no separators so the path
//     `<root>/.biscuits/skills/<capability>/<skill-id>/` stays simple.

import Foundation

/// One-word capability buckets every skill / plugin lands in. Keep this
/// list short — every entry is a directory on disk and the agent
/// catalogues them in the system prompt.
enum AgentCapability: String, CaseIterable, Sendable {
    /// Tools that author new artifacts: graphs, charts, code files,
    /// generated content. The user's example "create-graph" lands here.
    case create
    /// Tools that render or export to a specific format: PDF, DOCX,
    /// presentations, slides, markdown rendering. The user's example
    /// "make-pdf" lands here.
    case format
    /// Tools that look up / find / research information.
    case search
    /// Tools that examine, score, or summarise data once it has been
    /// gathered (analytics, statistics, profiling).
    case analyze
    /// Tools that send messages, notifications, emails, or otherwise
    /// reach an external recipient.
    case communicate
    /// Tools that organise, move, rename, clean up, or otherwise manage
    /// state in place.
    case manage
    /// Tools that convert content between forms (CSV→JSON, audio
    /// transcription, image-format conversion, encoding swaps).
    case transform
    /// Tools that issue structured queries against databases or APIs
    /// where the verb is "ask the system for a specific record".
    case query
    /// Tools that retrieve content from the network — downloads, scrapes,
    /// HTTP fetches, RSS pulls.
    case fetch
    /// Tools that condense long content into a shorter form.
    case summarize
    /// Catch-all when no other category fits. Agents should try to avoid
    /// landing here — it implies the tool name + description are vague.
    case other
}

/// Verb-based classifier shared by `SkillStore` and `PluginManager`.
/// Stateless; safe to call from any actor.
enum CapabilityClassifier {

    /// Keyword table — first row whose keywords match wins. Order is
    /// load-bearing: more specific verbs (`create`, `format`) sit above
    /// generic noun categories so the user's spec ("create-graph" →
    /// `create`, "make-pdf" → `format`) holds.
    private static let table: [(capability: AgentCapability, keywords: [String])] = [
        (.create, [
            "create", "make", "generate", "author", "draft", "build",
            "compose", "produce", "render new", "synthesize", "scaffold"
        ]),
        (.format, [
            "format", "export", "render", "pdf", "docx", "document", "presentation",
            "slides", "slide deck", "ppt", "pptx", "epub", "html export",
            "print", "typeset", "stylize"
        ]),
        (.fetch, [
            "fetch", "download", "scrape", "crawl", "rss", "feed", "pull",
            "http get", "request url", "retrieve url"
        ]),
        (.search, [
            "search", "lookup", "find", "investigate", "research", "discover",
            "browse for", "google"
        ]),
        (.analyze, [
            "analyze", "analyse", "score", "profile", "diagnose", "evaluate",
            "audit", "inspect", "compare", "benchmark", "metric"
        ]),
        (.summarize, [
            "summarize", "summarise", "condense", "tldr", "shorten",
            "abstract", "outline"
        ]),
        (.transform, [
            "transform", "convert", "translate", "transcribe", "encode",
            "decode", "reformat", "csv to json", "json to csv", "parse",
            "serialize", "deserialize", "rewrite as"
        ]),
        (.communicate, [
            "email", "message", "notify", "send", "post", "publish",
            "telegram", "slack", "discord", "whatsapp", "sms", "broadcast",
            "alert"
        ]),
        (.query, [
            "query", "sql", "database", "db_", "select from", "fetch row",
            "graphql", "rest call", "api call"
        ]),
        (.manage, [
            "manage", "organize", "organise", "clean", "tidy", "sort",
            "rename", "move file", "delete file", "archive", "git commit",
            "git branch", "git push", "filesystem"
        ])
    ]

    /// Classify a skill or plugin from its name + description (and any
    /// optional keyword list). Returns `.other` when nothing matches.
    /// Comparison is lower-case substring containment — fast and good
    /// enough for the verb-vocabulary the table is built from.
    static func classify(name: String,
                         description: String = "",
                         keywords: [String] = []) -> AgentCapability {
        let needle = ([name, description] + keywords)
            .joined(separator: " ")
            .lowercased()

        guard !needle.isEmpty else { return .other }

        for (capability, kws) in table {
            for kw in kws {
                if needle.contains(kw) { return capability }
            }
        }
        return .other
    }

    /// Convenience: return the directory-safe folder name for a given
    /// classification. Keeps every call site from typing `.rawValue`.
    static func folderName(for capability: AgentCapability) -> String {
        capability.rawValue
    }

    /// Every capability folder name in declaration order. Used by
    /// retrieval paths that want to enumerate the disk layout.
    static var allFolders: [String] {
        AgentCapability.allCases.map(\.rawValue)
    }

    /// True iff `name` matches one of the capability folder names. Used
    /// during migration to distinguish "this directory is a capability
    /// bucket" from "this directory is a skill/plugin id".
    static func isCapabilityFolder(_ name: String) -> Bool {
        AgentCapability(rawValue: name) != nil
    }
}
