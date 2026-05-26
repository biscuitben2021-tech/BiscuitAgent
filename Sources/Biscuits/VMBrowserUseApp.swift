// SOURCE: this is the MCP wrapper, not present in upstream browser-use —
// upstream's tools are exposed via Pydantic action models. In Biscuits the
// agent loop drives MCP-shaped tool definitions via VMAppToolProvider.
//
// VMBrowserUseApp wires the round-3 BrowserUse subsystem (session +
// DOM service + controller + action registry) into the existing tool
// router surface. It is purely additive — VMBrowserApp continues to
// serve the HTTP-only `browser_*` tools alongside this provider's
// JS-rendered `browseruse_*` tools.
//
// NOTE: this round only adds the type. Bootstrap registration with
// chat.toolRouter.register(...) is round 4 (subtask vi) per PORT_PLAN §6.
import Foundation

@MainActor
final class VMBrowserUseApp: VMApp, ObservableObject {
    let descriptor: VMAppDescriptor
    let vmState: VMState

    let session: BrowserUseSession
    let controller: BrowserUseController
    private let domService: BrowserUseDOMService
    private let registry: BrowserUseActionRegistry
    private let profile: BrowserUseProfile

    init(vmState: VMState, profile: BrowserUseProfile = .defaultProfile) {
        self.vmState = vmState
        self.profile = profile
        self.session = BrowserUseSession(profile: profile)
        self.domService = BrowserUseDOMService(session: self.session, profile: profile)
        self.controller = BrowserUseController(session: self.session, domService: self.domService, profile: profile)
        self.registry = BrowserUseTools.makeRegistry(controller: self.controller)
        // No "browseruse" entry exists in VMAppRegistry.builtInApps, so the
        // descriptor lookup will return nil and we fall through to the
        // synthetic descriptor below. Positional parameter order matches
        // VMAppDescriptor.init's signature in VMModels.swift:
        // (id, name, systemImage, colorHex, category, isBuiltIn, isInstalled).
        self.descriptor = VMAppRegistry.descriptor(for: "browseruse") ?? VMAppDescriptor(
            id: "browseruse",
            name: "Browser (Use)",
            systemImage: "globe.badge.chevron.backward",
            colorHex: "#0EA5E9",
            category: .productivity,
            isBuiltIn: true,
            isInstalled: true
        )
    }

    func readableState() -> String {
        let active = session.activeTabId.map { "active=\($0)" } ?? "no active tab"
        let count = session.tabInfos().count
        return "BrowserUse: \(count) tab(s), \(active)"
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] { registry.actionNames }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        registry.allActions.map { action in
            MCPToolHelper.tool(
                name: action.name,
                description: action.description,
                schema: action.parameterSchema,
                format: format
            )
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        guard let action = registry.action(named: call.name) else {
            return ToolResultPayload(toolCallID: call.id, content: "Unknown browseruse tool: \(call.name)", isError: true)
        }
        do {
            let content = try await action.handler(call.arguments)
            return ToolResultPayload(toolCallID: call.id, content: content)
        } catch let err as BrowserUseError {
            return ToolResultPayload(toolCallID: call.id, content: "Error: \(err.errorDescription ?? "unknown")", isError: true)
        } catch let err as VMBrowserApp.BrowserURLError {
            return ToolResultPayload(toolCallID: call.id, content: "Error: \(err.errorDescription ?? "blocked")", isError: true)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Error: \(error.localizedDescription)", isError: true)
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "browseruse_navigate":
            return "Navigate (use): \(call.arguments["url"]?.stringValue ?? "URL")"
        case "browseruse_click":
            if let i = call.arguments["index"]?.intValue { return "Click [\(i)]" }
            if let x = call.arguments["coordinate_x"]?.intValue,
               let y = call.arguments["coordinate_y"]?.intValue { return "Click at (\(x), \(y))" }
            return "Click"
        case "browseruse_type":
            return "Type \(call.arguments["text"]?.stringValue ?? "") into [\(call.arguments["index"]?.intValue ?? -1)]"
        case "browseruse_get_dom":
            return "Read DOM"
        case "browseruse_screenshot":
            return "Capture screenshot"
        case "browseruse_evaluate":
            return "Evaluate JavaScript"
        default:
            return call.name
        }
    }

    /// Mark mutating tools as `isReadOnly = false` so the router's
    /// authoritative-mutation escalation path fires for them.
    /// PORT_PLAN §4 — every action's `isMutating` flag drives this.
    func isReadOnly(_ toolName: String) -> Bool {
        guard let action = registry.action(named: toolName) else { return false }
        return !action.isMutating
    }

    /// Per the project guardrails "Adding a New Tool" rule 7: provider opts in to
    /// authoritative mutation reporting so the router escalates `.auto`
    /// permission-matrix matches to `.confirm` for mutating actions. Returns
    /// `true` only for actions whose `RegisteredAction.isMutating` is `true`,
    /// so read-only tools (get_dom, screenshot, scroll, …) keep their `.auto`
    /// matrix level even though they're authoritative-mutation-aware.
    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        registry.action(named: toolName)?.isMutating == true
    }
}
