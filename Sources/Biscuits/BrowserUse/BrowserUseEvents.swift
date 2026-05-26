// SOURCE: browser_use/browser/events.py
//
// browser-use defines a typed event class per high-level browser action
// (NavigateEvent, ClickEvent, TypeEvent, ScrollEvent, ...). The runtime
// dispatcher in `browser_use/browser/session.py` matches on event type and
// runs the corresponding handler. Swift's enum-with-associated-values is the
// idiomatic shape for the same dispatch surface — one case per event, the
// associated values carry the event's parameters, and `switch` exhaustivity
// guarantees we don't forget to handle a new case.
//
// Naming follows Swift conventions (camelCase) rather than Python's
// PascalCase event-class names; the controller (next subtask) decodes from
// JSON tool arguments into one of these cases.
import Foundation

enum BrowserUseEvent: Sendable {
    /// Open `url`. If `newTab == true`, navigate inside a freshly-created tab
    /// and switch to it; otherwise replace the active tab's location.
    // NOTE: omits upstream wait_until and timeout_ms — WKWebView's didFinish currently fires on document load only; networkidle parity deferred to round 2. Per-call timeout is profile-driven (profile.navigationTimeoutSeconds).
    case navigate(url: String, newTab: Bool)
    /// Step backward in the active tab's history.
    case goBack
    /// Step forward in the active tab's history.
    case goForward
    /// Reload the active tab.
    case refresh
    /// Activate a previously-opened tab.
    case switchTab(tabId: String)
    /// Close a tab. If it was active, the session activates the prior tab.
    case closeTab(tabId: String)
    /// Click the element at `index` in the most recent DOM snapshot.
    case clickIndex(index: Int)
    /// Click at viewport-relative pixel coordinates. Used for canvas/SVG/
    /// other elements that don't surface as DOM nodes.
    case clickCoordinate(x: Int, y: Int)
    /// Type `text` into the input at `index`. If `clear == true`, blank the
    /// existing value first; otherwise append.
    // NOTE: omits upstream is_sensitive / sensitive_key_name. Sensitive-input redaction is a real downgrade vs upstream; deferred to round 2 alongside controller-side redaction wiring.
    case typeText(index: Int, text: String, clear: Bool)
    /// Send synthetic key events (`Enter`, `Tab`, `Escape`, `Control+a`).
    /// Maps to browser-use's `SendKeysEvent`.
    case sendKeys(keys: String)
    /// Scroll. `pages` is signed multiples of viewport-height; `down=false`
    /// flips the sign. If `index != nil`, scroll the element rather than the
    /// document.
    // NOTE: vertical scroll only — upstream supports up/down/left/right via direction string. Horizontal scroll deferred.
    case scroll(down: Bool, pages: Double, index: Int?)
    /// Search the DOM for `text` and scroll the first match into view.
    case scrollToText(text: String)
    /// Upload a workspace-contained file to the file-input at `index`.
    case uploadFile(index: Int, path: String)
    /// Enumerate the option-list of a `<select>` at `index`.
    case getDropdownOptions(index: Int)
    /// Pick the dropdown option whose visible text matches `text`.
    case selectDropdownOption(index: Int, text: String)
    /// Capture a base64 PNG screenshot. `fullPage == true` paints the full
    /// scroll-extent rather than just the viewport.
    // NOTE: clip parameter omitted — full-page / viewport only in round 1.
    case screenshot(fullPage: Bool)
    /// Build a fresh `BrowserStateSummary`. Setting `includeScreenshot=true`
    /// returns the snapshot inline.
    // NOTE: omits upstream include_dom and include_recent_events — get_dom is always implicit-true in this port; recent_events deferred.
    case browserStateRequest(includeScreenshot: Bool)
    /// Sleep for `seconds`. Used after click+navigate to let the page settle.
    case wait(seconds: Double)
    /// Run arbitrary JavaScript in the active tab. Restricted-tier in the
    /// permission matrix; the controller will refuse without a user unlock.
    case evaluate(code: String)
}
