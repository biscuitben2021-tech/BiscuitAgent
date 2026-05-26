import Foundation

// MARK: - Gateway Artifact Collector
//
// Walks the slice of messages produced during a single gateway turn and
// surfaces files the agent created or modified. The gateway uploads those
// files back to the originating platform (Telegram/Discord/Slack/WhatsApp/
// WeCom) so a remote user gets the same "real app" experience as the desktop
// — when the agent runs `image_generate`, the resulting PNG actually lands
// in the chat.
//
// Two extraction strategies, applied per tool call:
//   1. Argument-driven — a curated map of `tool name → which argument carries
//      the output path`. Used by tools where the path is an input
//      (`files_write`, `code_create`, `archive_create_zip`, `pdf_merge`, etc.).
//   2. Result-content regex — for tools that pick the path themselves and
//      report it in the result content (`image_generate`, `image_screenshot`,
//      `image_screenshot_window`). Matches `/root/Workspace/<path>` segments.
//
// Errored tool calls are skipped (the file likely doesn't exist on disk).
// Duplicates across multiple calls in the same turn are coalesced.

struct GatewayArtifact: Equatable {
    /// Agent-side path inside the workspace, e.g.
    /// `/root/Workspace/Downloads/report.pdf`. Caller materialises via
    /// `AgentOSBridge.downloadFile(from:)` to get a host URL.
    let agentPath: String
    /// Display name we surface to the user in the caption (filename only).
    let displayName: String
    /// Coarse classification driving Telegram sendPhoto vs sendDocument etc.
    let kind: PlatformFileKind
    /// Tool that produced the artifact. Used for the caption text only,
    /// e.g. "report.pdf — pdf_merge".
    let toolName: String
}

struct GatewayArtifactCollector {

    /// Map of tool name to the argument key whose value is the output path.
    /// Tools that emit ONE file under a known argument key live here. Tools
    /// that pick their own path live in `pathExtractingTools` and we parse
    /// their result content instead.
    private static let toolArgPathKeys: [String: String] = [
        // VMFilesApp
        "files_write":           "path",
        "files_append":          "path",

        // VMIDEApp
        "code_create":           "path",
        "code_write":            "path",
        "code_edit":             "path",
        "code_save":             "path",
        "ide_create":            "path",
        "ide_write":             "path",
        "ide_edit":              "path",
        "ide_save":              "path",

        // VMNotesApp
        "notes_save":            "path",
        "notes_create":          "path",

        // VMArchiveApp
        "archive_create_zip":    "output_path",
        "archive_create_tar":    "output_path",

        // VMPDFApp — single-file outputs only (split/extract emit dirs and are
        // intentionally excluded; user can navigate via files_list).
        "pdf_merge":             "output_path",
        "pdf_fill_form":         "output_path"
    ]

    /// Tools whose path we must parse out of the `ToolResultPayload.content`
    /// because the path isn't an input argument. The result text for each
    /// follows a stable `"... saved to /root/Workspace/<path> (..."` shape.
    private static let pathExtractingTools: Set<String> = [
        "image_generate",
        "image_screenshot",
        "image_screenshot_window"
    ]

    /// Hard cap on the number of artifacts surfaced per turn. A pathological
    /// agent run that calls `files_write` 200× in one turn would otherwise
    /// dump 200 files into the chat. Capping here is graceful (we still
    /// deliver the text response and the first N artifacts).
    static let maxArtifactsPerTurn = 8

    /// Maximum file size we will upload. Platform caps:
    ///   • Telegram sendDocument → 50 MB
    ///   • WhatsApp /media       → 100 MB (variable per type)
    ///   • Slack files.upload    → 1 GB (but we don't want to chew through
    ///                              free-tier storage on accident)
    ///   • Discord (free tier)   → 10 MB
    ///   • WeCom /media/upload   → 20 MB image, 100 MB file
    /// 25 MB is the largest universal-safe ceiling.
    static let maxArtifactSize: Int = 25 * 1024 * 1024

    /// Per-platform upload caps. The gateway picks the smallest of
    /// `maxArtifactSize` and `maxArtifactSize(forPlatform:)` so a Discord
    /// upload of a 25 MB file fails locally with a clear message rather
    /// than at the Discord API with an opaque "file upload failed".
    /// Each value reflects the documented platform limit; the artifact
    /// collector compares against this before invoking the adapter's
    /// `sendFile`.
    static func maxArtifactSize(forPlatform platform: String) -> Int {
        switch platform {
        case "discord":   return 10 * 1024 * 1024     // 10 MB Discord free tier
        case "telegram":  return 50 * 1024 * 1024     // 50 MB sendDocument
        case "slack":     return 25 * 1024 * 1024     // 25 MB universal-safe (Slack supports much more but we cap)
        case "whatsapp":  return 100 * 1024 * 1024    // 100 MB Meta /media (varies by type)
        case "wecom":     return 20 * 1024 * 1024     // 20 MB image / 100 MB file (use smaller for safety)
        default:          return maxArtifactSize       // Fallback to universal cap
        }
    }

    /// Walk `newMessages` (the slice of conversation messages produced
    /// during the just-finished turn) and return the artifacts we should
    /// surface to the platform. Order is preserved — first-produced first.
    static func collect(from newMessages: [AssistantMessage]) -> [GatewayArtifact] {
        // Index assistant tool calls by their toolCallID so we can join them
        // with the corresponding tool-result message in O(1).
        var callsByID: [String: ToolCall] = [:]
        for msg in newMessages where msg.role == .assistant {
            if let calls = msg.toolCalls {
                for call in calls {
                    callsByID[call.id] = call
                }
            }
        }

        var artifacts: [GatewayArtifact] = []
        var seenPaths = Set<String>()

        for msg in newMessages where msg.role == .tool {
            guard let result = msg.toolResult, !result.isError,
                  let call = callsByID[result.toolCallID] else { continue }

            // Path 1: tool whose output path is an input argument.
            if let argKey = toolArgPathKeys[call.name],
               let path = call.arguments[argKey]?.stringValue?.trimmedNonEmpty {
                appendArtifact(path: path, toolName: call.name,
                               into: &artifacts, seen: &seenPaths)
                continue
            }

            // Path 2: tool whose path is reported in result content.
            if pathExtractingTools.contains(call.name) {
                let extracted = extractWorkspacePaths(from: result.content)
                for path in extracted {
                    appendArtifact(path: path, toolName: call.name,
                                   into: &artifacts, seen: &seenPaths)
                    if artifacts.count >= maxArtifactsPerTurn { break }
                }
                continue
            }
        }

        return artifacts
    }

    // MARK: - Helpers

    /// Add an artifact entry if we haven't seen the path yet and we're under
    /// the per-turn cap. Defensive: reject paths containing `..` segments
    /// here even though `bridge.downloadFile` enforces workspace
    /// containment downstream — keeps obviously-malformed paths out of
    /// the audit log and avoids a wasted bridge call.
    private static func appendArtifact(path: String, toolName: String,
                                       into artifacts: inout [GatewayArtifact],
                                       seen: inout Set<String>) {
        guard !seen.contains(path), artifacts.count < maxArtifactsPerTurn else { return }
        // Path-traversal rejection: any segment equal to ".." disqualifies
        // the artifact. The downstream filesystem layer would reject it
        // anyway via `pathComponents.starts(with:)` containment, but
        // failing fast here is cheaper than a round-trip to fileInfo.
        let segments = path.split(separator: "/")
        if segments.contains("..") { return }
        seen.insert(path)
        let displayName = (path as NSString).lastPathComponent
        let kind = PlatformFileKind.fromFilename(displayName)
        artifacts.append(GatewayArtifact(
            agentPath: path, displayName: displayName,
            kind: kind, toolName: toolName
        ))
    }

    /// Grab every workspace-relative path embedded in a tool-result string.
    /// Targets the canonical agent-side prefix (`/root/Workspace/`) and stops
    /// at the first whitespace, parenthesis, or quote — the surrounding
    /// punctuation in `"Image saved to /root/Workspace/Downloads/foo.png (200KB)"`.
    /// Returns paths in the order they appear so we preserve "the file the
    /// agent just created" intent.
    static func extractWorkspacePaths(from content: String) -> [String] {
        // The character set that ENDS a path. Stops at whitespace, balanced
        // and unbalanced punctuation, and quote characters that wrap paths
        // in some result strings.
        let stopChars: Set<Character> = [
            " ", "\t", "\n", "\r",
            ")", "(", "]", "[", "}", "{",
            "\"", "'", "`",
            ",", ";"
        ]
        let prefix = "/root/Workspace/"
        var results: [String] = []
        var seen = Set<String>()
        var index = content.startIndex
        while index < content.endIndex {
            guard let range = content.range(of: prefix, range: index..<content.endIndex) else {
                break
            }
            // Walk forward from the prefix end to the first stop character.
            var endIdx = range.upperBound
            while endIdx < content.endIndex, !stopChars.contains(content[endIdx]) {
                endIdx = content.index(after: endIdx)
            }
            let path = String(content[range.lowerBound..<endIdx])
            // Reject paths that are just `/root/Workspace/` with no leaf, or
            // paths ending in a slash (directory, not a file).
            if path.count > prefix.count && !path.hasSuffix("/") && !seen.contains(path) {
                seen.insert(path)
                results.append(path)
            }
            index = endIdx
        }
        return results
    }
}

// MARK: - String helpers

private extension String {
    /// Trim leading/trailing whitespace; return nil if the result is empty.
    /// Used by the argument extractor so `"   "` doesn't slip through as a
    /// "valid" path.
    var trimmedNonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
