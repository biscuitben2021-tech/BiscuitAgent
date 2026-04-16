import Foundation

/// Package Manager VM app — a graphical interface for managing CLI tools
/// installed in the Linux VM. Provides agent tools for listing, installing,
/// uninstalling, and searching packages.
///
/// GUI: three-tab view (Installed, Browse, Search) with per-tool AI toggles.
/// Agent: `packages_list`, `packages_install`, `packages_uninstall`, `packages_search`.
@MainActor
final class VMPackageManagerApp: VMApp, ObservableObject {
    let descriptor = VMAppDescriptor(
        id: "packages",
        name: "Packages",
        systemImage: "shippingbox.fill",
        colorHex: "#F97316",
        category: .system,
        defaultWindowSize: VMWindowFrame(x: 90, y: 50, width: 700, height: 500)
    )
    let vmState: VMState
    let bridge: LinuxBridge

    /// Reference to the shared tool registry for tool state management.
    var vmToolRegistry: VMToolRegistry?

    @Published var lastSearchResults: String = ""
    @Published var isWorking: Bool = false
    @Published var lastOutput: String = ""

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
    }

    func readableState() -> String {
        let installed = vmToolRegistry?.installedTools.count ?? 0
        let total = vmToolRegistry?.catalogTools.count ?? 0
        return "Packages: \(installed) installed of \(total) catalog tools."
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["packages_list", "packages_install", "packages_uninstall", "packages_search"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "packages_list",
                description: "List installed packages and CLI tools in the VM. Shows name, category, and whether each tool is available to the AI.",
                schema: h.schema(properties: [
                    "category": h.stringProp("Filter by category: 'ai', 'dev', 'lang', 'util', 'data', or 'all' (default)")
                ]),
                format: format),
            h.tool(name: "packages_install",
                description: "Install a package or CLI tool in the VM. Use the tool name from the catalog, or provide a full install command.",
                schema: h.schema(properties: [
                    "name": h.stringProp("Tool name from catalog (e.g., 'jq', 'gh', 'claude-code') OR full install command (e.g., 'apk add curl')")
                ], required: ["name"]),
                format: format),
            h.tool(name: "packages_uninstall",
                description: "Uninstall a package from the VM.",
                schema: h.schema(properties: [
                    "name": h.stringProp("Package name to uninstall")
                ], required: ["name"]),
                format: format),
            h.tool(name: "packages_search",
                description: "Search for available packages in the VM's package repositories (apk/apt).",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search term")
                ], required: ["query"]),
                format: format),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id

        switch call.name {
        case "packages_list":
            let category = call.arguments["category"]?.stringValue ?? "all"
            return listPackages(id: id, category: category)

        case "packages_install":
            guard let name = call.arguments["name"]?.stringValue else {
                return err(id, "Missing 'name' parameter.")
            }
            return await installPackage(id: id, name: name)

        case "packages_uninstall":
            guard let name = call.arguments["name"]?.stringValue else {
                return err(id, "Missing 'name' parameter.")
            }
            return await uninstallPackage(id: id, name: name)

        case "packages_search":
            guard let query = call.arguments["query"]?.stringValue else {
                return err(id, "Missing 'query' parameter.")
            }
            return await searchPackages(id: id, query: query)

        default:
            return err(id, "Unknown packages tool")
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "packages_list":
            return "List packages"
        case "packages_install":
            return "Install: \(call.arguments["name"]?.stringValue ?? "")"
        case "packages_uninstall":
            return "Uninstall: \(call.arguments["name"]?.stringValue ?? "")"
        case "packages_search":
            return "Search: \(call.arguments["query"]?.stringValue ?? "")"
        default:
            return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["packages_list", "packages_search"].contains(toolName)
    }

    // MARK: - Implementation

    private func listPackages(id: String, category: String) -> ToolResultPayload {
        guard let registry = vmToolRegistry else {
            return err(id, "Tool registry not available.")
        }

        var tools = registry.installedTools
        if category != "all" {
            tools = tools.filter { $0.category == category }
        }

        if tools.isEmpty {
            return ok(id, "No installed tools" + (category != "all" ? " in category '\(category)'" : "") + ".")
        }

        let lines = tools.map { tool -> String in
            let ai = tool.isAgentUsable ? "[AI]" : "    "
            return "\(ai) \(tool.displayName) (\(tool.binaryName)) — \(tool.description)"
        }

        return ok(id, "Installed tools (\(tools.count)):\n" + lines.joined(separator: "\n"))
    }

    private func installPackage(id: String, name: String) async -> ToolResultPayload {
        isWorking = true
        defer { isWorking = false }

        let command: String

        // Check if this is a catalog tool name
        if let catalogTool = vmToolRegistry?.catalogTools.first(where: { $0.id == name || $0.binaryName == name }) {
            command = catalogTool.installCommand
        } else if name.contains(" ") {
            // Looks like a full command (e.g., "apk add curl")
            command = name
        } else {
            // Bare package name — try apk add
            command = "apk add \(name)"
        }

        BiscuitsLog.vm.info("Packages: installing via '\(command)'")

        let result = await bridge.exec(command, timeout: 120)
        lastOutput = result.stdout

        // Trigger rescan
        await vmToolRegistry?.detectNewInstalls(afterCommand: command)

        if result.exitCode != 0 {
            return ToolResultPayload(
                toolCallID: id,
                content: "Install failed (exit \(result.exitCode)):\n\(result.stdout)",
                isError: true
            )
        }
        return ok(id, "Installed successfully:\n\(result.stdout)")
    }

    private func uninstallPackage(id: String, name: String) async -> ToolResultPayload {
        isWorking = true
        defer { isWorking = false }

        let command = "apk del \(name) 2>/dev/null || apt-get remove -y \(name) 2>/dev/null || pip3 uninstall -y \(name) 2>/dev/null || npm uninstall -g \(name) 2>/dev/null"

        BiscuitsLog.vm.info("Packages: uninstalling '\(name)'")
        let result = await bridge.exec(command, timeout: 60)
        lastOutput = result.stdout

        // Rescan to update state
        await vmToolRegistry?.detectNewInstalls()

        return ok(id, "Uninstall result:\n\(result.stdout)")
    }

    private func searchPackages(id: String, query: String) async -> ToolResultPayload {
        isWorking = true
        defer { isWorking = false }

        // Search both apk and apt repos
        let command = "apk search '\(query)' 2>/dev/null | head -30 || apt-cache search '\(query)' 2>/dev/null | head -30"
        let result = await bridge.exec(command, timeout: 15)
        let output = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        lastSearchResults = output

        if output.isEmpty {
            return ok(id, "No packages found matching '\(query)'.")
        }
        return ok(id, "Search results for '\(query)':\n\(output)")
    }

    private func ok(_ id: String, _ c: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: c)
    }

    private func err(_ id: String, _ m: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true)
    }
}
