// DaemonReadOnlyFilesProvider.swift — Read-only file tools for daemon-mode
// autonomous tasks.
// Location: Sources/Biscuits/v2/Daemon/
//
// PURPOSE
// -------
// Surfaces FOUR read-only file operations from the workspace to daemon-mode
// agent tasks: `files_list`, `files_read`, `files_search`, `files_info`.
// These are the same names the GUI's `VMFilesApp` exposes, so the LLM
// can use them naturally — no daemon-specific tool name to learn, no
// catalog drift between modes.
//
// What's missing on purpose: `files_write`, `files_append`, `files_delete`,
// `files_move`, `files_mkdir`. Daemon-mode tasks can READ workspace
// content; they cannot mutate it. Any mutation a daemon task wants must
// happen via tools that write OUTSIDE the workspace surface (web posting,
// email send, gateway adapter relay) or wait for the user to come back.
//
// SAFETY
// ------
// All four tools route through `DaemonWorkspaceBridge` which inherits the
// containment, traversal-refusal, `O_NOFOLLOW`, and Credentials-deny
// guards from `AgentOSFilesystem`. See the top of
// `DaemonWorkspaceBridge.swift` for the full safety model.
//
// PERMISSION POSTURE
// ------------------
// `PermissionMatrix.defaultRules` already gates `*_read` / `*_list` / `*_info`
// / `*_search` at `.auto` — the LLM can call them without a user-confirm
// prompt, which is the right posture for read-only workspace queries.
// We don't override that here; the existing matrix is the single source of
// truth for tool tiering.

import Foundation

/// AgentToolProvider that registers four read-only workspace file tools
/// (`files_list`, `files_read`, `files_search`, `files_info`) backed by
/// `DaemonWorkspaceBridge`. Conforms to `AgentToolProvider` so it slots
/// into `AssistantToolRouter.register(_:)` exactly like every other tool.
@MainActor
final class DaemonReadOnlyFilesProvider: AgentToolProvider {
    let appID = "daemon_files_readonly"
    let providedToolNames = ["files_list", "files_read", "files_search", "files_info"]
    let toolVersion = "1.0.0"

    private let bridge: DaemonWorkspaceBridge

    init(bridge: DaemonWorkspaceBridge) {
        self.bridge = bridge
    }

    // MARK: - Tool definitions
    //
    // Schemas mirror VMFilesApp's read-only tool definitions so the LLM
    // sees a consistent contract whether it's running in GUI mode or
    // daemon mode. Descriptions explicitly call out the read-only
    // restriction so the model doesn't try to call write tools that
    // aren't registered.

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "files_list",
                description: "List files and folders inside the user's workspace. Daemon-mode is READ-ONLY — there's no `files_write`, `files_delete`, etc. available right now.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative path. Default: workspace root.")
                ]),
                format: format
            ),
            h.tool(
                name: "files_read",
                description: "Read a file from the user's workspace as UTF-8 text. Output is capped at 64 KB; longer files are truncated with a `[truncated]` marker. Read-only — there is no write counterpart in daemon mode.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative path to the file.")
                ], required: ["path"]),
                format: format
            ),
            h.tool(
                name: "files_search",
                description: "Search the workspace by filename or content. Returns up to 50 matches with 200-char snippets. Use this to find a file when you don't know its exact path.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search term."),
                    "path": h.stringProp("Optional subdirectory to search in (workspace-relative)."),
                    "name_only": h.boolProp("True to match filenames only; false to also match file content (default false).")
                ], required: ["query"]),
                format: format
            ),
            h.tool(
                name: "files_info",
                description: "Get metadata for a workspace file: size, permissions, modification date. Useful before reading a large file to decide whether to consume the read budget.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Workspace-relative path.")
                ], required: ["path"]),
                format: format
            ),
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        do {
            switch input.toolName {
            case "files_list":
                let path = input.parameters["path"]?.stringValue
                let nodes = try await bridge.listDirectory(path)
                let lines = nodes.map { node -> String in
                    var line = "\(node.isDirectory ? "[dir]" : "[file]") \(node.name)"
                    if let perms = node.permissions { line += "  \(perms)" }
                    if let size = node.fileSize { line += "  \(formatSize(size))" }
                    return line
                }
                let body = lines.isEmpty
                    ? "(empty directory)"
                    : lines.joined(separator: "\n")
                return .success(.text(body), metadata: metadata())

            case "files_read":
                guard let p = input.parameters["path"]?.stringValue, !p.isEmpty else {
                    return .failure(.permanent("Missing required parameter: 'path'"),
                                    metadata: metadata())
                }
                let (text, truncated) = try await bridge.readFile(p)
                let body = truncated
                    ? text + "\n\n[truncated — file exceeds the 64 KB daemon read cap]"
                    : text
                return .success(.text(body), metadata: metadata())

            case "files_search":
                guard let q = input.parameters["query"]?.stringValue, !q.isEmpty else {
                    return .failure(.permanent("Missing required parameter: 'query'"),
                                    metadata: metadata())
                }
                let path = input.parameters["path"]?.stringValue
                let nameOnly = input.parameters["name_only"]?.boolValue ?? false
                let hits = try await bridge.search(query: q, path: path, nameOnly: nameOnly)
                let body: String
                if hits.isEmpty {
                    body = "No matches for '\(q)'."
                } else {
                    body = hits.map { hit in
                        if hit.preview.isEmpty {
                            return hit.path
                        } else {
                            return "\(hit.path)\n  \(hit.preview)"
                        }
                    }.joined(separator: "\n\n")
                }
                return .success(.text(body), metadata: metadata())

            case "files_info":
                guard let p = input.parameters["path"]?.stringValue, !p.isEmpty else {
                    return .failure(.permanent("Missing required parameter: 'path'"),
                                    metadata: metadata())
                }
                let info = try await bridge.fileInfo(p)
                var lines = [
                    "path: \(info.path)",
                    "size: \(formatSize(info.size))",
                    "permissions: \(info.permissions)",
                    "owner: \(info.owner)",
                ]
                if let mtime = info.modifiedAt {
                    lines.append("modified: \(mtime.formatted(.iso8601))")
                }
                lines.append("type: \(info.isDirectory ? "directory" : "file")")
                if info.isSymlink { lines.append("symlink: true") }
                return .success(.text(lines.joined(separator: "\n")), metadata: metadata())

            default:
                return .failure(.permanent("Unknown tool: \(input.toolName)"),
                                metadata: metadata())
            }
        } catch let bridgeError as DaemonWorkspaceBridge.BridgeError {
            // Map bridge errors to permanent so the agent doesn't retry
            // forever on an unconfigured workspace. The error message
            // tells the model exactly what's wrong.
            return .failure(.permanent(bridgeError.localizedDescription),
                            metadata: metadata())
        } catch let fsError as FilesystemError {
            // Map filesystem-level errors. Credentials-locked is the
            // important one — the model should NOT retry, just stop
            // trying to access that path.
            switch fsError {
            case .credentialsLocked, .outsideWorkspace, .pathTraversal,
                 .symlinkRefused, .outsideCredentials, .emptyPath,
                 .workspaceUnavailable:
                return .failure(.permanent(fsError.localizedDescription ?? "Path refused"),
                                metadata: metadata())
            }
        } catch let bridgeError as LinuxBridgeError {
            // `AgentOSFilesystem` still throws `LinuxBridgeError.fileNotFound`
            // for ENOENT-on-open (legacy carry-over); surface that as a
            // `notFound` so the agent stops retrying that path.
            if case .fileNotFound = bridgeError {
                return .failure(.notFound(bridgeError.localizedDescription),
                                metadata: metadata())
            }
            return .failure(.transient(bridgeError.localizedDescription),
                            metadata: metadata())
        } catch {
            return .failure(.transient(error.localizedDescription),
                            metadata: metadata())
        }
    }

    // MARK: - VMAppToolProvider conformance helpers

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "files_list":
            let p = call.arguments["path"]?.stringValue ?? "(workspace root)"
            return "Listing \(p)"
        case "files_read":
            return "Reading \(call.arguments["path"]?.stringValue ?? "?")"
        case "files_search":
            let q = call.arguments["query"]?.stringValue ?? "?"
            return "Searching workspace for: \(q)"
        case "files_info":
            return "Inspecting \(call.arguments["path"]?.stringValue ?? "?")"
        default:
            return "files tool: \(call.name)"
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // ALL tools provided by this provider are read-only — that's the
        // whole point of the daemon-mode surface. Returning `true` here
        // lets the router cache results and skip mutation invalidation.
        switch toolName {
        case "files_list", "files_read", "files_search", "files_info":
            return true
        default:
            return false
        }
    }

    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        // We own definitive read-only knowledge for every tool we provide.
        // Setting this to `true` lets the router veto any matrix rule that
        // would mark these tools as mutating — defence in depth against a
        // future rule landing under a glob that catches us.
        return providedToolNames.contains(toolName)
    }

    func cachePolicy(for toolName: String) -> ToolCachePolicy {
        // Per-turn cache for the read paths so a multi-step task that
        // reads the same file twice in one turn doesn't pay the I/O
        // cost twice. Matches the cache policy the router applies to
        // VMFilesApp's read tools (`AssistantToolRouter.defaultCachePolicies`).
        switch toolName {
        case "files_read", "files_list", "files_info":
            return .perTurn
        case "files_search":
            // Search results aren't cached because the natural-language
            // query is the cache key and queries are nearly never repeated
            // verbatim — caching wastes memory for ~zero hit rate.
            return .none
        default:
            return .none
        }
    }

    // MARK: - Formatting

    private func formatSize(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
