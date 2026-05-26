// SOURCE: browser_use/browser/views.py
//
// Swift mirrors of the data classes browser-use ships in `browser/views.py`.
// browser-use uses Pydantic models there; we use plain `Sendable, Codable,
// Equatable` value types — the wire format is identical. Each type maps 1:1
// to its Python counterpart.
import Foundation

/// Identity of one tab inside a `BrowserUseSession`. browser-use's `TabInfo`
/// keys tabs by `target_id` (CDP attached-target identifier); WebKit doesn't
/// expose a CDP target ID, so we mint a UUID per tab and use that as the
/// session-local handle. Persisted to JSON so replay can resolve tab handles
/// produced in earlier turns.
// BUG FIX: conform to Identifiable so SwiftUI ForEach over `session.tabInfos()`
// gets a stable, unique identity (tabId is a UUID per tab). Without this any
// ForEach must spell out `id: \.tabId` or fall back to `\.self`, and a
// fallback to `\.self` makes title/url changes invalidate identity and rebuild
// every WKWebView host on the strip.
struct TabInfo: Sendable, Codable, Equatable, Identifiable {
    var id: String { tabId }
    /// Session-local UUID string assigned when the tab was created.
    let tabId: String
    let url: String
    let title: String
    /// `tabId` of the tab that opened this one (e.g. window.open caller).
    /// `nil` for the initial tab.
    let parentTabId: String?
}

/// Viewport + page geometry shipped with every `BrowserStateSummary`. The LLM
/// uses `pixelsAbove` / `pixelsBelow` to know how much it can scroll without
/// running off either end. Mirrors `browser_use.browser.views.PageInfo`.
struct PageInfo: Sendable, Codable, Equatable {
    let viewportWidth: Int
    let viewportHeight: Int
    let pageWidth: Int
    let pageHeight: Int
    let scrollX: Int
    let scrollY: Int
    let pixelsAbove: Int
    let pixelsBelow: Int
    let pixelsLeft: Int
    let pixelsRight: Int
}

/// One outstanding network request seen by the page. browser-use surfaces
/// these so the LLM can know "the page is still loading data, wait before
/// extracting." The WebKit port currently emits an empty list — WKWebView
/// does not expose per-request timing — but the field exists so the wire
/// format stays compatible. Future enhancement: tap `WKNavigationDelegate`
/// + `WKWebView.navigationStartTime` for partial coverage.
struct NetworkRequest: Sendable, Codable, Equatable {
    let url: String
    let method: String
    let resourceType: String
    let loadingDurationMs: Int

    // NOTE: parameter order reordered for Swift call-site readability (url, method, resourceType, loadingDurationMs vs upstream url, method, loading_duration_ms, resource_type).
    init(url: String, method: String = "GET", resourceType: String, loadingDurationMs: Int = 0) {
        self.url = url
        self.method = method
        self.resourceType = resourceType
        self.loadingDurationMs = loadingDurationMs
    }
}

/// Pagination control detected on the page (next, prev, page-number buttons).
/// browser-use's pagination detector emits these so the agent can step through
/// search-result pages without re-discovering the controls each turn.
struct PaginationButton: Sendable, Codable, Equatable {
    enum ButtonType: String, Sendable, Codable {
        case next
        case prev
        case first
        case last
        case pageNumber
    }

    let buttonType: ButtonType
    let backendNodeId: Int
    let text: String
    let selector: String?
    let isDisabled: Bool
}

/// The complete shippable browser state the LLM sees on a `browseruse_get_dom`
/// call. Mirrors `browser_use.browser.views.BrowserStateSummary`.
// NOTE: drops upstream is_pdf_viewer / recent_events / closed_popup_messages. Adds activeTabId (Swift-port — upstream tracks active via target_id elsewhere). is_pdf_viewer is load-bearing for "skip DOM walker on PDFs"; deferred to round 2.
struct BrowserStateSummary: Sendable, Codable, Equatable {
    let domState: SerializedDOMState
    let url: String
    let title: String
    let tabs: [TabInfo]
    let activeTabId: String?
    let pageInfo: PageInfo
    let pendingNetworkRequests: [NetworkRequest]
    let paginationButtons: [PaginationButton]
    /// Errors encountered building this snapshot (DOM walk failures, JS errors).
    /// Surfacing them lets the LLM degrade gracefully — it still gets the
    /// best-effort tree but knows the snapshot is partial.
    let browserErrors: [String]
    /// Optional base64 PNG of the viewport when the caller asked for it via
    /// `browser_state_request(includeScreenshot: true)`. Default `nil` keeps
    /// state-snapshots cheap — most LLM calls do not need the bytes inline.
    let screenshotBase64: String?
}
