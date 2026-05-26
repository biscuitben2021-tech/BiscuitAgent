// SOURCE: browser_use/tools/service.py
//
// Swift port of browser-use's Tools service registrations. Each action's
// handler routes through BrowserUseController.handle(_:) which dispatches
// the corresponding BrowserUseEvent. This keeps the action surface and
// the controller dispatch in one place.
//
// NOTE: actions intentionally NOT ported in this round (per BROWSER_USE_PORT_PLAN.md §4):
//   - extract / search       — depend on browser-use's INTERNAL LLM. Biscuits
//                              has its own AssistantService for extraction.
//   - done / structured_output — browser-use agent-loop signaling. Biscuits
//                              has its own loop termination + verify_completion.
//   - save_as_pdf            — depends on Chromium's Page.printToPDF; defer.
//   - write_file / replace_file / read_file — Biscuits has VMFilesApp.
//
// Tool names are namespaced `browseruse_*` (BROWSER_USE_PORT_PLAN.md §6). The MCP-tool
// surface published from VMBrowserUseApp.toolDefinitions(format:) is
// authored separately via MCPToolHelper; this file only owns the
// action handlers.
import Foundation

@MainActor
enum BrowserUseTools {

    /// Build a fresh registry pre-populated with every browseruse_* action.
    static func makeRegistry(controller: BrowserUseController) -> BrowserUseActionRegistry {
        let r = BrowserUseActionRegistry()

        // helpers that read parameter values defensively
        func str(_ args: [String: ToolValue], _ key: String) -> String? {
            args[key]?.stringValue
        }
        func int(_ args: [String: ToolValue], _ key: String) -> Int? {
            args[key]?.intValue
        }
        func bool(_ args: [String: ToolValue], _ key: String, default fallback: Bool) -> Bool {
            args[key]?.boolValue ?? fallback
        }
        func double(_ args: [String: ToolValue], _ key: String, default fallback: Double) -> Double {
            args[key]?.doubleValue ?? fallback
        }

        // navigate
        r.register(RegisteredAction(
            name: "browseruse_navigate",
            description: "Navigate the active (or new) tab to a URL. URL is re-validated for SSRF on every redirect. Returns the destination URL and tab id.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "url": MCPToolHelper.stringProp("Full URL to load (http or https only)"),
                "new_tab": MCPToolHelper.boolProp("If true, open in a new tab. Default: false")
            ], required: ["url"]),
            isMutating: true,
            handler: { args in
                guard let url = str(args, "url") else { throw BrowserUseError.urlInvalid("(missing url)") }
                let newTab = bool(args, "new_tab", default: false)
                return try await controller.handle(.navigate(url: url, newTab: newTab))
            }
        ))

        // back / forward / refresh / wait
        r.register(RegisteredAction(
            name: "browseruse_back",
            description: "Navigate the active tab to the previous page in history.",
            parameterSchema: MCPToolHelper.schema(properties: [:]),
            isMutating: false,
            handler: { _ in try await controller.handle(.goBack) }
        ))
        r.register(RegisteredAction(
            name: "browseruse_forward",
            description: "Navigate the active tab forward in history.",
            parameterSchema: MCPToolHelper.schema(properties: [:]),
            isMutating: false,
            handler: { _ in try await controller.handle(.goForward) }
        ))
        r.register(RegisteredAction(
            name: "browseruse_refresh",
            description: "Reload the active tab.",
            parameterSchema: MCPToolHelper.schema(properties: [:]),
            isMutating: false,
            handler: { _ in try await controller.handle(.refresh) }
        ))
        r.register(RegisteredAction(
            name: "browseruse_wait",
            description: "Sleep for `seconds` (max 30). Use sparingly — usually waitForReadyState is what you want, which the click/navigate handlers run automatically.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "seconds": MCPToolHelper.numberProp("Seconds to wait (clamped to 30, fractional allowed)")
            ], required: ["seconds"]),
            isMutating: false,
            handler: { args in
                let seconds = double(args, "seconds", default: 1.0)
                return try await controller.handle(.wait(seconds: seconds))
            }
        ))

        // tabs
        r.register(RegisteredAction(
            name: "browseruse_tabs",
            description: "List currently-open tabs as JSON: tabId, url, title.",
            parameterSchema: MCPToolHelper.schema(properties: [:]),
            isMutating: false,
            handler: { _ in
                let infos = controller.session.tabInfos()
                let arr: [[String: Any]] = infos.map { ti in
                    return [
                        "tab_id": ti.tabId,
                        "url": ti.url,
                        "title": ti.title,
                        "active": ti.tabId == controller.session.activeTabId
                    ]
                }
                let data = try JSONSerialization.data(withJSONObject: arr, options: [.prettyPrinted, .sortedKeys])
                return String(data: data, encoding: .utf8) ?? "[]"
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_switch_tab",
            description: "Make `tab_id` the active tab.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "tab_id": MCPToolHelper.stringProp("Tab id from browseruse_tabs")
            ], required: ["tab_id"]),
            isMutating: false,
            handler: { args in
                guard let tabId = str(args, "tab_id") else { throw BrowserUseError.tabNotFound("(missing tab_id)") }
                return try await controller.handle(.switchTab(tabId: tabId))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_close_tab",
            description: "Close the named tab.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "tab_id": MCPToolHelper.stringProp("Tab id from browseruse_tabs")
            ], required: ["tab_id"]),
            isMutating: true,
            handler: { args in
                guard let tabId = str(args, "tab_id") else { throw BrowserUseError.tabNotFound("(missing tab_id)") }
                return try await controller.handle(.closeTab(tabId: tabId))
            }
        ))

        // get_dom + screenshot + browser_state
        r.register(RegisteredAction(
            name: "browseruse_get_dom",
            description: "Walk the active tab's DOM and return an indexed list of interactive elements. Each element gets a stable [agentIndex] reference the agent uses with browseruse_click / browseruse_type / etc.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "include_screenshot": MCPToolHelper.boolProp("If true, also include a base64 viewport screenshot")
            ]),
            isMutating: false,
            handler: { args in
                let withShot = bool(args, "include_screenshot", default: false)
                return try await controller.handle(.browserStateRequest(includeScreenshot: withShot))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_screenshot",
            description: "Take a screenshot of the active tab. Returns a base64-encoded PNG.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "full_page": MCPToolHelper.boolProp("If true, capture the entire scrollable page. Default: false (viewport only)")
            ]),
            isMutating: false,
            handler: { args in
                let full = bool(args, "full_page", default: false)
                return try await controller.handle(.screenshot(fullPage: full))
            }
        ))

        // click / clickCoordinate / type / sendKeys
        r.register(RegisteredAction(
            name: "browseruse_click",
            description: "Click an element by agent index from the latest browseruse_get_dom. Provide `index` for an indexed click, or `coordinate_x` and `coordinate_y` for a coordinate-based click.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "index": MCPToolHelper.intProp("Agent index of the element to click (from browseruse_get_dom)"),
                "coordinate_x": MCPToolHelper.intProp("X coordinate (alternative to index)"),
                "coordinate_y": MCPToolHelper.intProp("Y coordinate (alternative to index)")
            ]),
            isMutating: true,
            handler: { args in
                if let i = int(args, "index") {
                    return try await controller.handle(.clickIndex(index: i))
                }
                if let x = int(args, "coordinate_x"), let y = int(args, "coordinate_y") {
                    return try await controller.handle(.clickCoordinate(x: x, y: y))
                }
                throw BrowserUseError.javascriptFailed(
                    "browseruse_click requires either `index` (from browseruse_get_dom) or both `coordinate_x` and `coordinate_y`"
                )
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_type",
            description: "Type text into an element by agent index. If `clear` is true (default), the existing value is replaced.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "index": MCPToolHelper.intProp("Agent index of the input/textarea/contenteditable to type into"),
                "text": MCPToolHelper.stringProp("Text to type"),
                "clear": MCPToolHelper.boolProp("If true, clear existing value first. Default: true")
            ], required: ["index", "text"]),
            isMutating: true,
            handler: { args in
                guard let i = int(args, "index"), let text = str(args, "text") else { throw BrowserUseError.invalidIndex(-1) }
                let clear = bool(args, "clear", default: true)
                return try await controller.handle(.typeText(index: i, text: text, clear: clear))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_send_keys",
            description: "Dispatch a single key to the focused element. Examples: 'Enter', 'Escape', 'Tab', single chars 'a'.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "keys": MCPToolHelper.stringProp("Key name or single character")
            ], required: ["keys"]),
            isMutating: true,
            handler: { args in
                guard let keys = str(args, "keys") else { throw BrowserUseError.javascriptFailed("missing keys") }
                return try await controller.handle(.sendKeys(keys: keys))
            }
        ))

        // scroll / find_text / find_elements / search_page / dropdown
        r.register(RegisteredAction(
            name: "browseruse_scroll",
            description: "Scroll the page (or an indexed scrollable element). Vertical only in this round.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "down": MCPToolHelper.boolProp("If true, scroll down; otherwise up. Default: true"),
                "pages": MCPToolHelper.intProp("Number of viewport heights to scroll. Default: 1"),
                "index": MCPToolHelper.intProp("Optional agent index of a scrollable element")
            ]),
            isMutating: false,
            handler: { args in
                let down = bool(args, "down", default: true)
                let pages = double(args, "pages", default: 1.0)
                let idx = int(args, "index")
                return try await controller.handle(.scroll(down: down, pages: pages, index: idx))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_find_text",
            description: "Scroll to the first occurrence of `text` on the page (case-insensitive substring match).",
            parameterSchema: MCPToolHelper.schema(properties: [
                "text": MCPToolHelper.stringProp("Substring to scroll to")
            ], required: ["text"]),
            isMutating: false,
            handler: { args in
                guard let text = str(args, "text") else { throw BrowserUseError.javascriptFailed("missing text") }
                return try await controller.handle(.scrollToText(text: text))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_find_elements",
            description: "Run a CSS selector against the page and return matching elements with their `agentIndex` (if interactive), tag, text, and selected attributes.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "selector": MCPToolHelper.stringProp("CSS selector — e.g. 'a.menu-item', 'input[type=email]'"),
                "max_results": MCPToolHelper.intProp("Cap on returned elements (default 25)"),
                "include_text": MCPToolHelper.boolProp("If true, include each element's visible text"),
                "attributes": MCPToolHelper.stringProp("Optional comma-separated attribute names to capture")
            ], required: ["selector"]),
            isMutating: false,
            handler: { args in
                guard let selector = str(args, "selector") else { throw BrowserUseError.javascriptFailed("missing selector") }
                let maxResults = int(args, "max_results") ?? 25
                let includeText = bool(args, "include_text", default: true)
                let attrs = str(args, "attributes")
                return try await controller.findElements(selector: selector, maxResults: maxResults, includeText: includeText, attributes: attrs)
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_search_page",
            description: "Search visible page text for a pattern. Returns matching snippets with surrounding context.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "pattern": MCPToolHelper.stringProp("Search pattern"),
                "regex": MCPToolHelper.boolProp("Treat pattern as a JS regex. Default: false (substring)"),
                "case_sensitive": MCPToolHelper.boolProp("Default: false"),
                "context_chars": MCPToolHelper.intProp("Characters of context around each match. Default: 60"),
                "max_results": MCPToolHelper.intProp("Cap on returned matches. Default: 20")
            ], required: ["pattern"]),
            isMutating: false,
            handler: { args in
                guard let pattern = str(args, "pattern") else { throw BrowserUseError.javascriptFailed("missing pattern") }
                let regex = bool(args, "regex", default: false)
                let caseSensitive = bool(args, "case_sensitive", default: false)
                let ctx = int(args, "context_chars") ?? 60
                let maxResults = int(args, "max_results") ?? 20
                return try await controller.searchPage(pattern: pattern, regex: regex, caseSensitive: caseSensitive, contextChars: ctx, maxResults: maxResults)
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_dropdown_options",
            description: "Read the options of a `<select>` element by agent index.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "index": MCPToolHelper.intProp("Agent index of the <select>")
            ], required: ["index"]),
            isMutating: false,
            handler: { args in
                guard let i = int(args, "index") else { throw BrowserUseError.invalidIndex(-1) }
                return try await controller.handle(.getDropdownOptions(index: i))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_select_dropdown",
            description: "Select an option in a `<select>` by visible text.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "index": MCPToolHelper.intProp("Agent index of the <select>"),
                "text": MCPToolHelper.stringProp("Visible text of the option to select")
            ], required: ["index", "text"]),
            isMutating: true,
            handler: { args in
                guard let i = int(args, "index"), let text = str(args, "text") else { throw BrowserUseError.invalidIndex(-1) }
                return try await controller.handle(.selectDropdownOption(index: i, text: text))
            }
        ))

        // upload_file (round 1 stub) + evaluate
        r.register(RegisteredAction(
            name: "browseruse_upload_file",
            description: "Upload a workspace file to a file-input element. (Round 1: stub — WKWebView restricts programmatic file-input population.)",
            parameterSchema: MCPToolHelper.schema(properties: [
                "index": MCPToolHelper.intProp("Agent index of the <input type=\"file\">"),
                "path": MCPToolHelper.stringProp("Workspace-contained path to the file to upload")
            ], required: ["index", "path"]),
            isMutating: true,
            handler: { args in
                guard let i = int(args, "index"), let path = str(args, "path") else { throw BrowserUseError.uploadFailed("missing args") }
                return try await controller.handle(.uploadFile(index: i, path: path))
            }
        ))
        r.register(RegisteredAction(
            name: "browseruse_evaluate",
            description: "Evaluate arbitrary JavaScript in the active tab. Returns a JSON-stringified result. SECURITY: this is a powerful primitive — the permission matrix gates it as restricted.",
            parameterSchema: MCPToolHelper.schema(properties: [
                "code": MCPToolHelper.stringProp("JavaScript expression or IIFE to evaluate")
            ], required: ["code"]),
            isMutating: true,
            handler: { args in
                guard let code = str(args, "code") else { throw BrowserUseError.javascriptFailed("missing code") }
                return try await controller.handle(.evaluate(code: code))
            }
        ))

        return r
    }
}
