import Foundation

/// Agent-facing provider that exposes the WorkspaceOrganizer's on-demand
/// sweep as an MCP tool. Gated behind `.confirm` permission at the matrix
/// so the user always approves before files move.
///
/// Why it's its own provider:
///  * Keeps `WorkspaceOrganizer` free of MCPToolHelper boilerplate — the
///    organizer is a pure data-layer class the tests can hit directly.
///  * Gives the permission matrix a stable `workspace` app ID to pin rules
///    against.
@MainActor
final class WorkspaceTool: VMAppToolProvider {
    private let organizer: WorkspaceOrganizer

    init(organizer: WorkspaceOrganizer) {
        self.organizer = organizer
    }

    // MARK: - VMAppToolProvider

    var appID: String { "workspace" }

    var providedToolNames: [String] {
        ["workspace_organize", "workspace_info"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(
                name: "workspace_organize",
                description: """
                Sweep loose files in `/root/` (one level deep) and move them \
                into the right category folder under `/root/Workspace/`. \
                Images go to Images/, code files to Code/, documents to \
                Documents/, charts to Charts/, and anything else to Documents/. \
                Returns a summary of moves. Ask the user first — this \
                physically relocates files and breaks any hardcoded paths \
                they may have.
                """,
                schema: MCPToolHelper.schema(
                    properties: [
                        "root": MCPToolHelper.stringProp(
                            "Directory to scan. Default: '/root'. Use this to sweep a subdirectory."
                        )
                    ],
                    required: []
                ),
                format: format
            ),
            MCPToolHelper.tool(
                name: "workspace_info",
                description: """
                Report the current workspace layout — lists each category \
                folder and shows how many files live inside. Read-only, no \
                permission prompt.
                """,
                schema: MCPToolHelper.schema(properties: [:], required: []),
                format: format
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "workspace_info"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "workspace_organize":
            let root = call.arguments["root"]?.stringValue ?? "/root"
            return "Organizing loose files under \(root)"
        case "workspace_info":
            return "Reading workspace layout"
        default:
            return call.name
        }
    }

    // MARK: - Execution

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "workspace_organize":
            return await executeOrganize(call)
        case "workspace_info":
            return await executeInfo(call)
        default:
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Unknown workspace tool: \(call.name)",
                isError: true
            )
        }
    }

    private func executeOrganize(_ call: ToolCall) async -> ToolResultPayload {
        let root = call.arguments["root"]?.stringValue?.trimmingCharacters(in: .whitespaces)
            .nilIfBiscuitsEmpty ?? "/root"
        let summary = await organizer.organizeLooseFiles(rootPath: root)
        let isError = summary.moves.isEmpty && !summary.errors.isEmpty
        return ToolResultPayload(
            toolCallID: call.id,
            content: summary.asAgentString(),
            isError: isError
        )
    }

    private func executeInfo(_ call: ToolCall) async -> ToolResultPayload {
        var lines: [String] = []
        lines.append("Workspace root: \(organizer.workspaceRoot)")
        lines.append("")
        for kind in WorkspaceKind.allCases {
            let dir = organizer.folder(for: kind)
            let count = await countFiles(in: dir)
            lines.append("• \(kind.displayName) (\(dir)): \(count) file(s)")
        }
        return ToolResultPayload(
            toolCallID: call.id,
            content: lines.joined(separator: "\n")
        )
    }

    /// Count files in a workspace folder without failing if the folder does
    /// not yet exist. Returns 0 for "no folder / unreadable" so the info
    /// output stays clean.
    private func countFiles(in dir: String) async -> Int {
        // The organizer holds a strong reference to the bridge but doesn't
        // expose it — hop through `vmState` via the organizer's public
        // `folder(for:)` which needs the bridge anyway. Simpler: shell out.
        // We need bridge access though — so ask the organizer via a helper.
        await organizer.countFilesShellOut(in: dir)
    }
}
