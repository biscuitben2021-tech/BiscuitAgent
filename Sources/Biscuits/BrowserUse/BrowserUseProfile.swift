// SOURCE: browser_use/browser/profile.py
//
// browser-use's `BrowserProfile` carries dozens of Playwright-launch knobs
// (downloads_dir, args, ignore_https_errors, locale, color_scheme, ...). Most
// of those are Chromium-specific or only meaningful for headed Chromium. The
// agent-relevant subset for the WebKit port is small: which user-agent string
// to advertise, what viewport size to render at, and how long to wait before
// declaring an operation timed out. Everything else is fixed by WKWebView /
// `WKWebsiteDataStore.nonPersistent()` defaults and is intentionally not
// configurable in this port.
import Foundation

/// Profile of operational knobs for a `BrowserUseSession`. Plain `Sendable`
/// value type — every property is a value-type primitive and the whole struct
/// is `let`-initialized and copy-by-value.
struct BrowserUseProfile: Sendable {
    /// User-agent advertised by every WKWebView in this session. Mirrors
    /// `VMBrowserApp.userAgent` so the two browser tools present the same
    /// fingerprint to remote sites and hit the same content paths.
    let userAgent: String

    /// Viewport width in CSS pixels. WKWebView uses this as the host frame
    /// when sized; sites that adapt to viewport (responsive layouts, mobile
    /// vs desktop branches) see this dimension.
    let viewportWidth: Int

    /// Viewport height in CSS pixels.
    let viewportHeight: Int

    /// Default per-action timeout for tool calls that don't otherwise specify
    /// one (e.g. JavaScript evaluations, dropdown enumerations).
    let defaultTimeoutSeconds: Double

    /// Maximum time a single navigation may take before we cancel and throw
    /// `BrowserUseError.timeout`. Bounds `webView.load(_:)` waits.
    let navigationTimeoutSeconds: Double

    /// Whether `browseruse_upload_file` is permitted. Off by default would
    /// be friendlier, but the action is .auto + authoritative-mutation in
    /// the matrix so the user already gets a confirm prompt before the
    /// upload — turning it on here is just admitting the action exists.
    let allowFileUploads: Bool

    /// Whether WKWebView should accept download responses. We never want
    /// the browser to start a download silently — file delivery flows
    /// route through `download_url` / VMFilesApp explicitly. Keep `false`.
    // NOTE: intentionally diverges from upstream default (true) — Biscuits routes downloads through download_url / VMFilesApp explicitly.
    let acceptDownloads: Bool

    init(
        userAgent: String = BrowserUseProfile.defaultUserAgent,
        viewportWidth: Int = 1280,
        viewportHeight: Int = 800,
        defaultTimeoutSeconds: Double = 30,
        navigationTimeoutSeconds: Double = 30,
        allowFileUploads: Bool = true,
        acceptDownloads: Bool = false
    ) {
        self.userAgent = userAgent
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.defaultTimeoutSeconds = defaultTimeoutSeconds
        self.navigationTimeoutSeconds = navigationTimeoutSeconds
        self.allowFileUploads = allowFileUploads
        self.acceptDownloads = acceptDownloads
    }

    /// Mac Safari user-agent. Kept in sync with `VMBrowserApp.userAgent` —
    /// declared as a literal here rather than referencing `VMBrowserApp`
    /// to keep this struct usable from contexts where the existing browser
    /// app is not in scope (and to avoid coupling a value type to a
    /// MainActor class).
    static let defaultUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Safari/605.1.15"

    static let defaultProfile = BrowserUseProfile()
}
