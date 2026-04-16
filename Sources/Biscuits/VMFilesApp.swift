import Foundation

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
        ["files_list", "files_read", "files_write", "files_append", "files_delete",
         "files_move", "files_mkdir", "files_search", "files_info",
         "files_search_semantic", "files_ask"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "files_list", description: "List files and folders at a Linux path. Default: /root",
                schema: h.schema(properties: ["path": h.stringProp("Absolute Linux path, e.g. /root, /home, /etc")]), format: format),
            h.tool(name: "files_read", description: "Read a file from the Linux filesystem",
                schema: h.schema(properties: ["path": h.stringProp("Absolute or relative path (relative paths resolve from /root)")], required: ["path"]), format: format),
            h.tool(name: "files_write", description: "Create or overwrite a file on the Linux filesystem. Bare filenames (e.g. 'report.md') auto-route into the right /root/Workspace/<Bucket>/ folder; pass an absolute path to write somewhere specific.",
                schema: h.schema(properties: ["path": h.stringProp("File path. Bare filename auto-organizes; absolute path is honored as-is."),
                    "content": h.stringProp("File content")], required: ["path", "content"]), format: format),
            h.tool(name: "files_append", description: "Append text to a file",
                schema: h.schema(properties: ["path": h.stringProp("File path"),
                    "content": h.stringProp("Text to append")], required: ["path", "content"]), format: format),
            h.tool(name: "files_delete", description: "Delete a file or directory",
                schema: h.schema(properties: ["path": h.stringProp("Path to delete")], required: ["path"]), format: format),
            h.tool(name: "files_move", description: "Move or rename a file",
                schema: h.schema(properties: ["from": h.stringProp("Current path"), "to": h.stringProp("New path")], required: ["from", "to"]), format: format),
            h.tool(name: "files_mkdir", description: "Create a directory (with parents)",
                schema: h.schema(properties: ["path": h.stringProp("Directory path")], required: ["path"]), format: format),
            h.tool(name: "files_search", description: "Search files by name or content in the Linux filesystem",
                schema: h.schema(properties: ["query": h.stringProp("Search term"),
                    "path": h.stringProp("Directory to search in (default: /root)"),
                    "name_only": h.boolProp("Only match filenames, not content")], required: ["query"]), format: format),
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
                return ToolResultPayload(toolCallID: id, content: content)

            case "files_write":
                guard let p = call.arguments["path"]?.stringValue, let c = call.arguments["content"]?.stringValue else { return err(id, "Missing path/content") }
                // Bare filenames (no path separator at all) auto-route through
                // the workspace organizer so the file lands under
                // `/root/Workspace/<Bucket>/`. Anything qualified — absolute
                // path or relative path with directories — is written as-is.
                let resolvedPath: String = {
                    guard !p.contains("/"),
                          let organizer = workspaceOrganizer,
                          settingsStore?.settings.autoOrganizeEnabled ?? true
                    else { return p }
                    return organizer.resolve(filename: p, hint: nil)
                }()
                let before = await snapshotCapture?.readBeforeContent(path: resolvedPath)
                vmState.updateAgentStatus(.writing, task: "Writing \(resolvedPath)", appID: "files", file: resolvedPath)
                try await bridge.writeFile(resolvedPath, content: c)
                snapshotCapture?.record(filePath: resolvedPath, operation: before == nil ? "create" : "write", toolName: "files_write", appID: "files", contentBefore: before, contentAfter: c)
                vmState.logActivity(.fileCreated, appID: "files", title: "Created \(resolvedPath)", detail: "\(c.count) chars")
                vmState.refreshFileTree()
                return ToolResultPayload(toolCallID: id, content: "Written \(resolvedPath) (\(c.count) chars)")

            case "files_append":
                guard let p = call.arguments["path"]?.stringValue, let c = call.arguments["content"]?.stringValue else { return err(id, "Missing path/content") }
                let before = await snapshotCapture?.readBeforeContent(path: p)
                try await bridge.appendFile(p, content: c)
                let after = try? await bridge.readFile(p)
                snapshotCapture?.record(filePath: p, operation: "append", toolName: "files_append", appID: "files", contentBefore: before, contentAfter: after)
                vmState.logActivity(.fileModified, appID: "files", title: "Appended to \(p)")
                return ToolResultPayload(toolCallID: id, content: "Appended \(c.count) chars to \(p)")

            case "files_delete":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                let before = await snapshotCapture?.readBeforeContent(path: p)
                try await bridge.deleteFile(p)
                snapshotCapture?.record(filePath: p, operation: "delete", toolName: "files_delete", appID: "files", contentBefore: before)
                vmState.logActivity(.fileDeleted, appID: "files", title: "Deleted \(p)")
                vmState.refreshFileTree()
                return ToolResultPayload(toolCallID: id, content: "Deleted \(p)")

            case "files_move":
                guard let f = call.arguments["from"]?.stringValue, let t = call.arguments["to"]?.stringValue else { return err(id, "Missing from/to") }
                let before = await snapshotCapture?.readBeforeContent(path: f)
                try await bridge.moveFile(from: f, to: t)
                snapshotCapture?.record(filePath: f, operation: "move", toolName: "files_move", appID: "files", contentBefore: before, contentAfter: before, metadata: ["newPath": t])
                vmState.refreshFileTree()
                return ToolResultPayload(toolCallID: id, content: "Moved \(f) -> \(t)")

            case "files_mkdir":
                guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                try await bridge.createDirectory(p)
                vmState.refreshFileTree()
                return ToolResultPayload(toolCallID: id, content: "Created directory \(p)")

            case "files_search":
                guard let q = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                let searchPath = call.arguments["path"]?.stringValue
                let nameOnly = call.arguments["name_only"]?.boolValue ?? false
                let hits = try await bridge.search(query: q, path: searchPath, nameOnly: nameOnly)
                return ToolResultPayload(toolCallID: id, content: hits.isEmpty ? "No results." : hits.map { "\($0.path): \($0.preview)" }.joined(separator: "\n"))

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

            default: return err(id, "Unknown files tool")
            }
        } catch { return err(id, error.localizedDescription) }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let p = call.arguments["path"]?.stringValue ?? ""
        switch call.name {
        case "files_write": return "Create file: \(p)"
        case "files_delete": return "Delete: \(p)"
        case "files_move": return "Move \(call.arguments["from"]?.stringValue ?? "") to \(call.arguments["to"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["files_list", "files_read", "files_search", "files_info",
         "files_search_semantic", "files_ask"].contains(toolName)
    }

    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }

    private func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return "\(bytes / 1024) KB" }
        return "\(bytes / (1024 * 1024)) MB"
    }
}
