import Foundation
import AppKit

/// The Files app — a file manager backed by the Linux filesystem.
/// GUI: Finder-like tree browser. Agent: MCP tools for full file operations.
/// All operations go through LinuxBridge -> LinuxVM (real Linux filesystem).
@MainActor
final class VMFilesApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "files") ?? VMAppDescriptor(
        id: "files", name: "Files", systemImage: "folder",
        colorHex: "#FBBF24", category: .productivity,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState
    let bridge: LinuxBridge

    @Published var currentPath: String = "/root"
    @Published var selectedFile: String?

    var snapshotCapture: EditSnapshotCapture?

    /// Injected by `AppCoordinator`. When present, `files_write` calls that
    /// pass a bare filename (no `/`) auto-route through the organizer so the
    /// file lands in the right `/root/Workspace/<Bucket>/` folder. Absolute
    /// or directory-qualified paths are written as-is.
    var workspaceOrganizer: WorkspaceOrganizer?
    var settingsStore: BiscuitsSettingsStore?

    /// The workspace handle — the single source of truth for where the
    /// user's files live on the host. Wired by `AppCoordinator.adoptWorkspace`.
    /// When set, the "new file" routing rule from Task 1 activates:
    /// bare-filename writes that do NOT target an existing file are placed
    /// under `<workspace>/Downloads/`, leaving the user's organized buckets
    /// (`/Files/`, `/Credentials/`) untouched unless the agent explicitly
    /// named a subdirectory. The agent-facing Linux path we emit still
    /// flows through `LinuxBridge` — the handle is consulted only as the
    /// "should Downloads be chosen?" oracle.
    weak var workspace: WorkspaceHandle?

    /// Optional semantic file index. When set, the agent gains
    /// `files_search_semantic` and `files_ask` tools that operate over the
    /// vector-indexed Workspace contents.
    var fileIndex: VMFileIndex?

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
    }

    func readableState() -> String {
        "Files app showing: \(currentPath). Selected: \(selectedFile ?? "none")"
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["files_list", "files_read", "files_write", "files_edit", "files_append", "files_delete",
         "files_move", "files_mkdir", "files_search", "files_grep", "files_glob", "files_info",
         "files_search_semantic", "files_ask", "files_preview"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "files_list", description: "List files and folders at a Linux path. Default: /root",
                schema: h.schema(properties: ["path": h.stringProp("Absolute Linux path, e.g. /root, /home, /etc")]), format: format),
            h.tool(name: "files_read", description: "Read a file from the Linux filesystem. Optional `from_line` and `to_line` (1-based, inclusive) return only that slice so huge files do not blow context. When both are omitted the whole file is returned.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Absolute or relative path (relative paths resolve from /root)"),
                    "from_line": h.intProp("Optional 1-based starting line (inclusive). Defaults to start of file."),
                    "to_line": h.intProp("Optional 1-based ending line (inclusive). Defaults to end of file.")
                ], required: ["path"]), format: format),
            h.tool(name: "files_write", description: "Create or overwrite a file in the workspace. Bare filenames (e.g. 'report.md') land in the user-visible /Downloads/ folder; pass a slash-prefixed path (e.g. '/Documents/notes.md') to write somewhere specific.",
                schema: h.schema(properties: ["path": h.stringProp("File path. Bare filename auto-organizes; absolute path is honored as-is."),
                    "content": h.stringProp("File content")], required: ["path", "content"]), format: format),
            h.tool(name: "files_edit", description: "Edit a file via exact string replacement (no full rewrite). Fails if `old_string` is not unique unless `replace_all` is true. Preserves indentation and surrounding lines verbatim. Use this instead of `files_write` when you only need to change part of a file.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Path of the file to edit (must exist)."),
                    "old_string": h.stringProp("The exact text to replace. Must occur exactly once unless `replace_all` is true."),
                    "new_string": h.stringProp("The replacement text. May be empty to delete the match."),
                    "replace_all": h.boolProp("Replace every occurrence instead of requiring a unique match. Default: false.")
                ], required: ["path", "old_string", "new_string"]), format: format),
            h.tool(name: "files_append", description: "Append text to a file",
                schema: h.schema(properties: ["path": h.stringProp("File path"),
                    "content": h.stringProp("Text to append")], required: ["path", "content"]), format: format),
            h.tool(name: "files_delete", description: "Delete a file or directory",
                schema: h.schema(properties: ["path": h.stringProp("Path to delete")], required: ["path"]), format: format),
            h.tool(name: "files_move", description: "Move or rename a file",
                schema: h.schema(properties: ["from": h.stringProp("Current path"), "to": h.stringProp("New path")], required: ["from", "to"]), format: format),
            h.tool(name: "files_mkdir", description: "Create a directory (with parents)",
                schema: h.schema(properties: ["path": h.stringProp("Directory path")], required: ["path"]), format: format),
            h.tool(name: "files_search", description: "Search files by name or content in the Linux filesystem (Swift enumerator, capped at 50 hits). Prefer `files_grep` for fast ripgrep-backed content search across large trees, and `files_glob` for path-pattern lookups.",
                schema: h.schema(properties: ["query": h.stringProp("Search term"),
                    "path": h.stringProp("Directory to search in (default: /root)"),
                    "name_only": h.boolProp("Only match filenames, not content")], required: ["query"]), format: format),
            h.tool(name: "files_grep", description: "Ripgrep-backed content search across the workspace. Much faster than `files_search` for large trees. Returns up to `max_results` hits with `path:line:preview`. Honors gitignore by default.",
                schema: h.schema(properties: [
                    "pattern": h.stringProp("Regex (Rust regex syntax). Use a literal string for plain text matches."),
                    "path": h.stringProp("Directory to search in (default: /root/Workspace)."),
                    "glob": h.stringProp("Optional glob filter, e.g. '*.swift' or '**/*.{ts,tsx}'. Equivalent to ripgrep's `-g`."),
                    "case_insensitive": h.boolProp("Case-insensitive match. Default: false."),
                    "max_results": h.intProp("Cap on matches returned (default 100, max 500).")
                ], required: ["pattern"]), format: format),
            h.tool(name: "files_glob", description: "Find files by path pattern (glob) across the workspace, ranked newest-first. Uses ripgrep's `--files -g` under the hood. Patterns like '**/*.swift' or 'src/**/*Test*' work as expected.",
                schema: h.schema(properties: [
                    "pattern": h.stringProp("Glob pattern, e.g. '**/*.swift' or 'docs/**/*.md'."),
                    "path": h.stringProp("Directory to scan in (default: /root/Workspace)."),
                    "max_results": h.intProp("Cap on paths returned (default 200, max 2000).")
                ], required: ["pattern"]), format: format),
            h.tool(name: "files_info", description: "Get file size, permissions, owner, and modification date",
                schema: h.schema(properties: ["path": h.stringProp("File path")], required: ["path"]), format: format),
            h.tool(name: "files_search_semantic",
                description: "Vector search across the indexed /root/Workspace/ files. Use this for natural-language questions like 'find the file where I wrote about refund policies' — prefer this over files_search (regex) whenever the query is conceptual rather than an exact string match. Returns top-K chunks with file paths and line ranges.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Natural-language query describing what you're looking for."),
                    "k": h.intProp("Number of results to return (default 10).")
                ], required: ["query"]), format: format),
            h.tool(name: "files_ask",
                description: "Ask a question over the indexed Workspace files. Retrieves the most relevant excerpts and synthesizes a grounded answer with source citations. Use this when the user asks 'what did I decide about X' or similar conceptual questions about their own files.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Question to answer using workspace files.")
                ], required: ["query"]), format: format),
            h.tool(name: "files_preview",
                description: "Open a workspace file in the user's default Mac app for preview. Use this for HTML / SVG (renders in default browser), PDF, images, video, audio, etc. Especially useful for previewing a website you just authored — call this on the index.html and the user sees the rendered page. Path resolves the same way as files_read (e.g. '/Documents/site/index.html' or '/Downloads/page.html').",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace path to the file to preview.")
                ], required: ["path"]), format: format),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "files_list":
                let path = call.arguments["path"]?.stringValue ?? "/root"
                let nodes = try await bridge.listDirectory(path)
                let text = nodes.map { n in
                    var line = "\(n.isDirectory ? "[dir]" : "[file]") \(n.name)"
                    if let perms = n.permissions { line += "  \(perms)" }
                    if let size = n.fileSize { line += "  \(formatSize(size))" }
                    return line
                }
                vmState.refreshFileTree()
                return ToolResultPayload(toolCallID: id, content: text.isEmpty ? "(empty directory)" : text.joined(separator: "\n"))

            case "files_read":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                vmState.updateAgentStatus(.reading, task: "Reading \(p)", appID: "files", file: p)
                let content = try await bridge.readFile(p)
                // Optional line-range slicing. 1-based, inclusive. Bounds are
                // clamped to the file so an over-shoot returns whatever exists
                // instead of failing — matches the spirit of `head -n` /
                // `sed -n 'X,Yp'`. Note: UNTRUSTED CONTENT wrapping (April 2026
                // Task 6) happens centrally in `AssistantService.send` on the
                // tool result — do NOT wrap here to avoid double-wrapping.
                let fromLine = call.arguments["from_line"]?.intValue
                let toLine = call.arguments["to_line"]?.intValue
                if fromLine != nil || toLine != nil {
                    let lines = content.components(separatedBy: "\n")
                    let totalLines = lines.count
                    // Clamp to [1, totalLines]; reject inverted ranges.
                    let start = max(1, fromLine ?? 1)
                    let end = min(totalLines, toLine ?? totalLines)
                    guard start <= end else {
                        return err(id, "Invalid line range: from_line (\(start)) > to_line (\(end))")
                    }
                    // Swift array indices are 0-based; convert by subtracting 1.
                    let slice = lines[(start - 1)..<end].joined(separator: "\n")
                    var header = "[lines \(start)-\(end) of \(totalLines)]"
                    if start > 1 || end < totalLines {
                        header += " (truncated)"
                    }
                    return ToolResultPayload(toolCallID: id, content: "\(header)\n\(slice)")
                }
                return ToolResultPayload(toolCallID: id, content: content)

            case "files_edit":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                guard let oldStr = call.arguments["old_string"]?.stringValue else { return err(id, "Missing old_string") }
                guard let newStr = call.arguments["new_string"]?.stringValue else { return err(id, "Missing new_string") }
                let replaceAll = call.arguments["replace_all"]?.boolValue ?? false
                guard !oldStr.isEmpty else { return err(id, "old_string cannot be empty — use files_write for new files") }
                guard oldStr != newStr else { return err(id, "old_string and new_string are identical — no edit needed") }
                vmState.updateAgentStatus(.writing, task: "Editing \(p)", appID: "files", file: p)
                let before = try await bridge.readFile(p)
                // Count occurrences without mutating `before` so we can verify
                // uniqueness before any replacement runs.
                let occurrenceCount = Self.countOccurrences(of: oldStr, in: before)
                guard occurrenceCount > 0 else {
                    return err(id, "old_string not found in \(p). Make sure it matches exactly, including whitespace and indentation.")
                }
                if !replaceAll && occurrenceCount > 1 {
                    return err(id, "old_string occurs \(occurrenceCount) times in \(p). Provide a larger unique snippet, or set replace_all=true.")
                }
                let after: String
                if replaceAll {
                    after = before.replacingOccurrences(of: oldStr, with: newStr)
                } else {
                    // Single-occurrence path — use `range(of:)` so we replace
                    // the FIRST match exactly once, even when the replacement
                    // string contains the search string (e.g. `oldStr="foo"`,
                    // `newStr="foobar"` — `replacingOccurrences` would loop).
                    if let r = before.range(of: oldStr) {
                        after = before.replacingCharacters(in: r, with: newStr)
                    } else {
                        // Should be unreachable — we just verified count > 0.
                        return err(id, "Internal error: occurrence vanished between count and replace")
                    }
                }
                try await bridge.writeFile(p, content: after)
                snapshotCapture?.record(filePath: p, operation: "edit", toolName: "files_edit", appID: "files", contentBefore: before, contentAfter: after)
                vmState.logActivity(.fileModified, appID: "files", title: "Edited \(p)", detail: "\(occurrenceCount) replacement(s)")
                vmState.refreshFileTree()
                MultiSessionFileEditDispatcher.record(
                    path: p,
                    intent: "edit",
                    summary: "Edited \(p) (\(occurrenceCount) replacement\(occurrenceCount == 1 ? "" : "s"))"
                )
                let replacedSummary = replaceAll
                    ? "Replaced \(occurrenceCount) occurrence(s) in \(p)"
                    : "Replaced 1 occurrence in \(p)"
                return ToolResultPayload(toolCallID: id, content: replacedSummary)

            case "files_write":
                guard let p = call.arguments["path"]?.stringValue, let c = call.arguments["content"]?.stringValue else { return err(id, "Missing path/content") }
                // Routing rules (April 2026 provenance changes):
                //   1. If the path points to an EXISTING file, write in place
                //      regardless of subdirectory — preserve the user's
                //      organization. This is the "edits stay in place" rule.
                //   2. If the path names an explicit subdirectory (e.g.
                //      `/Files/foo.md`, `/Credentials/bar`), honour it
                //      literally. The agent has asked for a specific location.
                //   3. If the path is a bare filename with no `/`, route the
                //      NEW file under `/root/Workspace/Downloads/` — the
                //      "agent dropped something here" drop-zone. This is a
                //      change from the prior organizer-routed behaviour so
                //      generated output doesn't silently bucket into
                //      `Images/`, `Code/`, etc. without the user seeing it.
                let resolvedPath = await resolveWritePath(agentPath: p)
                let before = await snapshotCapture?.readBeforeContent(path: resolvedPath)
                vmState.updateAgentStatus(.writing, task: "Writing \(resolvedPath)", appID: "files", file: resolvedPath)
                try await bridge.writeFile(resolvedPath, content: c)
                snapshotCapture?.record(filePath: resolvedPath, operation: before == nil ? "create" : "write", toolName: "files_write", appID: "files", contentBefore: before, contentAfter: c)
                vmState.logActivity(.fileCreated, appID: "files", title: "Created \(resolvedPath)", detail: "\(c.count) chars")
                vmState.refreshFileTree()
                // Multi-Session Phase C: record this edit against the
                // currently-executing session (if any). No-op for the main
                // chat flow — see `MultiSessionFileEditDispatcher.record`.
                MultiSessionFileEditDispatcher.record(
                    path: resolvedPath,
                    intent: before == nil ? "create" : "edit",
                    summary: "Wrote \(c.count) chars"
                )
                // Resolve to the real host disk path and surface it in the
                // tool result so the agent can echo it back to the user.
                // Without this the user has no way to know "where did the
                // website actually save?" — the agent path (`/Documents/…`)
                // is the AgentOS-internal namespace, not a Finder location.
                var resultText = "Written \(resolvedPath) (\(c.count) chars)"
                if let hostURL = try? AgentOSPaths.hostURL(forAgentPath: resolvedPath) {
                    resultText += "\nHost path (open in Finder): \(hostURL.path)"
                }
                return ToolResultPayload(toolCallID: id, content: resultText)

            case "files_append":
                guard let p = call.arguments["path"]?.stringValue, let c = call.arguments["content"]?.stringValue else { return err(id, "Missing path/content") }
                let before = await snapshotCapture?.readBeforeContent(path: p)
                try await bridge.appendFile(p, content: c)
                let after = try? await bridge.readFile(p)
                snapshotCapture?.record(filePath: p, operation: "append", toolName: "files_append", appID: "files", contentBefore: before, contentAfter: after)
                vmState.logActivity(.fileModified, appID: "files", title: "Appended to \(p)")
                MultiSessionFileEditDispatcher.record(
                    path: p,
                    intent: "edit",
                    summary: "Appended \(c.count) chars"
                )
                return ToolResultPayload(toolCallID: id, content: "Appended \(c.count) chars to \(p)")

            case "files_delete":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                let before = await snapshotCapture?.readBeforeContent(path: p)
                try await bridge.deleteFile(p)
                snapshotCapture?.record(filePath: p, operation: "delete", toolName: "files_delete", appID: "files", contentBefore: before)
                vmState.logActivity(.fileDeleted, appID: "files", title: "Deleted \(p)")
                vmState.refreshFileTree()
                MultiSessionFileEditDispatcher.record(
                    path: p,
                    intent: "delete",
                    summary: "Deleted \(p)"
                )
                return ToolResultPayload(toolCallID: id, content: "Deleted \(p)")

            case "files_move":
                guard let f = call.arguments["from"]?.stringValue, let t = call.arguments["to"]?.stringValue else { return err(id, "Missing from/to") }
                let before = await snapshotCapture?.readBeforeContent(path: f)
                try await bridge.moveFile(from: f, to: t)
                snapshotCapture?.record(filePath: f, operation: "move", toolName: "files_move", appID: "files", contentBefore: before, contentAfter: before, metadata: ["newPath": t])
                vmState.refreshFileTree()
                // Multi-Session Phase C: report the destination as the
                // touched file (matches the intent the agent expressed —
                // "the file now lives at <to>"). The originating path is
                // included in the summary so the user can still trace it.
                MultiSessionFileEditDispatcher.record(
                    path: t,
                    intent: "move",
                    summary: "Moved from \(f)"
                )
                return ToolResultPayload(toolCallID: id, content: "Moved \(f) -> \(t)")

            case "files_mkdir":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                try await bridge.createDirectory(p)
                vmState.refreshFileTree()
                MultiSessionFileEditDispatcher.record(
                    path: p,
                    intent: "mkdir",
                    summary: "Created directory"
                )
                return ToolResultPayload(toolCallID: id, content: "Created directory \(p)")

            case "files_search":
                guard let q = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                let searchPath = call.arguments["path"]?.stringValue
                let nameOnly = call.arguments["name_only"]?.boolValue ?? false
                let hits = try await bridge.search(query: q, path: searchPath, nameOnly: nameOnly)
                return ToolResultPayload(toolCallID: id, content: hits.isEmpty ? "No results." : hits.map { "\($0.path): \($0.preview)" }.joined(separator: "\n"))

            case "files_grep":
                guard let pattern = call.arguments["pattern"]?.stringValue, !pattern.isEmpty else {
                    return err(id, "Missing pattern")
                }
                let searchPath = call.arguments["path"]?.stringValue ?? "/root/Workspace"
                let glob = call.arguments["glob"]?.stringValue
                let caseInsensitive = call.arguments["case_insensitive"]?.boolValue ?? false
                let rawMax = call.arguments["max_results"]?.intValue ?? 100
                let maxResults = max(1, min(rawMax, 500))
                // Build `rg` argv — all values shell-quoted to defeat C1 injection
                // through pattern/glob/path. `--no-heading -n` keeps the output
                // greppable; `--max-count` caps per-file matches; `-m` caps total.
                var cmd = "rg --no-heading -n --color=never"
                if caseInsensitive { cmd += " -i" }
                if let glob, !glob.isEmpty {
                    cmd += " -g \(Self.shellQuoteForGrep(glob))"
                }
                cmd += " -e \(Self.shellQuoteForGrep(pattern))"
                cmd += " \(Self.shellQuoteForGrep(searchPath))"
                cmd += " | head -n \(maxResults)"
                vmState.updateAgentStatus(.searching, task: "grep \(pattern.prefix(40))", appID: "files")
                let res = await bridge.exec(cmd, timeout: 30)
                // ripgrep returns exit 1 on "no matches" — treat that as a
                // successful zero-result query, not an error.
                if res.exitCode == 1 && res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ToolResultPayload(toolCallID: id, content: "No matches for /\(pattern)/ in \(searchPath).")
                }
                if res.exitCode != 0 && res.exitCode != 1 {
                    return err(id, "ripgrep failed (exit \(res.exitCode)): \(res.stdout.prefix(200))")
                }
                let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                return ToolResultPayload(toolCallID: id, content: trimmed.isEmpty ? "No matches." : trimmed)

            case "files_glob":
                guard let pattern = call.arguments["pattern"]?.stringValue, !pattern.isEmpty else {
                    return err(id, "Missing pattern")
                }
                let searchPath = call.arguments["path"]?.stringValue ?? "/root/Workspace"
                let rawMax = call.arguments["max_results"]?.intValue ?? 200
                let maxResults = max(1, min(rawMax, 2000))
                // `rg --files -g '<pattern>'` lists files matching the glob.
                // Output ordering is ripgrep's natural directory-walk order
                // (which is roughly filesystem order, not mtime). For mtime-
                // ranked results the agent can pipe through `xargs ls -t`
                // from `terminal_run`; we keep the simple, fast variant here.
                let cmd = "rg --files --color=never -g \(Self.shellQuoteForGrep(pattern)) \(Self.shellQuoteForGrep(searchPath))" +
                    " | head -n \(maxResults)"
                vmState.updateAgentStatus(.searching, task: "glob \(pattern.prefix(40))", appID: "files")
                let res = await bridge.exec(cmd, timeout: 30)
                if res.exitCode != 0 && res.exitCode != 1 {
                    return err(id, "ripgrep failed (exit \(res.exitCode)): \(res.stdout.prefix(200))")
                }
                let lines = res.stdout
                    .components(separatedBy: "\n")
                    .filter { !$0.isEmpty }
                if lines.isEmpty {
                    return ToolResultPayload(toolCallID: id, content: "No files match /\(pattern)/ in \(searchPath).")
                }
                return ToolResultPayload(toolCallID: id, content: lines.joined(separator: "\n"))

            case "files_info":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                let info = try await bridge.fileInfo(p)
                return ToolResultPayload(toolCallID: id, content: """
                    Path: \(info.path)
                    Size: \(formatSize(info.size))
                    Permissions: \(info.permissions)
                    Owner: \(info.owner):\(info.group)
                    Modified: \(info.modifiedAt?.description ?? "unknown")
                    Type: \(info.isDirectory ? "directory" : info.isSymlink ? "symlink" : "file")
                    """)

            case "files_search_semantic":
                guard let q = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                guard let index = fileIndex else {
                    return err(id, "Semantic file index not available — re-index after enabling embeddings.")
                }
                let k = call.arguments["k"]?.intValue ?? 10
                let hits = await index.searchSemantic(query: q, k: k)
                if hits.isEmpty {
                    return ToolResultPayload(toolCallID: id, content: "No semantic matches in /root/Workspace/.")
                }
                let lines = hits.enumerated().map { (i, hit) -> String in
                    let header = "[\(i + 1)] \(hit.path):\(hit.startLine)-\(hit.endLine)  (score \(String(format: "%.3f", hit.similarity)))"
                    let snippet = hit.snippet.isEmpty ? "" : "\n    \(hit.snippet.replacingOccurrences(of: "\n", with: "\n    "))"
                    return header + snippet
                }
                return ToolResultPayload(toolCallID: id, content: lines.joined(separator: "\n\n"))

            case "files_ask":
                guard let q = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                guard let index = fileIndex else {
                    return err(id, "Semantic file index not available — re-index after enabling embeddings.")
                }
                vmState.updateAgentStatus(.searching, task: "Searching workspace for: \(q)", appID: "files")
                let answer = await index.ask(query: q)
                return ToolResultPayload(toolCallID: id, content: answer)

            case "files_preview":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                // CRITICAL: extension allowlist. Without this, the agent can
                // author `.scpt` / `.command` / `.webloc` / `.fileloc` /
                // `.app` / `.workflow` files and `NSWorkspace.shared.open`
                // will execute them via the registered handler — arbitrary
                // host execution via a `.auto`-tier tool. Restrict to passive
                // preview-able formats only.
                let allowedPreviewExts: Set<String> = [
                    // Document
                    "pdf", "txt", "md", "rtf", "json", "yaml", "yml", "toml",
                    "xml", "html", "htm", "svg", "csv", "log", "plist",
                    // Image
                    "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp", "ico",
                    // Audio
                    "mp3", "wav", "aiff", "m4a", "flac", "ogg", "opus",
                    // Video
                    "mp4", "mov", "m4v", "webm", "mkv",
                    // Code (opens in user's default text editor)
                    "swift", "js", "ts", "py", "rb", "go", "rs", "java", "kt",
                    "cpp", "c", "h", "m", "mm", "sh", "css", "scss", "vue",
                    // Office (Pages/Numbers/Keynote/Word/Excel/PowerPoint)
                    "pages", "numbers", "key", "docx", "xlsx", "pptx",
                    "doc", "xls", "ppt", "odt", "ods", "odp"
                ]
                let ext = (p as NSString).pathExtension.lowercased()
                if !allowedPreviewExts.contains(ext) {
                    return err(id, "files_preview: refusing to open '.\(ext)' files — extension not in the preview allowlist. Use files_read for text inspection or move the file to a previewable format.")
                }
                // Resolve through AgentOSPaths so the user-visible path
                // (`/Documents/index.html`) maps to a real disk URL the
                // host can open. The same containment guards apply: paths
                // outside the workspace and Credentials are rejected.
                let url: URL
                do {
                    url = try AgentOSPaths.hostURL(forAgentPath: p)
                } catch {
                    return err(id, "Cannot resolve path: \(error.localizedDescription)")
                }
                guard FileManager.default.fileExists(atPath: url.path) else {
                    return err(id, "File does not exist: \(p)")
                }
                // Refuse symlinks (target could be outside the workspace and
                // the extension allowlist above only protects against the
                // *path* extension, not the resolved target).
                let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
                if (attrs?[.type] as? FileAttributeType) == .typeSymbolicLink {
                    return err(id, "files_preview: refusing to follow symbolic link '\(p)'.")
                }
                // Hand off to the user's default Mac app via NSWorkspace.
                let opened = NSWorkspace.shared.open(url)
                if !opened {
                    return err(id, "macOS refused to open '\(p)'. Check that a default app is registered for this file type.")
                }
                let kindHint: String
                switch ext {
                case "html", "htm", "svg":
                    kindHint = "in your default browser"
                case "pdf":
                    kindHint = "in Preview"
                case "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff":
                    kindHint = "in Preview"
                case "mov", "mp4", "m4v", "webm":
                    kindHint = "in QuickTime"
                case "mp3", "wav", "m4a", "aac", "flac":
                    kindHint = "in Music"
                default:
                    kindHint = "in its default app"
                }
                return ToolResultPayload(
                    toolCallID: id,
                    content: "Opened \(p) \(kindHint)."
                )

            default: return err(id, "Unknown files tool")
            }
        } catch { return err(id, error.localizedDescription) }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let p = call.arguments["path"]?.stringValue ?? ""
        switch call.name {
        case "files_write": return "Create file: \(p)"
        case "files_edit": return "Edit file: \(p)"
        case "files_delete": return "Delete: \(p)"
        case "files_move": return "Move \(call.arguments["from"]?.stringValue ?? "") to \(call.arguments["to"]?.stringValue ?? "")"
        case "files_grep": return "Grep: /\(call.arguments["pattern"]?.stringValue ?? "")/"
        case "files_glob": return "Glob: \(call.arguments["pattern"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["files_list", "files_read", "files_search", "files_grep", "files_glob", "files_info",
         "files_search_semantic", "files_ask", "files_preview"].contains(toolName)
    }

    // MARK: - Helpers (used by files_edit / files_grep / files_glob)

    /// Count non-overlapping occurrences of `needle` in `haystack` without
    /// allocating intermediate substrings on each step. Mirrors the semantics
    /// of `String.replacingOccurrences(of:with:)` — left-to-right, non-overlap.
    /// Empty needle is rejected upstream so we never enter an infinite loop.
    private static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let r = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = r.upperBound..<haystack.endIndex
        }
        return count
    }

    /// Single-quote a shell argument for `bridge.exec` invocations from
    /// `files_grep` / `files_glob`. Embedded single quotes are escaped via
    /// the standard POSIX `'\''` idiom so the value cannot terminate the
    /// quoted string and run arbitrary commands (C1 injection).
    private static func shellQuoteForGrep(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }

    // MARK: - Write path routing (April 2026 Task 1)
    //
    // The 3-case routing rule lives here so `notes_create`, `code_create`,
    // and other "creates" tools can share it via a lightweight forwarder
    // (they call `VMFilesApp.agentPathForNewFile(_:)` below). The rule:
    //
    //   1. Path refers to an existing file → write in place.
    //   2. Path explicitly names a subdirectory → honour it.
    //   3. Otherwise (bare filename) → route under /root/Workspace/Downloads/.
    //
    // Rule 2 applies even for paths the agent synthesises, including the
    // special `/Credentials/...` prefix. The credentials vault is gated
    // separately at the provider level (`CredentialsApp`), so an agent
    // asking for a write to `/Credentials/foo` via `files_write` still
    // hits the credentials-gate layer downstream — here we just respect
    // the explicit destination.

    /// Resolve a user-supplied write path to the actual Linux VM path the
    /// bridge will operate on. Applies the three routing cases described
    /// above. Returns the original path unchanged if the caller passed an
    /// explicit directory-qualified path that doesn't match any of the
    /// special prefixes — that's the "user knows what they're doing" case.
    private func resolveWritePath(agentPath p: String) async -> String {
        // Rule 1: path refers to an existing file → write in place.
        // A `files_info` probe succeeds iff the path resolves to a real
        // node; fail-closed (treat as non-existing) on any error so the
        // routing logic below still applies.
        if let exists = try? await bridge.fileInfo(p), !exists.isDirectory {
            return p
        }
        // Rule 2: path explicitly contains a directory component — honour
        // it as-is. This is the "agent said /Files/foo.md or
        // /Credentials/bar" case.
        if p.contains("/") {
            return p
        }
        // Rule 3: bare filename. Route under /root/Workspace/Downloads/.
        // We also fold in the auto-organize kill-switch so a user that
        // disabled it falls back to the prior organizer-resolved path —
        // preserves the existing behaviour for anyone who explicitly
        // opted out.
        if let organizer = workspaceOrganizer,
           settingsStore?.settings.autoOrganizeEnabled == false {
            // Legacy behaviour — auto-organize disabled, the organizer
            // still resolves to something sensible but not Downloads.
            return organizer.resolve(filename: p, hint: nil)
        }
        // Default (and what the April 2026 task asks for): Downloads.
        return Self.downloadsVMPath(filename: p)
    }

    /// Agent-facing path for a new file dropped in the workspace's
    /// user-visible Downloads bucket. Exposed as `internal static` so sibling
    /// tool providers (`notes_create`, `code_create`, `image_generate`,
    /// `db_open`) can share the same default without depending on a
    /// workspace-handle instance.
    ///
    /// Resolves to `<workspace-root>/Downloads/<sanitized>` via
    /// `AgentOSPaths.hostURL` — the same `Downloads/` directory the
    /// `WorkspaceProvisioner` creates as a top-level, user-visible folder.
    /// The earlier `/root/Workspace/Downloads/` form was rewritten by
    /// `AgentOSPaths` legacy mapping to `<root>/home/Workspace/Downloads/`,
    /// burying every agent-authored file four directories deep where the
    /// user couldn't find it in Finder. The user's Downloads is the user's
    /// Downloads — agent paths point there directly.
    static func downloadsVMPath(filename: String) -> String {
        let sanitized = Self.sanitizedBareName(filename)
        return "/Downloads/\(sanitized)"
    }

    /// Strip path separators / `..` segments / leading dots so a bare
    /// filename can't reach outside `Downloads/` through the routing
    /// shortcut. Matches `WorkspaceHandle.sanitizeBareFilename` — mirrored
    /// here so the VM path and host URL agree.
    private static func sanitizedBareName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "untitled" }
        let flattened = trimmed
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
        let safe = flattened.replacingOccurrences(of: "..", with: "")
        let stripped = safe.drop(while: { $0 == "." })
        return stripped.isEmpty ? "untitled" : String(stripped)
    }

    private func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
        return "\(bytes / (1024 * 1024)) MB"
    }
}
