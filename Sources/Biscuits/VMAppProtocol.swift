import Foundation

/// Every app in the VM conforms to this protocol. It provides both a GUI identity
/// and MCP tool definitions for the agent.
@MainActor
protocol VMApp: VMAppToolProvider {
    var descriptor: VMAppDescriptor { get }
    var vmState: VMState { get }

    /// Called when the app window opens.
    func onOpen(windowID: UUID)
    /// Called when the app window closes.
    func onClose(windowID: UUID)
    /// Returns the current content state as text (for the agent).
    func readableState() -> String
}

extension VMApp {
    var appID: String { descriptor.id }
    func onOpen(windowID: UUID) {}
    func onClose(windowID: UUID) {}
    func readableState() -> String { "\(descriptor.name) is open." }
}

// MARK: - App Registry

enum VMAppRegistry {
    static let builtInApps: [VMAppDescriptor] = [
        VMAppDescriptor(
            id: "files",
            name: "Files",
            systemImage: "folder.fill",
            colorHex: "#378ADD",
            category: .system,
            defaultWindowSize: VMWindowFrame(x: 60, y: 40, width: 650, height: 420)
        ),
        VMAppDescriptor(
            id: "browser",
            name: "Browser",
            systemImage: "globe",
            colorHex: "#1D9E75",
            category: .utility,
            defaultWindowSize: VMWindowFrame(x: 80, y: 50, width: 700, height: 480)
        ),
        VMAppDescriptor(
            id: "browseruse",
            name: "Browser (Use)",
            systemImage: "globe.badge.chevron.backward",
            colorHex: "#0EA5E9",
            category: .productivity,
            defaultWindowSize: VMWindowFrame(x: 90, y: 50, width: 720, height: 500)
        ),
        VMAppDescriptor(
            id: "notes",
            name: "Notes",
            systemImage: "doc.text.fill",
            colorHex: "#EF9F27",
            category: .productivity,
            defaultWindowSize: VMWindowFrame(x: 100, y: 60, width: 560, height: 440)
        ),
        VMAppDescriptor(
            id: "code",
            name: "Code Editor",
            systemImage: "chevron.left.forwardslash.chevron.right",
            colorHex: "#7F77DD",
            category: .development,
            defaultWindowSize: VMWindowFrame(x: 70, y: 40, width: 720, height: 500)
        ),
        VMAppDescriptor(
            id: "terminal",
            name: "Terminal",
            systemImage: "terminal.fill",
            colorHex: "#5F5E5A",
            category: .system,
            defaultWindowSize: VMWindowFrame(x: 120, y: 80, width: 600, height: 360)
        ),
        VMAppDescriptor(
            id: "linux",
            name: "Linux",
            systemImage: "desktopcomputer",
            colorHex: "#E95420",
            category: .system,
            defaultWindowSize: VMWindowFrame(x: 60, y: 40, width: 720, height: 480)
        ),
        VMAppDescriptor(
            id: "preview",
            name: "Preview",
            systemImage: "eye",
            colorHex: "#8B5CF6",
            category: .productivity,
            defaultWindowSize: VMWindowFrame(x: 200, y: 80, width: 720, height: 520)
        ),
        VMAppDescriptor(
            id: "history",
            name: "History",
            systemImage: "clock.arrow.circlepath",
            colorHex: "#10B981",
            category: .development,
            defaultWindowSize: VMWindowFrame(x: 70, y: 40, width: 750, height: 500)
        ),
        VMAppDescriptor(
            id: "email",
            name: "Email",
            systemImage: "envelope.fill",
            colorHex: "#3B82F6",
            category: .communication,
            defaultWindowSize: VMWindowFrame(x: 90, y: 50, width: 680, height: 460)
        ),
        VMAppDescriptor(
            id: "database",
            name: "Database",
            systemImage: "cylinder.split.1x2.fill",
            colorHex: "#C084FC",
            category: .development,
            defaultWindowSize: VMWindowFrame(x: 110, y: 60, width: 820, height: 540)
        ),
        VMAppDescriptor(
            id: "workspace",
            name: "Workspace",
            systemImage: "tray.full.fill",
            colorHex: "#C89B3C",
            category: .productivity,
            defaultWindowSize: VMWindowFrame(x: 110, y: 60, width: 720, height: 480)
        ),
        VMAppDescriptor(
            id: "packages",
            name: "Packages",
            systemImage: "shippingbox.fill",
            colorHex: "#F97316",
            category: .system,
            defaultWindowSize: VMWindowFrame(x: 90, y: 50, width: 700, height: 500)
        )
    ]

    static func descriptor(for id: String) -> VMAppDescriptor? {
        builtInApps.first { $0.id == id }
    }
}

// MARK: - MCP Tool Definition Helpers

enum MCPToolHelper {
    static func openAITool(name: String, description: String, schema: [String: Any]) -> [String: Any] {
        ["type": "function", "function": ["name": name, "description": description, "parameters": schema]]
    }

    static func anthropicTool(name: String, description: String, schema: [String: Any]) -> [String: Any] {
        ["name": name, "description": description, "input_schema": schema]
    }

    static func tool(name: String, description: String, schema: [String: Any], format: ToolDefinitionFormat) -> [String: Any] {
        switch format {
        case .openAI: return openAITool(name: name, description: description, schema: schema)
        case .anthropic: return anthropicTool(name: name, description: description, schema: schema)
        }
    }

    static func schema(properties: [String: [String: Any]], required: [String] = []) -> [String: Any] {
        var s: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { s["required"] = required }
        return s
    }

    static func stringProp(_ desc: String) -> [String: Any] { ["type": "string", "description": desc] }
    static func intProp(_ desc: String) -> [String: Any] { ["type": "integer", "description": desc] }
    static func boolProp(_ desc: String) -> [String: Any] { ["type": "boolean", "description": desc] }
    static func numberProp(_ desc: String) -> [String: Any] { ["type": "number", "description": desc] }
}
