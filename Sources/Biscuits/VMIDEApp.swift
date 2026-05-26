import Foundation
import Combine

/// Full IDE — VS Code-like code editor for the virtual computer.
/// GUI: multi-tab editor with sidebar, panels, and status bar.
/// Agent: 38+ MCP tools for complete IDE control, plus backward-compatible code_* aliases.
/// Replaces the basic VMCodeEditorApp with a comprehensive development environment.
@MainActor
final class VMIDEApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "code") ?? VMAppDescriptor(
        id: "code", name: "Code", systemImage: "chevron.left.forwardslash.chevron.right",
        colorHex: "#818CF8", category: .development,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState
    let bridge: LinuxBridge

    // Subsystems
    let editor = IDEEditorState()
    let workspace: IDEWorkspace
    let search: IDESearchEngine
    let git: IDEGitIntegration
    let diagnostics = IDEDiagnosticsEngine()
    let commandPalette = IDECommandPalette()

    var snapshotCapture: EditSnapshotCapture?
    /// Symbol-level codebase index. Optional so VMIDEApp can be constructed
    /// before the agent memory subsystem is wired (the workspace bootstrap
    /// runs before the intelligence bootstrap). Set by `IntelligenceBootstrap`
    /// once `MemoryVectorStore` is available.
    var codebaseIndexer: CodebaseIndexer?
    /// Host-side language server client. Optional so VMIDEApp can be
    /// constructed before the LSP subsystem is wired. Set by the workspace
    /// bootstrap once `IDELanguageServer` has been built. When present,
    /// `ide_open` / `ide_save` calls notify the LSP so it can produce
    /// diagnostics, and `ide_close` tells it to release the document.
    var languageServer: IDELanguageServer?

    @Published var sidebarMode: IDESidebarMode = .explorer
    @Published var panelMode: IDEPanelMode = .problems
    @Published var panelOutput: [String] = []

    private var editorSubscription: AnyCancellable?

    enum IDESidebarMode: String { case explorer, search, git, debug, extensions }
    enum IDEPanelMode: String { case problems, output, terminal }

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
        self.workspace = IDEWorkspace(bridge: bridge)
        self.search = IDESearchEngine(bridge: bridge)
        self.git = IDEGitIntegration(bridge: bridge)

        // CRITICAL: point the git integration at the user's workspace root.
        // Without this, `IDEGitIntegration.workDir` keeps its default (`/root`)
        // and every `ide_git_*` tool runs against `/root` regardless of which
        // workspace the user has open — commits / branches / pushes land in
        // a path the user can't see.
        let workspaceRootAgentPath = AgentOSPaths.agentPath(forHostURL: AgentOSPaths.root)
        if !workspaceRootAgentPath.isEmpty {
            self.git.setWorkDir(workspaceRootAgentPath)
        }

        // Forward editor mutations so SwiftUI views observing VMIDEApp repaint
        // when tabs change, content is edited, or the active tab switches.
        editorSubscription = editor.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
    }

    // MARK: - Readable State (VS Code-like text view)

    func readableState() -> String {
        renderFullView()
    }

    private func renderFullView() -> String {
        var parts: [String] = []
        let wsName = workspace.rootPath ?? "no workspace"
        let branch = git.currentBranch
        parts.append("=== BISCUITS IDE === workspace: \(wsName) [branch: \(branch)] ===")
        parts.append("")
        parts.append(renderSidebar())
        parts.append("")
        parts.append(renderTabs())
        parts.append("")
        parts.append(renderEditor())
        parts.append("")
        parts.append(renderPanel())
        parts.append("")
        parts.append(renderStatusBar())
        return parts.joined(separator: "\n")
    }

    private func renderSidebar() -> String {
        guard let tree = vmState.fileTree, let children = tree.children, !children.isEmpty else {
            return "SIDEBAR (Explorer): (empty workspace)"
        }
        var lines = ["SIDEBAR (Explorer):"]
        renderFileTree(children, indent: 1, into: &lines, maxDepth: 3)
        return lines.joined(separator: "\n")
    }

    private func renderFileTree(_ nodes: [VMFileNode], indent: Int, into lines: inout [String], maxDepth: Int) {
        guard indent <= maxDepth else { return }
        for node in nodes.prefix(25) {
            let prefix = String(repeating: "  ", count: indent)
            let dirtyMarker = editor.tabs.contains(where: { $0.path == node.path && $0.isDirty }) ? "  modified" : ""
            let sizeStr = node.fileSize.map { formatSize($0) } ?? ""
            if node.isDirectory {
                lines.append("\(prefix)\(node.name)/")
                if let children = node.children { renderFileTree(children, indent: indent + 1, into: &lines, maxDepth: maxDepth) }
            } else {
                lines.append("\(prefix)\(node.name)\(sizeStr.isEmpty ? "" : "     \(sizeStr)")\(dirtyMarker)")
            }
        }
    }

    private func renderTabs() -> String {
        if editor.tabs.isEmpty { return "TABS: (no files open)" }
        let tabLabels = editor.tabs.enumerated().map { i, tab in
            let dirty = tab.isDirty ? " *" : ""
            let active = i == editor.activeTabIndex
            return active ? "[\(tab.fileName)\(dirty)]" : " \(tab.fileName)\(dirty) "
        }
        return "TABS: \(tabLabels.joined(separator: " "))\n      \(String(repeating: " ", count: 0))^active"
    }

    private func renderEditor() -> String {
        guard let tab = editor.activeTab else { return "EDITOR: (no file open)" }
        let lang = tab.language ?? "text"
        let status = tab.isDirty ? "MODIFIED" : "saved"
        var lines = ["EDITOR: \(tab.fileName) (\(lang)) -- \(tab.lineCount) lines -- \(status)"]
        let contentLines = tab.lines
        let start = max(tab.cursorLine - 6, 0)
        let end = min(tab.cursorLine + 5, contentLines.count)
        for i in start..<end {
            let num = i + 1
            let marker = num == tab.cursorLine ? " > " : "   "
            lines.append(String(format: "%@%4d  %@", marker, num, contentLines[i]))
        }
        return lines.joined(separator: "\n")
    }

    private func renderPanel() -> String {
        switch panelMode {
        case .problems:
            let errs = diagnostics.diagnostics.filter { $0.severity == .error }.count
            let warns = diagnostics.diagnostics.filter { $0.severity == .warning }.count
            var lines = ["PANEL (Problems): \(errs) errors, \(warns) warnings"]
            for d in diagnostics.diagnostics.prefix(10) {
                lines.append("  \(d.path):\(d.line) \(d.severity.rawValue): \(d.message)")
            }
            return lines.joined(separator: "\n")
        case .output:
            var lines = ["PANEL (Output):"]
            lines.append(contentsOf: panelOutput.suffix(10))
            return lines.joined(separator: "\n")
        case .terminal:
            return "PANEL (Terminal): use terminal_* tools for terminal access"
        }
    }

    private func renderStatusBar() -> String {
        let tab = editor.activeTab
        let lang = tab?.language ?? "plaintext"
        let encoding = "UTF-8"
        let lineEnding = "LF"
        let pos = tab.map { "Ln \($0.cursorLine), Col \($0.cursorCol)" } ?? "Ln 1, Col 1"
        let branch = git.currentBranch
        let errs = diagnostics.diagnostics.filter { $0.severity == .error }.count
        let warns = diagnostics.diagnostics.filter { $0.severity == .warning }.count
        return "STATUS: \(lang) | \(encoding) | \(lineEnding) | \(pos) | \(branch) | \(errs)E \(warns)W"
    }

    private func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1_048_576 { return String(format: "%.1f KB", Double(bytes) / 1024) }
        return String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        // IDE tools
        let ideTools = [
            "ide_status",
            // Workspace
            "ide_workspace_open", "ide_workspace_info", "ide_workspace_settings",
            // Editor
            "ide_open", "ide_close", "ide_tabs", "ide_focus_tab", "ide_view",
            "ide_edit", "ide_multi_edit", "ide_write", "ide_insert", "ide_delete_lines",
            "ide_save", "ide_save_all", "ide_undo", "ide_goto", "ide_symbols",
            "ide_create", "ide_diff",
            // Search
            "ide_search", "ide_search_replace", "ide_search_symbol",
            // Codebase index (symbol-level RAG)
            "code_find_symbol", "code_search_semantic", "code_find_references", "code_call_graph",
            // Git
            "ide_git_status", "ide_git_diff", "ide_git_commit", "ide_git_log",
            "ide_git_branch", "ide_git_stash", "ide_git_blame",
            "ide_git_remote", "ide_git_push", "ide_git_pull", "ide_git_tag",
            "ide_git_cherry_pick", "ide_git_pr_create",
            // Diagnostics
            "ide_diagnostics", "ide_lint", "ide_diagnostic_add", "ide_diagnostic_clear",
            "ide_lsp_definition",
            // Commands
            "ide_command", "ide_command_list", "ide_snippet",
        ]
        // Backward-compatible aliases
        let legacyTools = ["code_create", "code_open", "code_view", "code_write", "code_edit", "code_insert", "code_save"]
        return ideTools + legacyTools
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            // === IDE Status ===
            h.tool(name: "ide_status", description: "Get the full IDE view as text (VS Code-like layout). Optionally request a specific section.",
                schema: h.schema(properties: [
                    "section": h.stringProp("Section to view: all, editor, sidebar, panel, statusbar (default: all)")
                ]), format: format),

            // === Workspace ===
            h.tool(name: "ide_workspace_open", description: "Open a folder as the project workspace root",
                schema: h.schema(properties: ["path": h.stringProp("Folder path to open as workspace")], required: ["path"]), format: format),
            h.tool(name: "ide_workspace_info", description: "Get workspace metadata: root path, settings, recent files, file count",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "ide_workspace_settings", description: "View or update workspace settings (indent, encoding, etc.)",
                schema: h.schema(properties: [
                    "indent_size": h.intProp("Spaces per indent (2 or 4)"),
                    "use_tabs": h.boolProp("Use tabs instead of spaces"),
                    "encoding": h.stringProp("File encoding (default: utf-8)"),
                    "exclude_patterns": h.stringProp("Comma-separated glob patterns to exclude"),
                ]), format: format),

            // === Editor ===
            h.tool(name: "ide_open", description: "Open a file in an editor tab. Creates the tab if not already open.",
                schema: h.schema(properties: ["path": h.stringProp("File path to open")], required: ["path"]), format: format),
            h.tool(name: "ide_close", description: "Close an editor tab. Use force=true to discard unsaved changes.",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path to close (default: active tab)"),
                    "force": h.boolProp("Force close without saving"),
                ]), format: format),
            h.tool(name: "ide_tabs", description: "List all open editor tabs with their state (dirty, language, cursor)",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "ide_focus_tab", description: "Switch to a specific editor tab",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path of the tab"),
                    "index": h.intProp("Tab index (0-based)"),
                ]), format: format),
            h.tool(name: "ide_view", description: "View file content with line numbers and cursor marker. Uses active tab if no path given.",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path (uses active tab if omitted)"),
                    "start_line": h.intProp("Start line (1-indexed)"),
                    "end_line": h.intProp("End line"),
                ]), format: format),
            h.tool(name: "ide_edit", description: "Find and replace exact text in the active file. The old text must appear exactly once.",
                schema: h.schema(properties: [
                    "old_text": h.stringProp("Exact text to find"),
                    "new_text": h.stringProp("Replacement text"),
                ], required: ["old_text", "new_text"]), format: format),
            h.tool(name: "ide_multi_edit", description: "Apply multiple find-and-replace operations atomically in the active file",
                schema: h.schema(properties: [
                    "edits": h.stringProp("JSON array of {old_text, new_text} pairs"),
                ], required: ["edits"]), format: format),
            h.tool(name: "ide_write", description: "Overwrite the entire content of the active file",
                schema: h.schema(properties: ["content": h.stringProp("New file content")], required: ["content"]), format: format),
            h.tool(name: "ide_insert", description: "Insert text at a specific line number in the active file",
                schema: h.schema(properties: [
                    "line": h.intProp("Line number to insert before"),
                    "text": h.stringProp("Text to insert"),
                ], required: ["line", "text"]), format: format),
            h.tool(name: "ide_delete_lines", description: "Delete a range of lines from the active file",
                schema: h.schema(properties: [
                    "start_line": h.intProp("First line to delete (1-indexed)"),
                    "end_line": h.intProp("Last line to delete (inclusive)"),
                ], required: ["start_line", "end_line"]), format: format),
            h.tool(name: "ide_save", description: "Save the active file (or a specific file) to disk",
                schema: h.schema(properties: ["path": h.stringProp("File path to save (default: active tab)")]), format: format),
            h.tool(name: "ide_save_all", description: "Save all files with unsaved changes",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "ide_undo", description: "Undo the last edit in the active file",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "ide_goto", description: "Move cursor to a line and column. Returns surrounding context.",
                schema: h.schema(properties: [
                    "line": h.intProp("Line number"),
                    "col": h.intProp("Column number (default: 1)"),
                ], required: ["line"]), format: format),
            h.tool(name: "ide_symbols", description: "List symbols (functions, classes, variables) in the active file or a specified file",
                schema: h.schema(properties: ["path": h.stringProp("File path (default: active tab)")]), format: format),
            h.tool(name: "ide_create", description: "Create a new file with content and open it in an editor tab",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path to create"),
                    "content": h.stringProp("Initial content"),
                ], required: ["path", "content"]), format: format),
            h.tool(name: "ide_diff", description: "Show unified diff between in-memory edits and the on-disk version",
                schema: h.schema(properties: ["path": h.stringProp("File path (default: active tab)")]), format: format),

            // === Search ===
            h.tool(name: "ide_search", description: "Search across all workspace files. Returns results grouped by file with line context.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search term or regex pattern"),
                    "regex": h.boolProp("Treat query as regex (default: false)"),
                    "case_sensitive": h.boolProp("Case sensitive search (default: false)"),
                    "include": h.stringProp("Glob pattern to include files"),
                    "exclude": h.stringProp("Glob pattern to exclude files"),
                    "max_results": h.intProp("Maximum results (default: 50)"),
                ], required: ["query"]), format: format),
            h.tool(name: "ide_search_replace", description: "Find and replace across multiple workspace files",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search term"),
                    "replacement": h.stringProp("Replacement text"),
                    "regex": h.boolProp("Treat query as regex"),
                    "case_sensitive": h.boolProp("Case sensitive"),
                    "include": h.stringProp("Glob include pattern"),
                    "exclude": h.stringProp("Glob exclude pattern"),
                    "dry_run": h.boolProp("Preview changes without applying (default: true)"),
                ], required: ["query", "replacement"]), format: format),
            h.tool(name: "ide_search_symbol", description: "Search for symbol definitions (functions, classes) across workspace",
                schema: h.schema(properties: [
                    "query": h.stringProp("Symbol name to find"),
                    "kind": h.stringProp("Symbol kind: function, class, struct, enum, protocol, variable"),
                ], required: ["query"]), format: format),

            // === Codebase Index (symbol-level RAG) ===
            h.tool(name: "code_find_symbol", description: "Fuzzy + exact symbol lookup over the indexed codebase. Returns matches grouped by exact / prefix / substring.",
                schema: h.schema(properties: [
                    "name": h.stringProp("Symbol name (exact, prefix, or substring)"),
                    "limit": h.intProp("Max results (default 25)"),
                ], required: ["name"]), format: format),
            h.tool(name: "code_search_semantic", description: "Semantic vector search over the indexed codebase. Use natural language queries like 'where is user authentication handled'. Returns the top-k most relevant symbols.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Natural language query"),
                    "k": h.intProp("Number of results to return (default 10)"),
                ], required: ["query"]), format: format),
            h.tool(name: "code_find_references", description: "Find cross-file usage sites of a named symbol. Excludes the symbol's own declaration site.",
                schema: h.schema(properties: [
                    "symbol": h.stringProp("Symbol name to look up"),
                    "limit": h.intProp("Max references to return (default 100)"),
                ], required: ["symbol"]), format: format),
            h.tool(name: "code_call_graph", description: "Outgoing call graph for a function. Walks references whose target is itself an indexed symbol up to `depth` levels.",
                schema: h.schema(properties: [
                    "function": h.stringProp("Function name to start from"),
                    "depth": h.intProp("Traversal depth (default 2)"),
                ], required: ["function"]), format: format),

            // === Git ===
            h.tool(name: "ide_git_status", description: "Show modified, added, and deleted files since last commit",
                schema: h.schema(properties: [:]), format: format),
            h.tool(name: "ide_git_diff", description: "Show unified diff for a file or all changes",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path (default: all changed files)"),
                ]), format: format),
            h.tool(name: "ide_git_commit", description: "Create a commit snapshot with a message",
                schema: h.schema(properties: ["message": h.stringProp("Commit message")], required: ["message"]), format: format),
            h.tool(name: "ide_git_log", description: "Show commit history",
                schema: h.schema(properties: ["count": h.intProp("Number of commits to show (default: 10)")]), format: format),
            h.tool(name: "ide_git_branch", description: "List, create, or switch branches",
                schema: h.schema(properties: [
                    "action": h.stringProp("Action: list, create, switch"),
                    "name": h.stringProp("Branch name (required for create/switch)"),
                ], required: ["action"]), format: format),
            h.tool(name: "ide_git_stash", description: "Stash or restore uncommitted changes",
                schema: h.schema(properties: [
                    "action": h.stringProp("Action: push, pop, list"),
                ], required: ["action"]), format: format),
            h.tool(name: "ide_git_blame", description: "Show per-line attribution (which commit last changed each line)",
                schema: h.schema(properties: ["path": h.stringProp("File path")], required: ["path"]), format: format),
            h.tool(name: "ide_git_remote", description: "Manage git remotes: list, add",
                schema: h.schema(properties: [
                    "action": h.stringProp("Action: list, add"),
                    "name": h.stringProp("Remote name (for add)"),
                    "url": h.stringProp("Remote URL (for add)"),
                ], required: ["action"]), format: format),
            h.tool(name: "ide_git_push", description: "Push commits to a remote repository",
                schema: h.schema(properties: [
                    "remote": h.stringProp("Remote name (default: origin)"),
                    "branch": h.stringProp("Branch to push (default: current branch)"),
                    "set_upstream": h.boolProp("Set upstream tracking (-u flag)"),
                ]), format: format),
            h.tool(name: "ide_git_pull", description: "Pull changes from a remote repository",
                schema: h.schema(properties: [
                    "remote": h.stringProp("Remote name (default: origin)"),
                    "branch": h.stringProp("Branch to pull (default: current branch)"),
                ]), format: format),
            h.tool(name: "ide_git_tag", description: "List, create, or delete git tags",
                schema: h.schema(properties: [
                    "action": h.stringProp("Action: list, create, delete"),
                    "name": h.stringProp("Tag name (required for create/delete)"),
                    "message": h.stringProp("Tag message (for annotated tags)"),
                ], required: ["action"]), format: format),
            h.tool(name: "ide_git_cherry_pick", description: "Apply a commit from another branch to the current branch",
                schema: h.schema(properties: [
                    "commit": h.stringProp("Commit hash to cherry-pick"),
                ], required: ["commit"]), format: format),
            h.tool(name: "ide_git_pr_create", description: "Create a pull request (requires gh or glab CLI installed in the VM)",
                schema: h.schema(properties: [
                    "title": h.stringProp("PR title"),
                    "body": h.stringProp("PR description/body"),
                    "base": h.stringProp("Base branch (default: main/master)"),
                    "draft": h.boolProp("Create as draft PR"),
                ], required: ["title"]), format: format),

            // === Diagnostics ===
            h.tool(name: "ide_diagnostics", description: "List all diagnostics (errors, warnings). Optionally filter by file or severity.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Filter by file path"),
                    "severity": h.stringProp("Filter: error, warning, info, hint"),
                ]), format: format),
            h.tool(name: "ide_lsp_definition", description: "Find where the symbol at a given position is defined. Compiler-level resolution via the language server. Mirrors lsp_definition for the ide_* namespace.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative file path"),
                    "line": h.intProp("0-indexed line number"),
                    "character": h.intProp("0-indexed character offset (UTF-16 code units)"),
                ], required: ["path", "line", "character"]), format: format),
            h.tool(name: "ide_lint", description: "Run built-in linters on a file or all open files",
                schema: h.schema(properties: ["path": h.stringProp("File to lint (default: all open files)")]), format: format),
            h.tool(name: "ide_diagnostic_add", description: "Add a custom diagnostic entry",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path"), "line": h.intProp("Line number"),
                    "severity": h.stringProp("Severity: error, warning, info, hint"),
                    "message": h.stringProp("Diagnostic message"),
                    "source": h.stringProp("Source name (e.g. eslint, custom)"),
                ], required: ["path", "line", "severity", "message"]), format: format),
            h.tool(name: "ide_diagnostic_clear", description: "Clear diagnostics for a file or all files",
                schema: h.schema(properties: ["path": h.stringProp("File path (clears all if omitted)")]), format: format),

            // === Command Palette ===
            h.tool(name: "ide_command", description: "Execute a named workflow command. Returns structured instructions for the agent to follow.",
                schema: h.schema(properties: [
                    "name": h.stringProp("Command name: plan, review, tdd, refactor, docs, build-fix, security-audit, checkpoint"),
                    "args": h.stringProp("Optional JSON args for the command"),
                ], required: ["name"]), format: format),
            h.tool(name: "ide_command_list", description: "List all available IDE commands grouped by category",
                schema: h.schema(properties: [
                    "category": h.stringProp("Filter by category: planning, review, testing, refactoring, documentation, navigation"),
                ]), format: format),
            h.tool(name: "ide_snippet", description: "Insert a code snippet template by name",
                schema: h.schema(properties: [
                    "name": h.stringProp("Snippet: function, class, test, component, error-handler, module, interface"),
                    "language": h.stringProp("Target language (default: active file language)"),
                ], required: ["name"]), format: format),

            // === Legacy Aliases ===
            h.tool(name: "code_create", description: "Create a new code file (alias for ide_create)",
                schema: h.schema(properties: [
                    "path": h.stringProp("Path in code/, e.g. 'code/app/index.html'"),
                    "content": h.stringProp("File content"),
                ], required: ["path", "content"]), format: format),
            h.tool(name: "code_open", description: "Open an existing code file (alias for ide_open)",
                schema: h.schema(properties: ["path": h.stringProp("File path")], required: ["path"]), format: format),
            h.tool(name: "code_view", description: "View file content with line numbers (alias for ide_view)",
                schema: h.schema(properties: [
                    "path": h.stringProp("File path (uses open file if omitted)"),
                    "start_line": h.intProp("Start line"), "end_line": h.intProp("End line"),
                ]), format: format),
            h.tool(name: "code_write", description: "Overwrite file content (alias for ide_write)",
                schema: h.schema(properties: ["content": h.stringProp("New file content")], required: ["content"]), format: format),
            h.tool(name: "code_edit", description: "Replace exact text in the open file (alias for ide_edit)",
                schema: h.schema(properties: [
                    "old_text": h.stringProp("Exact text to find"),
                    "new_text": h.stringProp("Replacement"),
                ], required: ["old_text", "new_text"]), format: format),
            h.tool(name: "code_insert", description: "Insert text at a line (alias for ide_insert)",
                schema: h.schema(properties: [
                    "line": h.intProp("Line number"), "text": h.stringProp("Text to insert"),
                ], required: ["line", "text"]), format: format),
            h.tool(name: "code_save", description: "Save the open file (alias for ide_save)",
                schema: h.schema(properties: [:]), format: format),
        ]
    }

    // MARK: - Tool Execution

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            // Route legacy aliases
            let toolName = mapLegacyTool(call.name)

            switch toolName {
            // === IDE Status ===
            case "ide_status":
                let section = call.arguments["section"]?.stringValue ?? "all"
                return ok(id, renderSection(section))

            // === Workspace ===
            case "ide_workspace_open":
                guard let path = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                workspace.open(rootPath: path)
                codebaseIndexer?.openWorkspace(rootPath: path)
                vmState.updateAgentStatus(.working, task: "Opened workspace: \(path)", appID: "code")
                vmState.refreshFileTree()
                return ok(id, "Workspace opened: \(path)")

            case "ide_workspace_info":
                return ok(id, workspace.info())

            case "ide_workspace_settings":
                return ok(id, workspace.updateSettings(
                    indentSize: call.arguments["indent_size"]?.intValue,
                    useTabs: call.arguments["use_tabs"]?.boolValue,
                    encoding: call.arguments["encoding"]?.stringValue,
                    excludePatterns: call.arguments["exclude_patterns"]?.stringValue
                ))

            // === Editor ===
            case "ide_open", "ide_create":
                guard let rawPath = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                if toolName == "ide_create" {
                    guard let content = call.arguments["content"]?.stringValue else { return err(id, "Missing content") }
                    // Task 1 (April 2026): bare-filename creates route into
                    // `/root/Workspace/Downloads/`. Explicitly qualified
                    // paths (contain `/`) are honored as-is. Existing files
                    // keep their location — an `ide_create` against a name
                    // that already lives somewhere writes in place.
                    let existingInfo = try? await bridge.fileInfo(rawPath)
                    let path: String
                    if existingInfo != nil {
                        path = rawPath
                    } else if rawPath.contains("/") {
                        path = rawPath
                    } else {
                        path = VMFilesApp.downloadsVMPath(filename: rawPath)
                    }
                    vmState.updateAgentStatus(.writing, task: "Creating \(path)", appID: "code", file: path)
                    try await bridge.writeFile(path, content: content)
                    snapshotCapture?.record(filePath: path, operation: "create", toolName: toolName, appID: "code", contentAfter: content)
                    let tab = editor.openTab(path: path, content: content)
                    codebaseIndexer?.didSaveFile(path: path)
                    // Notify LSP (fire-and-forget). Silent if the LSP is
                    // disabled, the language is unknown, or the server binary
                    // isn't installed.
                    await lspDidOpen(path: path, content: content)
                    let name = URL(fileURLWithPath: path).lastPathComponent
                    vmState.openWindow(appID: "code", title: name)
                    vmState.logActivity(.fileCreated, appID: "code", title: "Created \(name)")
                    vmState.refreshFileTree()
                    return ok(id, "Created \(path) (\(tab.lineCount) lines) and opened in editor")
                } else {
                    let path = rawPath
                    let content = try await bridge.readFile(path)
                    let tab = editor.openTab(path: path, content: content)
                    vmState.openWindow(appID: "code", title: tab.fileName)
                    await lspDidOpen(path: path, content: content)
                    return ok(id, "Opened \(path) (\(tab.lineCount) lines, \(tab.language ?? "text"))")
                }

            case "ide_close":
                let path = call.arguments["path"]?.stringValue
                let force = call.arguments["force"]?.boolValue ?? false
                // Snapshot the path before close clears the tab; used for LSP
                // didClose below.
                let closingPath = path ?? editor.activeTab?.path
                let result = editor.closeTab(path: path, force: force)
                if !result.closed && result.wasDirty { return err(id, "File has unsaved changes. Use force=true to discard.") }
                if !result.closed { return err(id, "No matching tab found.") }
                if let closingPath {
                    await lspDidClose(path: closingPath)
                }
                return ok(id, "Tab closed.")

            case "ide_tabs":
                if editor.tabs.isEmpty { return ok(id, "No tabs open.") }
                let list = editor.tabs.enumerated().map { i, tab in
                    let active = i == editor.activeTabIndex ? " (active)" : ""
                    let dirty = tab.isDirty ? " *" : ""
                    return "[\(i)] \(tab.path)\(dirty) [\(tab.language ?? "text")] Ln \(tab.cursorLine)\(active)"
                }
                return ok(id, list.joined(separator: "\n"))

            case "ide_focus_tab":
                if let path = call.arguments["path"]?.stringValue {
                    guard editor.focusTab(path: path) else { return err(id, "No tab with path '\(path)'") }
                } else if let idx = call.arguments["index"]?.intValue {
                    guard editor.focusTabByIndex(idx) else { return err(id, "Invalid tab index \(idx)") }
                } else { return err(id, "Provide path or index") }
                return ok(id, "Focused: \(editor.activeTab?.path ?? "?")")

            case "ide_view":
                let path = call.arguments["path"]?.stringValue
                // If path specified and not open, read from disk
                if let p = path, !editor.tabs.contains(where: { $0.path == p }) {
                    let content = try await bridge.readFile(p)
                    let lines = content.components(separatedBy: "\n")
                    let start = max((call.arguments["start_line"]?.intValue ?? 1) - 1, 0)
                    let end = min(call.arguments["end_line"]?.intValue ?? lines.count, lines.count)
                    let numbered = lines[start..<end].enumerated()
                        .map { String(format: "%4d  %@", start + $0.offset + 1, $0.element) }
                        .joined(separator: "\n")
                    return ok(id, numbered)
                }
                guard let result = editor.viewContent(
                    path: path,
                    startLine: call.arguments["start_line"]?.intValue,
                    endLine: call.arguments["end_line"]?.intValue
                ) else { return err(id, "No file open. Use ide_open first.") }
                return ok(id, result.content)

            case "ide_edit":
                guard let old = call.arguments["old_text"]?.stringValue,
                      let new = call.arguments["new_text"]?.stringValue else { return err(id, "Missing old_text/new_text") }
                let beforeContent = editor.activeTab?.content
                vmState.updateAgentStatus(.writing, task: "Editing code", appID: "code", file: editor.activeTab?.path)
                let result = editor.edit(oldText: old, newText: new)
                guard result.success else { return err(id, result.error ?? "Edit failed") }
                var diagAppendix = ""
                if let path = editor.activeTab?.path {
                    snapshotCapture?.record(filePath: path, operation: "edit", toolName: "ide_edit", appID: "code", contentBefore: beforeContent, contentAfter: editor.activeTab?.content)
                    if let content = editor.activeTab?.content {
                        await lspDidChange(path: path, content: content)
                        diagAppendix = await formatDiagnosticsForToolResult(path: path)
                    }
                }
                return ok(id, "Edit applied." + diagAppendix)

            case "ide_multi_edit":
                guard let editsJSON = call.arguments["edits"]?.stringValue else { return err(id, "Missing edits") }
                guard let data = editsJSON.data(using: .utf8),
                      let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else {
                    return err(id, "edits must be a JSON array of {old_text, new_text}")
                }
                let edits = arr.compactMap { dict -> (String, String)? in
                    guard let o = dict["old_text"], let n = dict["new_text"] else { return nil }
                    return (o, n)
                }
                let beforeContent = editor.activeTab?.content
                vmState.updateAgentStatus(.writing, task: "Multi-edit", appID: "code", file: editor.activeTab?.path)
                let result = editor.multiEdit(edits: edits)
                var diagAppendix = ""
                if let path = editor.activeTab?.path, result.applied > 0 {
                    snapshotCapture?.record(filePath: path, operation: "edit", toolName: "ide_multi_edit", appID: "code", contentBefore: beforeContent, contentAfter: editor.activeTab?.content)
                    if let content = editor.activeTab?.content {
                        await lspDidChange(path: path, content: content)
                        diagAppendix = await formatDiagnosticsForToolResult(path: path)
                    }
                }
                let msg = "Applied \(result.applied)/\(edits.count) edits." + (result.errors.isEmpty ? "" : "\nErrors: \(result.errors.joined(separator: "; "))")
                return ok(id, msg + diagAppendix)

            case "ide_write":
                guard let content = call.arguments["content"]?.stringValue else { return err(id, "Missing content") }
                let beforeContent = editor.activeTab?.content
                vmState.updateAgentStatus(.writing, task: "Rewriting file", appID: "code", file: editor.activeTab?.path)
                guard editor.writeContent(content) else { return err(id, "No file open.") }
                var diagAppendix = ""
                if let path = editor.activeTab?.path {
                    snapshotCapture?.record(filePath: path, operation: "write", toolName: "ide_write", appID: "code", contentBefore: beforeContent, contentAfter: content)
                    await lspDidChange(path: path, content: content)
                    diagAppendix = await formatDiagnosticsForToolResult(path: path)
                }
                return ok(id, "File content replaced (\(content.components(separatedBy: "\n").count) lines)" + diagAppendix)

            case "ide_insert":
                guard let line = call.arguments["line"]?.intValue,
                      let text = call.arguments["text"]?.stringValue else { return err(id, "Missing line/text") }
                let beforeContent = editor.activeTab?.content
                let result = editor.insertAtLine(line, text: text)
                guard result.success else { return err(id, "No file open.") }
                var diagAppendix = ""
                if let path = editor.activeTab?.path {
                    snapshotCapture?.record(filePath: path, operation: "insert", toolName: "ide_insert", appID: "code", contentBefore: beforeContent, contentAfter: editor.activeTab?.content)
                    if let content = editor.activeTab?.content {
                        await lspDidChange(path: path, content: content)
                        diagAppendix = await formatDiagnosticsForToolResult(path: path)
                    }
                }
                return ok(id, "Inserted \(result.linesInserted) line(s) at line \(line)" + diagAppendix)

            case "ide_delete_lines":
                guard let start = call.arguments["start_line"]?.intValue,
                      let end = call.arguments["end_line"]?.intValue else { return err(id, "Missing start_line/end_line") }
                let beforeContent = editor.activeTab?.content
                let result = editor.deleteLines(start: start, end: end)
                guard result.success else { return err(id, "No file open or invalid range.") }
                var diagAppendix = ""
                if let path = editor.activeTab?.path {
                    snapshotCapture?.record(filePath: path, operation: "delete_lines", toolName: "ide_delete_lines", appID: "code", contentBefore: beforeContent, contentAfter: editor.activeTab?.content)
                    if let content = editor.activeTab?.content {
                        await lspDidChange(path: path, content: content)
                        diagAppendix = await formatDiagnosticsForToolResult(path: path)
                    }
                }
                return ok(id, "Deleted \(result.linesDeleted) lines (\(start)-\(end))" + diagAppendix)

            case "ide_save":
                let path = call.arguments["path"]?.stringValue ?? editor.activeTab?.path
                guard let p = path else { return err(id, "No file open.") }
                guard let tab = editor.tabs.first(where: { $0.path == p }) else { return err(id, "File '\(p)' not open.") }
                let beforeContent = await snapshotCapture?.readBeforeContent(path: p)
                try await bridge.writeFile(p, content: tab.content)
                snapshotCapture?.record(filePath: p, operation: "write", toolName: "ide_save", appID: "code", contentBefore: beforeContent, contentAfter: tab.content)
                editor.markSaved(path: p)
                codebaseIndexer?.didSaveFile(path: p)
                await lspDidChange(path: p, content: tab.content)
                let diagAppendix = await formatDiagnosticsForToolResult(path: p)
                vmState.logActivity(.fileModified, appID: "code", title: "Saved \(p)")
                return ok(id, "Saved \(p)" + diagAppendix)

            case "ide_save_all":
                let dirty = editor.dirtyTabs
                if dirty.isEmpty { return ok(id, "No unsaved files.") }
                for tab in dirty {
                    let beforeContent = await snapshotCapture?.readBeforeContent(path: tab.path)
                    try await bridge.writeFile(tab.path, content: tab.content)
                    snapshotCapture?.record(filePath: tab.path, operation: "write", toolName: "ide_save_all", appID: "code", contentBefore: beforeContent, contentAfter: tab.content)
                    editor.markSaved(path: tab.path)
                    codebaseIndexer?.didSaveFile(path: tab.path)
                    await lspDidChange(path: tab.path, content: tab.content)
                    vmState.logActivity(.fileModified, appID: "code", title: "Saved \(tab.path)")
                }
                return ok(id, "Saved \(dirty.count) file(s).")

            case "ide_undo":
                guard editor.undo() else { return err(id, "Nothing to undo.") }
                return ok(id, "Undo applied.")

            case "ide_goto":
                guard let line = call.arguments["line"]?.intValue else { return err(id, "Missing line") }
                let col = call.arguments["col"]?.intValue
                guard let context = editor.goTo(line: line, col: col) else { return err(id, "No file open.") }
                return ok(id, context)

            case "ide_symbols":
                let symbols = editor.extractSymbols(path: call.arguments["path"]?.stringValue)
                if symbols.isEmpty { return ok(id, "No symbols found.") }
                let list = symbols.map { "  \($0.kind.display) \($0.name)  (line \($0.line))" }
                return ok(id, "Symbols:\n\(list.joined(separator: "\n"))")

            case "ide_diff":
                let path = call.arguments["path"]?.stringValue ?? editor.activeTab?.path
                guard let p = path else { return err(id, "No file open.") }
                let diskContent: String
                if await bridge.exists(p) { diskContent = try await bridge.readFile(p) }
                else { diskContent = "" }
                return ok(id, editor.diffWithDisk(path: p, diskContent: diskContent))

            // === Search ===
            case "ide_search":
                guard let query = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                vmState.updateAgentStatus(.searching, task: "Searching: \(query)", appID: "code")
                let maxResults = call.arguments["max_results"]?.intValue ?? 50
                let caseSensitive = call.arguments["case_sensitive"]?.boolValue ?? false
                let results = try await search.search(
                    query: query, caseSensitive: caseSensitive, maxResults: maxResults,
                    rootPath: workspace.rootPath
                )
                if results.isEmpty { return ok(id, "No results for '\(query)'.") }
                return ok(id, search.formatResults(results))

            case "ide_search_replace":
                guard let query = call.arguments["query"]?.stringValue,
                      let replacement = call.arguments["replacement"]?.stringValue else { return err(id, "Missing query/replacement") }
                let dryRun = call.arguments["dry_run"]?.boolValue ?? true
                let caseSensitive = call.arguments["case_sensitive"]?.boolValue ?? false
                vmState.updateAgentStatus(.writing, task: "Search & replace", appID: "code")
                let result = try await search.searchReplace(
                    query: query, replacement: replacement,
                    caseSensitive: caseSensitive, dryRun: dryRun,
                    rootPath: workspace.rootPath
                )
                if !dryRun { vmState.refreshFileTree() }
                return ok(id, result)

            case "ide_search_symbol":
                guard let query = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                let kind = call.arguments["kind"]?.stringValue
                vmState.updateAgentStatus(.searching, task: "Finding symbol: \(query)", appID: "code")
                let results = try await search.searchSymbol(
                    query: query, kind: kind, rootPath: workspace.rootPath
                )
                if results.isEmpty { return ok(id, "No symbols matching '\(query)'.") }
                return ok(id, results)

            // === Codebase Index ===
            case "code_find_symbol":
                guard let indexer = codebaseIndexer else { return err(id, "Codebase indexer not available. Open a workspace first.") }
                guard let name = call.arguments["name"]?.stringValue else { return err(id, "Missing name") }
                let limit = call.arguments["limit"]?.intValue ?? 25
                let matches = indexer.findSymbol(name: name, limit: limit)
                if matches.isEmpty { return ok(id, "No symbols matching '\(name)'.") }
                let lines = matches.map { sym -> String in
                    let parent = sym.parent.map { "\($0)." } ?? ""
                    return "  \(sym.kind) \(parent)\(sym.name)  \(sym.file):\(sym.line)\n    \(sym.signature)"
                }
                return ok(id, "Found \(matches.count) symbol(s):\n" + lines.joined(separator: "\n"))

            case "code_search_semantic":
                guard let indexer = codebaseIndexer else { return err(id, "Codebase indexer not available. Open a workspace first.") }
                guard let query = call.arguments["query"]?.stringValue else { return err(id, "Missing query") }
                let k = call.arguments["k"]?.intValue ?? 10
                if !indexer.isReady {
                    return ok(id, "Codebase index is still building — try again in a moment.")
                }
                let hits = indexer.searchSemantic(query: query, k: k)
                if hits.isEmpty { return ok(id, "No semantic matches for '\(query)'.") }
                let lines = hits.map { hit -> String in
                    let parent = hit.symbol.parent.map { "\($0)." } ?? ""
                    let pct = String(format: "%.2f", hit.score)
                    return "  [\(pct)] \(hit.symbol.kind) \(parent)\(hit.symbol.name)  \(hit.symbol.file):\(hit.symbol.line)\n    \(hit.symbol.signature)"
                }
                return ok(id, "Top \(hits.count) semantic match(es) for '\(query)':\n" + lines.joined(separator: "\n"))

            case "code_find_references":
                guard let indexer = codebaseIndexer else { return err(id, "Codebase indexer not available. Open a workspace first.") }
                guard let symbol = call.arguments["symbol"]?.stringValue else { return err(id, "Missing symbol") }
                let limit = call.arguments["limit"]?.intValue ?? 100
                let refs = indexer.findReferences(symbol: symbol, limit: limit)
                if refs.isEmpty { return ok(id, "No references to '\(symbol)' found.") }
                let lines = refs.map { "  \($0.file):\($0.line)  \($0.context)" }
                return ok(id, "\(refs.count) reference(s) to '\(symbol)':\n" + lines.joined(separator: "\n"))

            case "code_call_graph":
                guard let indexer = codebaseIndexer else { return err(id, "Codebase indexer not available. Open a workspace first.") }
                guard let function = call.arguments["function"]?.stringValue else { return err(id, "Missing function") }
                let depth = call.arguments["depth"]?.intValue ?? 2
                let edges = indexer.callGraph(function: function, depth: depth)
                if edges.isEmpty { return ok(id, "No outgoing calls from '\(function)' (or function not indexed).") }
                let lines = edges.map { "  \($0.caller) -> \($0.callee)  (\($0.file):\($0.line))" }
                return ok(id, "Call graph for '\(function)' (depth \(depth)):\n" + lines.joined(separator: "\n"))

            // === Git ===
            case "ide_git_status":
                return ok(id, await git.status())

            case "ide_git_diff":
                let path = call.arguments["path"]?.stringValue
                return ok(id, await git.diff(path: path))

            case "ide_git_commit":
                guard let message = call.arguments["message"]?.stringValue else { return err(id, "Missing message") }
                vmState.updateAgentStatus(.working, task: "Committing: \(message)", appID: "code")
                return ok(id, await git.commit(message: message))

            case "ide_git_log":
                let count = call.arguments["count"]?.intValue ?? 10
                return ok(id, await git.logAsync(count: count))

            case "ide_git_branch":
                guard let action = call.arguments["action"]?.stringValue else { return err(id, "Missing action") }
                let name = call.arguments["name"]?.stringValue
                return ok(id, await git.branchAsync(action: action, name: name))

            case "ide_git_stash":
                guard let action = call.arguments["action"]?.stringValue else { return err(id, "Missing action") }
                return ok(id, await git.stash(action: action))

            case "ide_git_blame":
                guard let path = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                return ok(id, await git.blameAsync(path: path))

            case "ide_git_remote":
                let action = call.arguments["action"]?.stringValue ?? "list"
                switch action {
                case "add":
                    guard let name = call.arguments["name"]?.stringValue else { return err(id, "Missing remote name") }
                    guard let url = call.arguments["url"]?.stringValue else { return err(id, "Missing remote URL") }
                    return ok(id, await git.remoteAdd(name: name, url: url))
                default:
                    return ok(id, await git.remoteList())
                }

            case "ide_git_push":
                let remote = call.arguments["remote"]?.stringValue ?? "origin"
                let branch = call.arguments["branch"]?.stringValue
                let setUpstream = call.arguments["set_upstream"]?.boolValue ?? false
                return ok(id, await git.push(remote: remote, branch: branch, setUpstream: setUpstream))

            case "ide_git_pull":
                let remote = call.arguments["remote"]?.stringValue ?? "origin"
                let branch = call.arguments["branch"]?.stringValue
                return ok(id, await git.pull(remote: remote, branch: branch))

            case "ide_git_tag":
                let action = call.arguments["action"]?.stringValue ?? "list"
                let name = call.arguments["name"]?.stringValue
                let message = call.arguments["message"]?.stringValue
                return ok(id, await git.tag(action: action, name: name, message: message))

            case "ide_git_cherry_pick":
                guard let commit = call.arguments["commit"]?.stringValue else { return err(id, "Missing commit hash") }
                return ok(id, await git.cherryPick(commitHash: commit))

            case "ide_git_pr_create":
                guard let title = call.arguments["title"]?.stringValue else { return err(id, "Missing PR title") }
                let body = call.arguments["body"]?.stringValue ?? ""
                let base = call.arguments["base"]?.stringValue
                let draft = call.arguments["draft"]?.boolValue ?? false
                return ok(id, await git.createPR(title: title, body: body, base: base, draft: draft))

            // === Diagnostics ===
            case "ide_diagnostics":
                let path = call.arguments["path"]?.stringValue
                let severity = call.arguments["severity"]?.stringValue
                return ok(id, diagnostics.list(path: path, severity: severity))

            case "ide_lint":
                let path = call.arguments["path"]?.stringValue
                let tabsToLint: [IDETab]
                if let p = path, let tab = editor.tabs.first(where: { $0.path == p }) {
                    tabsToLint = [tab]
                } else { tabsToLint = editor.tabs }
                diagnostics.clearAll()
                for tab in tabsToLint { diagnostics.lint(tab: tab) }
                return ok(id, diagnostics.list(path: path, severity: nil))

            case "ide_diagnostic_add":
                guard let path = call.arguments["path"]?.stringValue,
                      let line = call.arguments["line"]?.intValue,
                      let severity = call.arguments["severity"]?.stringValue,
                      let message = call.arguments["message"]?.stringValue else {
                    return err(id, "Missing required fields")
                }
                let source = call.arguments["source"]?.stringValue ?? "custom"
                diagnostics.add(path: path, line: line, severity: severity, message: message, source: source)
                return ok(id, "Diagnostic added.")

            case "ide_diagnostic_clear":
                let path = call.arguments["path"]?.stringValue
                if let p = path { diagnostics.clear(path: p) } else { diagnostics.clearAll() }
                return ok(id, "Diagnostics cleared.")

            case "ide_lsp_definition":
                guard let path = call.arguments["path"]?.stringValue,
                      let line = call.arguments["line"]?.intValue,
                      let character = call.arguments["character"]?.intValue else {
                    return err(id, "Missing path/line/character")
                }
                guard let server = languageServer else { return err(id, "Language server not available") }
                do {
                    var locations = try await server.definition(relativePath: path, line: line, character: character)
                    let truncated = locations.count > 10
                    if truncated { locations = Array(locations.prefix(10)) }
                    if locations.isEmpty { return ok(id, "(no definition found)") }
                    let lines = locations.map { loc -> String in
                        "\(loc.uri):\(loc.range.start.line + 1):\(loc.range.start.character + 1)"
                    }
                    let body = lines.joined(separator: "\n") + (truncated ? "\n(truncated to 10)" : "")
                    return ok(id, body)
                } catch {
                    return err(id, "lsp_definition failed: \(error.localizedDescription)")
                }

            // === Command Palette ===
            case "ide_command":
                guard let name = call.arguments["name"]?.stringValue else { return err(id, "Missing command name") }
                let args = call.arguments["args"]?.stringValue
                guard let result = commandPalette.execute(name: name, args: args) else {
                    return err(id, "Unknown command '\(name)'. Use ide_command_list to see available commands.")
                }
                return ok(id, result)

            case "ide_command_list":
                let category = call.arguments["category"]?.stringValue
                return ok(id, commandPalette.list(category: category))

            case "ide_snippet":
                guard let name = call.arguments["name"]?.stringValue else { return err(id, "Missing snippet name") }
                let language = call.arguments["language"]?.stringValue ?? editor.activeTab?.language ?? "plaintext"
                guard let snippet = commandPalette.snippet(name: name, language: language) else {
                    return err(id, "Unknown snippet '\(name)'.")
                }
                if editor.activeTab != nil {
                    let line = editor.activeTab?.cursorLine ?? 1
                    let _ = editor.insertAtLine(line, text: snippet)
                    return ok(id, "Snippet '\(name)' inserted at line \(line).")
                }
                return ok(id, "Snippet '\(name)':\n\(snippet)")

            default:
                return err(id, "Unknown IDE tool '\(call.name)'")
            }
        } catch {
            return err(id, error.localizedDescription)
        }
    }

    // MARK: - Legacy Tool Mapping

    private func mapLegacyTool(_ name: String) -> String {
        switch name {
        case "code_create": return "ide_create"
        case "code_open": return "ide_open"
        case "code_view": return "ide_view"
        case "code_write": return "ide_write"
        case "code_edit": return "ide_edit"
        case "code_insert": return "ide_insert"
        case "code_save": return "ide_save"
        default: return name
        }
    }

    private func renderSection(_ section: String) -> String {
        switch section {
        case "editor": return renderEditor()
        case "sidebar": return renderSidebar()
        case "panel": return renderPanel()
        case "statusbar": return renderStatusBar()
        case "tabs": return renderTabs()
        default: return renderFullView()
        }
    }

    // MARK: - Describe / ReadOnly

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "ide_create", "code_create": return "Create \(call.arguments["path"]?.stringValue ?? "file")"
        case "ide_open", "code_open": return "Open \(call.arguments["path"]?.stringValue ?? "file")"
        case "ide_edit", "code_edit": return "Edit code in \(editor.activeTab?.path ?? "file")"
        case "ide_search": return "Search: \(call.arguments["query"]?.stringValue ?? "")"
        case "ide_git_commit": return "Commit: \(call.arguments["message"]?.stringValue ?? "")"
        case "ide_command": return "Command: \(call.arguments["name"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        let readOnlyTools: Set<String> = [
            "ide_status", "ide_workspace_info", "ide_tabs", "ide_view", "ide_symbols", "ide_diff",
            "ide_search", "ide_search_symbol",
            "ide_git_status", "ide_git_diff", "ide_git_log", "ide_git_blame",
            "ide_diagnostics", "ide_command_list",
            "ide_lsp_definition",
            "code_view",
            "code_find_symbol", "code_search_semantic", "code_find_references", "code_call_graph",
        ]
        return readOnlyTools.contains(toolName)
    }

    // MARK: - Helpers

    private func ok(_ id: String, _ c: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: c) }
    private func err(_ id: String, _ m: String) -> ToolResultPayload { ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true) }

    // MARK: - LSP forwarders
    //
    // These are fire-and-forget: a missing language server, disabled LSP,
    // or unsupported language is a silent no-op. Errors from the LSP layer
    // are logged at `.debug` so they don't clutter the activity panel for
    // every edit in a language the user hasn't installed a server for.

    private func lspDidOpen(path: String, content: String) async {
        guard let server = languageServer else { return }
        do {
            try await server.didOpen(relativePath: path, text: content)
        } catch {
            BiscuitsLog.vm.debug("LSP didOpen failed for \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func lspDidChange(path: String, content: String) async {
        guard let server = languageServer else { return }
        do {
            try await server.didChange(relativePath: path, text: content)
        } catch {
            BiscuitsLog.vm.debug("LSP didChange failed for \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private func lspDidClose(path: String) async {
        guard let server = languageServer else { return }
        do {
            try await server.didClose(relativePath: path)
        } catch {
            BiscuitsLog.vm.debug("LSP didClose failed for \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Poll the diagnostics cache for up to ~1s after a mutation and format
    /// the top-10 most-severe entries as a tool-result appendix. Returns the
    /// empty string when the LSP is disabled, the language is unknown, no
    /// language server is wired, or no diagnostics arrive within the budget.
    /// The marker line `--- Diagnostics (N): ---` is recognised by the chat
    /// UI which renders the lines below it with severity-coloured chips.
    private func formatDiagnosticsForToolResult(path: String) async -> String {
        guard let server = languageServer else { return "" }
        // No LSP server exists for unknown languages — skip the poll entirely
        // so a `.txt` write doesn't pay 1s of latency.
        guard LanguageID.from(path: path) != .unknown else { return "" }
        // Honour the `enableLSP` master switch. When the user disables LSP at
        // runtime the actor returns empty diagnostics, but we'd still pay the
        // 1s poll budget — short-circuit instead.
        let isEnabled = await server.enabled
        guard isEnabled else { return "" }

        // Poll up to 10 times at 100ms intervals (~1s total). Bail out as soon
        // as the server publishes a non-empty diagnostic list. Empty list
        // after the full budget = "no diagnostics for this file" — append
        // nothing so the tool result stays terse on the happy path.
        var diagnostics: [LSPDiagnostic] = []
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            diagnostics = await server.diagnostics(for: path)
            if !diagnostics.isEmpty { break }
        }
        guard !diagnostics.isEmpty else { return "" }

        // Sort most-severe first (severity rawValue: 1 = error, 4 = hint),
        // then truncate to the top 10.
        let top = diagnostics.sorted { $0.severity.rawValue < $1.severity.rawValue }
            .prefix(10)
        let lines = top.map { d -> String in
            let line = d.range.start.line + 1
            let col = d.range.start.character + 1
            let trimmedMsg = d.message.replacingOccurrences(of: "\n", with: " ")
            return "L\(line):\(col) \(d.severity.display) \(trimmedMsg)"
        }
        return "\n\n--- Diagnostics (\(diagnostics.count)): ---\n" + lines.joined(separator: "\n")
    }
}
