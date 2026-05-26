import Foundation
import os

/// Dynamic tool provider that exposes installed VM CLI tools as agent-callable
/// tools. Each installed tool with `isAgentUsable == true` becomes a tool named
/// `vm_cli_{binaryName}` (e.g. `vm_cli_gh`, `vm_cli_claude`). Tool definitions
/// are regenerated whenever the installed tools list changes.
///
/// SECURITY (MEDIUM #7 — Bugs-AgentTools.md):
/// The `args` parameter is concatenated directly into a shell command line
/// (`"\(binaryName) \(args)"`) and evaluated by the VM's login shell, so the
/// agent has access to every shell metacharacter: pipes, redirects, `$(...)`,
/// backticks, `;`, `&&`, `||`, and any `-c` flag the wrapped binary honours
/// (`bash -c`, `python3 -c`, `node -e`, …). The blocklist defense in
/// `VMTerminalApp.validateCommand` is best-effort. Treat every `vm_cli_*`
/// tool as raw-shell-execution surface. The matrix must classify them at
/// `.restricted` so the full command line is surfaced to the user before
/// each call — see `PermissionMatrix.defaultRules` (CROSS-FOLDER FIX).
/// Below we reject `\r` / `\n` in `args` so a single approved invocation
/// cannot chain multiple commands across line boundaries.
@MainActor
final class VMCLIToolProvider: VMAppToolProvider {
    let appID = "vm_cli"

    private let registry: VMToolRegistry
    private weak var bridge: LinuxBridge?
    private let logger = Logger(subsystem: "com.biscuits.app", category: "vm-cli-provider")

    /// Cached tool definitions — rebuilt when the registry changes.
    private var cachedToolDefs: [[String: Any]] = []
    private var cachedFormat: ToolDefinitionFormat?
    private var cachedToolNames: [String] = []

    init(registry: VMToolRegistry, bridge: LinuxBridge?) {
        self.registry = registry
        self.bridge = bridge
        rebuildCache()

        // Listen for changes in the registry
        registry.onInstalledToolsChanged = { [weak self] in
            self?.rebuildCache()
        }
    }

    var providedToolNames: [String] {
        cachedToolNames
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        // Rebuild if format changed or cache is stale
        if cachedFormat != format {
            cachedFormat = format
            return buildDefinitions(format: format)
        }
        return cachedToolDefs
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id

        // Extract binary name from tool name (vm_cli_{binary})
        guard call.name.hasPrefix("vm_cli_") else {
            return err(id, "Unknown VM CLI tool: \(call.name)")
        }
        let binaryName = String(call.name.dropFirst(7)) // drop "vm_cli_"

        // Verify the tool is in the registry and agent-usable
        guard let tool = registry.installedTools.first(where: { $0.binaryName == binaryName }),
              tool.isAgentUsable else {
            return err(id, "Tool '\(binaryName)' is not installed or not available to the agent.")
        }

        // Extract arguments
        guard let args = call.arguments["args"]?.stringValue else {
            return err(id, "Missing 'args' parameter. Pass the arguments to \(binaryName).")
        }

        // BUG FIX (MEDIUM #7): reject `\r` / `\n` in `args` so a single
        // approved invocation cannot chain multiple commands across line
        // boundaries (the shell treats `\n` as a command terminator). The
        // matrix tier still needs to be `.restricted` so the full
        // surface is user-visible per call — see class-level doc.
        if args.contains("\n") || args.contains("\r") {
            return err(id, "Arguments must not contain newline characters.")
        }

        // Build the full command
        let fullCommand = "\(binaryName) \(args)"

        // Validate against the terminal blocklist (defense-in-depth)
        if let blockedReason = VMTerminalApp.validateCommand(fullCommand) {
            BiscuitsLog.vm.warning("Blocked VM CLI command: \(fullCommand) -- reason: \(blockedReason)")
            return err(id, "Command blocked: \(blockedReason)")
        }

        logger.info("VM CLI exec: \(fullCommand, privacy: .public)")

        // Execute via the persistent shell session
        guard let bridge = bridge else {
            return err(id, "Linux bridge not available.")
        }

        // BUG FIX: clamp timeout to a sane MIN as well as MAX. The prior
        // `min(..., 300)` allowed zero or negative values through, which
        // would either fire immediately or get reinterpreted as "no
        // timeout" by interactiveExec depending on the platform.
        let rawTimeout = call.arguments["timeout"]?.intValue ?? 60
        let timeout = max(1, min(rawTimeout, 300))
        let result = await bridge.interactiveExec(fullCommand, timeout: timeout)

        if result.exitCode != 0 {
            return ToolResultPayload(
                toolCallID: id,
                content: "Exit \(result.exitCode):\n\(result.stdout)",
                isError: true
            )
        }
        return ToolResultPayload(toolCallID: id, content: result.stdout)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let binaryName = call.name.hasPrefix("vm_cli_")
            ? String(call.name.dropFirst(7))
            : call.name
        let args = call.arguments["args"]?.stringValue ?? ""
        return "\(binaryName) \(args)"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // BUG FIX: every vm_cli_* tool executes args through the shell, so
        // even nominally read-only binaries (cat, ls) can write/delete via
        // shell metacharacters (pipes, redirects, $(), backticks). Return
        // false unconditionally — the shell surface makes no tool safe to
        // classify as read-only.
        return false
    }

    // MARK: - Internal

    private func rebuildCache() {
        cachedToolNames = usableTools().map { "vm_cli_\($0.binaryName)" }
        cachedFormat = nil
        cachedToolDefs = []
    }

    private func usableTools() -> [VMCLITool] {
        registry.installedTools.filter(\.isAgentUsable)
    }

    private func buildDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        let tools = usableTools()

        let defs = tools.map { tool -> [String: Any] in
            h.tool(
                name: "vm_cli_\(tool.binaryName)",
                description: "\(tool.displayName): \(tool.description). Usage: \(tool.usageTemplate)",
                schema: h.schema(properties: [
                    "args": h.stringProp("Arguments to pass to \(tool.binaryName) (e.g. '\(tool.usageTemplate)')"),
                    "timeout": h.intProp("Timeout in seconds (default: 60, max: 300)")
                ], required: ["args"]),
                format: format
            )
        }

        cachedToolDefs = defs
        cachedFormat = format
        return defs
    }

    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }
}
