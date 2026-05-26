// SOURCE: browser_use/browser/session.py — `_get_page_info`
//
// browser-use computes PageInfo by reading viewport / scroll values via CDP's
// `Runtime.evaluate`. The WebKit equivalent is `WKWebView.evaluateJavaScript`
// with the same JS expression. This extension lives in its own file rather
// than on `BrowserUseSession` because it's a pure helper on `BrowserUseTab` —
// no session-level state is touched.
import Foundation
@preconcurrency import WebKit

extension BrowserUseTab {
    /// Run a small JS snippet in the active document and return a `PageInfo`
    /// describing the viewport, page geometry, and current scroll offsets.
    ///
    /// Defaults: if any field is missing or non-Int (e.g. `evaluateJavaScript`
    /// returned a partial object because the document hasn't laid out yet),
    /// we substitute the `profile` viewport dimensions for `vw` / `vh` and
    /// zero everywhere else. This keeps the call non-throwing for the common
    /// "snapshot a fresh tab" case where the page hasn't fully loaded.
    @MainActor
    func snapshotPageInfo(profile: BrowserUseProfile) async throws -> PageInfo {
        let js = """
        (function(){
            return {
                vw: window.innerWidth | 0,
                vh: window.innerHeight | 0,
                pw: Math.max(document.documentElement.scrollWidth, document.body ? document.body.scrollWidth : 0) | 0,
                ph: Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0) | 0,
                sx: window.scrollX | 0,
                sy: window.scrollY | 0
            };
        })();
        """
        let result = try await webView.evaluateJavaScript(js)
        guard let dict = result as? [String: Any] else {
            throw BrowserUseError.javascriptFailed("snapshotPageInfo returned non-dict")
        }
        // `evaluateJavaScript` boxes JS numbers as `NSNumber` — read as
        // NSNumber and convert to Int rather than direct `as? Int` so we
        // don't lose values that came back as Double.
        func intField(_ dict: [String: Any], _ key: String, default fallback: Int) -> Int {
            // WKWebView's evaluateJavaScript bridges JS numbers as NSNumber; the
            // intermediate `as? Int` cast on a non-integer-typed NSNumber would
            // return nil even when intValue would succeed, so go straight to NSNumber.
            if let n = dict[key] as? NSNumber { return n.intValue }
            return fallback
        }
        let vw = intField(dict, "vw", default: profile.viewportWidth)
        let vh = intField(dict, "vh", default: profile.viewportHeight)
        let pw = intField(dict, "pw", default: vw)
        let ph = intField(dict, "ph", default: vh)
        let sx = intField(dict, "sx", default: 0)
        let sy = intField(dict, "sy", default: 0)
        return PageInfo(
            viewportWidth: vw,
            viewportHeight: vh,
            pageWidth: pw,
            pageHeight: ph,
            scrollX: sx,
            scrollY: sy,
            pixelsAbove: sy,
            pixelsBelow: max(0, ph - vh - sy),
            pixelsLeft: sx,
            pixelsRight: max(0, pw - vw - sx)
        )
    }
}
