import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// Tool provider that exposes the user's real macOS via the Accessibility API
/// and AppleScript. Every tool is gated by `HostControlService.isAllowed`
/// (per-bundle allowlist) so the user always opts in once per session per app.
@MainActor
final class HostControlToolProvider: ObservableObject, VMAppToolProvider {
    let appID = "host_control"
    var providedToolNames: [String] {
        [
            "host_list_apps",
            "host_list_windows",
            "host_read_window",
            "host_click",
            "host_type",
            "host_applescript",
            "host_open_url",
            "host_open_file"
        ]
    }

    private let service: HostControlService

    init(service: HostControlService) {
        self.service = service
    }

    // MARK: Tool definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(
                name: "host_list_apps",
                description: "List the user's currently running native macOS applications. Returns bundle ID, name, PID, and whether the app is frontmost. Use this to discover which apps the user has open before driving them.",
                schema: MCPToolHelper.schema(properties: [:], required: []),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_list_windows",
                description: "List native macOS windows for one app (or every app if `app` is omitted). Returns a window ID, title, and frame. The window ID is required by host_read_window and host_click. Pass `app` as a bundle ID like 'com.apple.mail' or the user-visible name.",
                schema: MCPToolHelper.schema(properties: [
                    "app": MCPToolHelper.stringProp("Bundle ID or human name of the app. Optional — lists every app's windows if omitted.")
                ], required: []),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_read_window",
                description: "Dump the Accessibility tree of a native macOS window as a flat outline. Each row has a `path` index ('0/2/1') that host_click accepts. Use this to find the button, link, or text field you need to interact with.",
                schema: MCPToolHelper.schema(properties: [
                    "windowID": MCPToolHelper.stringProp("Window ID returned by host_list_windows.")
                ], required: ["windowID"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_click",
                description: "Click an element inside a native macOS window. Pass the windowID from host_list_windows and the element_path from host_read_window. Tries the AX press action first, then a synthetic mouse click as a fallback.",
                schema: MCPToolHelper.schema(properties: [
                    "windowID": MCPToolHelper.stringProp("Window ID returned by host_list_windows."),
                    "element_path": MCPToolHelper.stringProp("Index path of the AX element to click (e.g. '0/2/1'), from host_read_window.")
                ], required: ["windowID", "element_path"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_type",
                description: "Type text via synthesized keyboard events into whatever app is currently FRONTMOST on the user's Mac. host_click usually brings the target window forward, but if Biscuits' own window remains frontmost when host_type fires, the keystrokes land in Biscuits — not the target app — and the call will be rejected because Biscuits itself is not in the host-control allowlist. Use host_click first, and prefer apps that focus their text field when clicked.",
                schema: MCPToolHelper.schema(properties: [
                    "text": MCPToolHelper.stringProp("Text to type into the focused field of the currently frontmost app.")
                ], required: ["text"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_applescript",
                description: "Run an AppleScript on the user's Mac and return its stdout. Use this for tasks the Accessibility API can't reach: reading from Notes/Calendar/Mail/Reminders, controlling Music/Logic Pro, scripting iWork. Each app target may prompt the user for Automation permission on first use.",
                schema: MCPToolHelper.schema(properties: [
                    "script": MCPToolHelper.stringProp("AppleScript source code to run. The script's final value is returned as text.")
                ], required: ["script"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_open_url",
                description: "Open a URL in the user's default browser on macOS. Only http and https schemes are accepted — other schemes (mailto:, file:, ssh:, etc.) are rejected so the agent cannot invoke arbitrary URL handlers on the user's Mac.",
                schema: MCPToolHelper.schema(properties: [
                    "url": MCPToolHelper.stringProp("Absolute URL to open. Must use http:// or https://; other schemes are rejected.")
                ], required: ["url"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "host_open_file",
                description: "Open a file on the user's Mac with its default application. Use absolute paths or paths starting with ~.",
                schema: MCPToolHelper.schema(properties: [
                    "path": MCPToolHelper.stringProp("Absolute file path on the user's Mac (tilde expansion is supported).")
                ], required: ["path"]),
                format: format
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // Reads only — every other host control tool either drives input or
        // changes external app state and goes through the confirm tier.
        ["host_list_apps", "host_list_windows", "host_read_window"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "host_list_apps":    return "Listing your macOS apps"
        case "host_list_windows": return "Listing macOS windows"
        case "host_read_window":  return "Reading window contents"
        case "host_click":        return "Clicking in your Mac"
        case "host_type":         return "Typing on your Mac"
        case "host_applescript":  return "Running an AppleScript"
        case "host_open_url":     return "Opening a URL on your Mac"
        case "host_open_file":    return "Opening a file on your Mac"
        default: return call.name
        }
    }

    // MARK: Execute

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        // Per-app allowlist check (every tool except the global lister and AX
        // permission-check). The agent must request approval via the regular
        // permission flow before getting here, AND the bundle ID must be in
        // the per-app allowlist (set by the approval dialog).
        switch call.name {
        case "host_list_apps":
            return executeListApps(call)

        case "host_list_windows":
            return executeListWindows(call)

        case "host_read_window":
            return await executeReadWindow(call)

        case "host_click":
            return await executeClick(call)

        case "host_type":
            return await executeType(call)

        case "host_applescript":
            return executeAppleScript(call)

        case "host_open_url":
            return executeOpenURL(call)

        case "host_open_file":
            return executeOpenFile(call)

        default:
            return ToolResultPayload(toolCallID: call.id, content: "Unknown host control tool: \(call.name)", isError: true)
        }
    }

    // MARK: Executors

    private func executeListApps(_ call: ToolCall) -> ToolResultPayload {
        let apps = service.listApps()
        let lines = apps.prefix(80).map { "\($0.name) — \($0.bundleID) (pid \($0.pid))\($0.isActive ? " [frontmost]" : "")" }
        let body = lines.joined(separator: "\n")
        return ToolResultPayload(toolCallID: call.id, content: body.isEmpty ? "No regular apps running." : body)
    }

    private func executeListWindows(_ call: ToolCall) -> ToolResultPayload {
        // Permission gate: must be granted at least once.
        if !service.ensureAXPermission(prompt: true) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Accessibility permission has not been granted yet. Open System Settings → Privacy & Security → Accessibility and enable Biscuits, then retry.",
                isError: true
            )
        }

        let appQuery = call.arguments["app"]?.stringValue
        // Resolve a human name like "Mail" to the bundle ID, otherwise pass through.
        let bundleID = appQuery.flatMap { resolveBundleID(query: $0) }

        if let bid = bundleID, !service.isAllowed(bid) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Host control for \(bid) has not been approved. The user must approve this app in Settings → Host Control → Add app… (or accept the in-app prompt the next time the agent reaches for it) before host_list_windows can read its windows.",
                isError: true
            )
        }

        do {
            // BUG FIX (allowlist bypass): when `app` is omitted, iterate
            // ONLY approved bundle IDs so un-approved apps' AX subtrees are
            // never touched. The previous implementation called
            // `listWindows(bundleID: nil)` which enumerates every running
            // app's windows, then filtered the result — by which point the
            // window titles (which can carry sensitive data: chat names,
            // document names, browser tab URLs) had already been read into
            // memory. Iterating the allowlist directly keeps un-approved
            // app AX trees untouched.
            let filteredWindows: [HostWindow]
            if bundleID == nil {
                let approved = service.persistentAllowedBundleIDs
                    .union(service.allowedBundleIDs)
                if approved.isEmpty {
                    return ToolResultPayload(
                        toolCallID: call.id,
                        content: "No host-control apps approved yet. Pass `app` with a bundle ID or human name, or approve the target app in Settings → Host Control → Add app…",
                        isError: true
                    )
                }
                var collected: [HostWindow] = []
                for bid in approved {
                    if let windows = try? service.listWindows(bundleID: bid) {
                        collected.append(contentsOf: windows)
                    }
                }
                filteredWindows = collected
                if filteredWindows.isEmpty {
                    return ToolResultPayload(
                        toolCallID: call.id,
                        content: "No approved host-control apps have windows open. Pass `app` with a bundle ID or human name, or approve the target app in Settings → Host Control → Add app…",
                        isError: true
                    )
                }
            } else {
                filteredWindows = try service.listWindows(bundleID: bundleID)
            }
            if filteredWindows.isEmpty {
                return ToolResultPayload(toolCallID: call.id, content: "No windows found.")
            }
            let lines = filteredWindows.prefix(60).map { w in
                "\(w.id) — [\(w.appName)] \(w.title.isEmpty ? "(no title)" : w.title)  \(Int(w.frame.width))×\(Int(w.frame.height))"
            }
            return ToolResultPayload(toolCallID: call.id, content: lines.joined(separator: "\n"))
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Host control error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeReadWindow(_ call: ToolCall) async -> ToolResultPayload {
        guard let windowID = call.arguments["windowID"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required parameter: windowID", isError: true)
        }

        // Resolve owning app to gate against the allowlist before any AX dump.
        guard let bid = bundleIDForWindow(windowID) else {
            return ToolResultPayload(toolCallID: call.id, content: "Could not resolve owning app for window \(windowID). The PID prefix may be stale — call host_list_windows again to refresh.", isError: true)
        }
        if !service.isAllowed(bid) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Host control for \(bid) is not approved. The user must approve this app in Settings → Host Control → Add app… (or accept the in-app prompt the next time the agent reaches for it) before host_read_window can read its window.",
                isError: true
            )
        }

        let window: HostWindow?
        do {
            window = try service.listWindows(bundleID: bid).first(where: { $0.id == windowID })
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Host control error: \(error.localizedDescription)", isError: true)
        }

        return await service.withActivity(window: window) {
            do {
                let nodes = try service.readWindow(windowID: windowID)
                let lines = nodes.map { node in
                    let indent = String(repeating: "  ", count: node.depth)
                    let titlePart = node.title.map { " \"\($0)\"" } ?? ""
                    let valuePart = node.value.map { " = \"\($0)\"" } ?? ""
                    let click = node.isClickable ? " [clickable]" : ""
                    return "\(indent)[\(node.path)] \(node.role)\(titlePart)\(valuePart)\(click)"
                }
                let body = lines.joined(separator: "\n")
                let truncated = body.count > 6000 ? String(body.prefix(6000)) + "\n…(truncated)" : body
                return ToolResultPayload(toolCallID: call.id, content: truncated)
            } catch {
                return ToolResultPayload(toolCallID: call.id, content: "Host control error: \(error.localizedDescription)", isError: true)
            }
        }
    }

    private func executeClick(_ call: ToolCall) async -> ToolResultPayload {
        guard let windowID = call.arguments["windowID"]?.stringValue,
              let path = call.arguments["element_path"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing windowID or element_path", isError: true)
        }
        guard let bid = bundleIDForWindow(windowID) else {
            return ToolResultPayload(toolCallID: call.id, content: "Could not resolve owning app for window \(windowID). The PID prefix may be stale — call host_list_windows again to refresh.", isError: true)
        }
        if !service.isAllowed(bid) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Host control for \(bid) is not approved. The user must approve this app in Settings → Host Control → Add app… before host_click can drive its windows.",
                isError: true
            )
        }
        do {
            try await service.click(windowID: windowID, elementPath: path)
            return ToolResultPayload(toolCallID: call.id, content: "Clicked \(path) in window \(windowID).")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Click failed: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeType(_ call: ToolCall) async -> ToolResultPayload {
        guard let text = call.arguments["text"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'text'", isError: true)
        }
        // host_type drives the focused field — gate it against the frontmost app
        // so the agent can't sneak input into a window the user never approved.
        // Note: synthetic typing goes to whichever app is FRONTMOST at fire
        // time, not the app whose window we last clicked. If Biscuits itself
        // is still frontmost (e.g. host_click landed but didn't activate the
        // target), this gate will reject because `com.biscuits` is not in
        // the allowlist. The agent should call host_click first AND ensure
        // the target window becomes frontmost before host_type fires.
        var frontDescription = ""
        #if canImport(AppKit)
        let front = NSWorkspace.shared.frontmostApplication
        let frontBID = front?.bundleIdentifier
        let frontName = front?.localizedName ?? frontBID ?? "unknown"
        frontDescription = frontName
        if let bid = frontBID, !service.isAllowed(bid) {
            // Distinguish Biscuits-as-frontmost from "user has a window from a
            // not-approved third-party app focused", because the remedy is
            // different: in the first case the agent needs to bring the target
            // app to front first; in the second the user needs to approve the
            // app it just landed in.
            let isSelf = Bundle.main.bundleIdentifier == bid
            let remedy = isSelf
                ? "The frontmost app is still Biscuits itself — synthetic typing will land in Biscuits, not your target. Call host_click (which raises the target window) or have the user click into the target window before retrying host_type."
                : "The user must approve \(frontName) (\(bid)) in Settings → Host Control → Add app… before host_type can deliver keystrokes there. Synthetic typing goes to whichever app is currently frontmost — not necessarily the one host_click last touched."
            return ToolResultPayload(toolCallID: call.id, content: remedy, isError: true)
        }
        #endif
        do {
            try await service.typeText(text)
            let where_ = frontDescription.isEmpty ? "" : " into \(frontDescription)"
            return ToolResultPayload(toolCallID: call.id, content: "Typed \(text.count) character\(text.count == 1 ? "" : "s")\(where_).")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Type failed: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeAppleScript(_ call: ToolCall) -> ToolResultPayload {
        guard let script = call.arguments["script"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'script'", isError: true)
        }
        // AppleScript is gated by the OS Automation prompt per target app, but
        // we also require an explicit blanket allow on `applescript` so the
        // user has one place to revoke scripting access. The synthetic
        // bundleID `applescript` is approved through the same dialog.
        if !service.isAllowed("applescript") {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "AppleScript execution is not approved. The user must open Settings → Host Control → Add app… and toggle the 'AppleScript execution' switch on (it lives at the top of that sheet) before host_applescript can run. Each individual target app may also prompt the OS Automation permission dialog on first reach.",
                isError: true
            )
        }
        do {
            let output = try service.runAppleScript(script)
            let truncated = output.count > 6000 ? String(output.prefix(6000)) + "\n…(truncated)" : output
            return ToolResultPayload(toolCallID: call.id, content: truncated.isEmpty ? "(no output)" : truncated)
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: error.localizedDescription, isError: true)
        }
    }

    private func executeOpenURL(_ call: ToolCall) -> ToolResultPayload {
        guard let url = call.arguments["url"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'url'", isError: true)
        }
        do {
            try service.openURL(url)
            return ToolResultPayload(toolCallID: call.id, content: "Opened \(url) in the default browser.")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: error.localizedDescription, isError: true)
        }
    }

    private func executeOpenFile(_ call: ToolCall) -> ToolResultPayload {
        guard let path = call.arguments["path"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'path'", isError: true)
        }
        do {
            try service.openFile(path)
            return ToolResultPayload(toolCallID: call.id, content: "Opened \(path).")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: error.localizedDescription, isError: true)
        }
    }

    // MARK: Helpers

    /// Resolve a user-supplied app query to a bundle ID. Accepts either a
    /// bundle ID directly or a localized name like "Mail" / "Notes".
    private func resolveBundleID(query: String) -> String? {
        #if canImport(AppKit)
        if query.contains(".") {
            // Probably already a bundle ID.
            return query
        }
        let lower = query.lowercased()
        return NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName?.lowercased() == lower) && $0.bundleIdentifier != nil
        })?.bundleIdentifier
        #else
        return nil
        #endif
    }

    /// Look up the bundle ID that owns a given window ID by parsing the
    /// `<pid>:<idx>` prefix and consulting NSRunningApplication.
    private func bundleIDForWindow(_ windowID: String) -> String? {
        #if canImport(AppKit)
        let parts = windowID.split(separator: ":")
        guard parts.count == 2, let pid = pid_t(parts[0]) else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        #else
        return nil
        #endif
    }
}
