// SOURCE: browser_use/tools/service.py
//
// browser-use's `Tools` class composes the action registry with the browser
// session and emits events for each agent action. Our Swift port collapses
// the registry-and-handlers split into a single dispatcher: `handle(_:)`
// matches on the `BrowserUseEvent` enum and runs the corresponding sequence
// of `BrowserUseSession` / `BrowserUseDOMService` calls. The event enum is
// the typed contract; `BrowserUseTools` (next subtask) is the small
// translator that turns MCP `ToolCall` payloads into one of these cases.
//
// The controller caches the most-recent SerializedDOMState per tab so the
// agent doesn't need to re-call get_dom before every indexed action. Cache
// is invalidated on navigation completion (we drop the entry whenever a
// tab's location changes) and refreshed after click/type so subsequent
// indexed calls see the updated DOM. The cache is best-effort: a stale
// snapshot only costs us one extra walker run because click/type re-snapshot
// after success.
import Foundation
import AppKit
@preconcurrency import WebKit

@MainActor
final class BrowserUseController {
    let session: BrowserUseSession
    let domService: BrowserUseDOMService
    let profile: BrowserUseProfile

    /// Cache of the most-recent SerializedDOMState per tab. Used by index-
    /// based actions (click, input, scroll, etc.) so the agent doesn't have
    /// to re-call get_dom before every action. Keyed by tabId; dropped on
    /// navigation completion and explicitly cleared on close/back/forward.
    /// BUG FIX (HIGH): periodically pruned of stale entries for tabs closed
    /// via the UI (which bypass handleCloseTab).
    private var lastSnapshotByTab: [String: SerializedDOMState] = [:]

    /// Remove cache entries for tabs that no longer exist in the session.
    /// Called at the start of getState so leaked entries from UI-closed tabs
    /// don't accumulate unboundedly.
    private func pruneSnapshotCache() {
        let liveTabIDs = Set(session.tabInfos().map(\.tabId))
        for key in lastSnapshotByTab.keys where !liveTabIDs.contains(key) {
            lastSnapshotByTab.removeValue(forKey: key)
        }
    }

    init(
        session: BrowserUseSession,
        domService: BrowserUseDOMService,
        profile: BrowserUseProfile = .defaultProfile
    ) {
        self.session = session
        self.domService = domService
        self.profile = profile
    }

    /// Execute an event and return a textual summary the agent can see.
    /// Errors are converted to `ToolResult isError: true` upstream — this
    /// method throws `BrowserUseError` and the wrapper translates.
    func handle(_ event: BrowserUseEvent) async throws -> String {
        switch event {
        case .navigate(let url, let newTab):
            return try await handleNavigate(url: url, newTab: newTab)
        case .goBack:
            return try await handleGoBack()
        case .goForward:
            return try await handleGoForward()
        case .refresh:
            return try await handleRefresh()
        case .switchTab(let tabId):
            return try handleSwitchTab(tabId: tabId)
        case .closeTab(let tabId):
            return try handleCloseTab(tabId: tabId)
        case .clickIndex(let index):
            return try await handleClickIndex(index: index)
        case .clickCoordinate(let x, let y):
            return try await handleClickCoordinate(x: x, y: y)
        case .typeText(let index, let text, let clear):
            return try await handleTypeText(index: index, text: text, clear: clear)
        case .sendKeys(let keys):
            return try await handleSendKeys(keys: keys)
        case .scroll(let down, let pages, let index):
            return try await handleScroll(down: down, pages: pages, index: index)
        case .scrollToText(let text):
            return try await handleScrollToText(text: text)
        case .uploadFile(let index, let path):
            return try await handleUploadFile(index: index, path: path)
        case .getDropdownOptions(let index):
            return try await handleGetDropdownOptions(index: index)
        case .selectDropdownOption(let index, let text):
            return try await handleSelectDropdownOption(index: index, text: text)
        case .screenshot(let fullPage):
            return try await screenshot(fullPage: fullPage)
        case .browserStateRequest(let includeScreenshot):
            let state = try await browserState(includeScreenshot: includeScreenshot)
            return formatBrowserState(state)
        case .wait(let seconds):
            return try await handleWait(seconds: seconds)
        case .evaluate(let code):
            return try await handleEvaluate(code: code)
        }
    }

    /// Return the full BrowserStateSummary including a fresh DOM snapshot.
    /// Optionally include a base64 viewport screenshot.
    func browserState(includeScreenshot: Bool) async throws -> BrowserStateSummary {
        pruneSnapshotCache()
        let tab = try session.activeTab()
        try await domService.waitForReadyState(in: tab)
        let domState = try await domService.snapshot(for: tab)
        lastSnapshotByTab[tab.id] = domState
        let pageInfo = try await tab.snapshotPageInfo(profile: profile)
        let screenshotBase64 = includeScreenshot ? try? await self.screenshot(fullPage: false) : nil
        return BrowserStateSummary(
            domState: domState,
            url: tab.currentURL,
            title: tab.currentTitle,
            tabs: session.tabInfos(),
            activeTabId: session.activeTabId,
            pageInfo: pageInfo,
            pendingNetworkRequests: [],
            paginationButtons: [],
            browserErrors: [],
            screenshotBase64: screenshotBase64
        )
    }

    /// Take a viewport screenshot. If `fullPage` is true, sets the snapshot
    /// rect to the full scrollable area so the resulting image covers the
    /// entire document rather than just the visible viewport. Returns
    /// base64-encoded PNG bytes.
    // NOTE: full-page support relies on WKSnapshotConfiguration.rect — upstream
    // browser-use stitches multiple viewport-sized captures because Chromium's
    // CDP doesn't have a single "capture entire scroll extent" command. WebKit's
    // takeSnapshot honors a rect larger than the viewport when the document's
    // scrollable area fits in memory; on huge pages this may fail with
    // memory-pressure or timeout, in which case the caller sees screenshotFailed.
    func screenshot(fullPage: Bool) async throws -> String {
        let tab = try session.activeTab()
        let config = WKSnapshotConfiguration()
        if fullPage {
            let pageInfo = try await tab.snapshotPageInfo(profile: profile)
            // BUG FIX: cap full-page snapshot dimensions. An adversarial page
            // with `body { height: 100000px }` would otherwise allocate a
            // gigabyte-class bitmap and either crash the process or burn
            // minutes of CPU. Cap at 8192x16384 (Apple's recommended max
            // texture footprint for snapshotting).
            let maxWidth = 8_192
            let maxHeight = 16_384
            let cappedWidth = max(1, min(pageInfo.pageWidth, maxWidth))
            let cappedHeight = max(1, min(pageInfo.pageHeight, maxHeight))
            config.rect = CGRect(
                x: 0, y: 0,
                width: cappedWidth,
                height: cappedHeight
            )
            // Wide pages (horizontally scrollable layouts) must capture at the
            // larger of the viewport width or actual page width — otherwise
            // WKSnapshotConfiguration scales the page-wide rect down to the
            // viewport width and squashes the image. For viewport-only the
            // legacy viewport-width sizing is preserved.
            config.snapshotWidth = NSNumber(value: max(profile.viewportWidth, cappedWidth))
        } else {
            config.snapshotWidth = NSNumber(value: profile.viewportWidth)
        }
        let webView = tab.webView
        let image = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NSImage, Error>) in
            webView.takeSnapshot(with: config) { img, err in
                if let img = img {
                    cont.resume(returning: img)
                } else {
                    cont.resume(throwing: BrowserUseError.screenshotFailed(err?.localizedDescription ?? "no image"))
                }
            }
        }
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            throw BrowserUseError.screenshotFailed("PNG encoding failed")
        }
        // BUG FIX (HIGH): cap encoded size. Provider APIs reject oversized
        // images (Anthropic ~5 MB, OpenAI similar), and unbounded base64
        // strings can blow chat pane rendering (the project guardrails anti-pattern #5).
        let maxPNGBytes = 4 * 1024 * 1024 // 4 MB
        if png.count > maxPNGBytes {
            throw BrowserUseError.screenshotFailed("Screenshot too large (\(png.count / 1024) KB). Use viewport-only mode or lower snapshotWidth.")
        }
        return png.base64EncodedString()
    }

    // MARK: - Public selector / text-search helpers

    // SOURCE: browser_use/tools/service.py — `find_elements` action.
    //
    // Run `selector` against the active tab and return matched elements with
    // their tag, attributes, optional visible text, and bounding box. The
    // result is a JSON-pretty string the LLM can paste into subsequent
    // tool calls. agentIndex attachment from the cached snapshot is best-
    // effort in this round — we surface the cache via `_ = snapshot` so the
    // method touches it (preventing future drift) but the payload is the
    // raw JS dict.
    /// `selector`: CSS selector. Returns matched elements with their agentIndex
    /// (if assigned by the latest snapshot), tag, text, and the named attributes.
    /// Refreshes the cached snapshot if it's missing for the active tab.
    func findElements(selector: String,
                      maxResults: Int,
                      includeText: Bool,
                      attributes: String?) async throws -> String {
        let tab = try session.activeTab()
        let snapshot = try await currentSnapshot(for: tab)
        // BUG FIX: clamp maxResults — a negative value silently disables the
        // loop (Math.min(els.length, -1) = -1), and a multi-billion value can
        // run the loop indefinitely on pages with many matches. Bound to
        // [1, 500].
        let safeMaxResults = max(1, min(maxResults, 500))

        // Build a name set from the comma-separated attributes arg.
        let attrNames: [String]
        if let attrs = attributes {
            attrNames = attrs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else {
            attrNames = ["id", "class", "name", "type", "role", "href"]
        }

        let attrsJSON = (try? JSONSerialization.data(withJSONObject: attrNames, options: []))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let selectorJSON = (try? JSONSerialization.data(withJSONObject: selector, options: [.fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""

        let js = """
        (function(){
            try {
                var selector = \(selectorJSON);
                var attrs = \(attrsJSON);
                var els = document.querySelectorAll(selector);
                var out = [];
                var max = Math.min(els.length, \(safeMaxResults));
                for (var i = 0; i < max; i++) {
                    var el = els[i];
                    var rec = { tag: el.nodeName, attributes: {} };
                    for (var j = 0; j < attrs.length; j++) {
                        var v = el.getAttribute(attrs[j]);
                        if (v != null) rec.attributes[attrs[j]] = v;
                    }
                    if (\(includeText ? "true" : "false")) {
                        rec.text = (el.textContent || "").replace(/\\s+/g, " ").trim().slice(0, 200);
                    }
                    rec.bounds = (function(){
                        var r = el.getBoundingClientRect();
                        return { x: r.left + window.scrollX, y: r.top + window.scrollY,
                                 width: r.width, height: r.height };
                    })();
                    out.push(rec);
                }
                return JSON.stringify({ ok: true, total: els.length, returned: max, results: out });
            } catch (e) {
                return JSON.stringify({ ok: false, error: String(e && e.message ? e.message : e) });
            }
        })();
        """
        let raw = try await tab.webView.evaluateJavaScript(js)
        guard let s = raw as? String,
              let data = s.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrowserUseError.javascriptFailed("findElements returned non-string")
        }
        if let ok = dict["ok"] as? Bool, !ok {
            throw BrowserUseError.javascriptFailed(dict["error"] as? String ?? "unknown")
        }
        // agentIndex attachment is best-effort in round 1: the cached snapshot
        // gives us xpath / nodeId, but matching JS-returned bounds against the
        // snapshot's recorded rects is fragile across subpixel layout drift.
        // Future rounds may reconcile via xpath. We keep the snapshot read so
        // the cache stays warm for subsequent indexed actions.
        _ = snapshot
        let pretty = (try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? s
        // BUG FIX: cap output size — a CSS selector matching thousands of
        // elements with includeText=true can return megabytes of JSON, blowing
        // the LLM's context window and stalling the chat pane (the project guardrails
        // unbounded-text rule).
        let cap = 65_536
        if pretty.count > cap {
            return String(pretty.prefix(cap))
                + "\n\n[Truncated — find_elements result exceeded 64 KB. Narrow the selector or lower max_results.]"
        }
        return pretty
    }

    // SOURCE: browser_use/tools/service.py — `search_page` action.
    //
    // Search visible page text via `document.body.innerText` and return
    // matching snippets with surrounding context. Substring (default) or
    // JS regex match. Caps results at `maxResults` to bound prompt size.
    /// `pattern`: substring (default) or regex. Returns matching snippets from
    /// `document.body.innerText` with `contextChars` of surrounding text.
    func searchPage(pattern: String,
                    regex: Bool,
                    caseSensitive: Bool,
                    contextChars: Int,
                    maxResults: Int) async throws -> String {
        let tab = try session.activeTab()
        // BUG FIX: clamp contextChars and maxResults to bounded ranges so a
        // malicious caller can't trigger megabyte-scale snippet emission
        // (each result snippet up to 2*contextChars + match.length chars,
        // multiplied by maxResults). 4KB context * 200 matches caps emission
        // at ~800 KB before the final result-size cap also kicks in.
        let safeContextChars = max(0, min(contextChars, 4_096))
        let safeMaxResults = max(1, min(maxResults, 200))
        let patternJSON = (try? JSONSerialization.data(withJSONObject: pattern, options: [.fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        let js = """
        (function(){
            try {
                var pattern = \(patternJSON);
                var regex = \(regex ? "true" : "false");
                var caseSensitive = \(caseSensitive ? "true" : "false");
                var contextChars = \(safeContextChars);
                var maxResults = \(safeMaxResults);
                var text = (document.body && document.body.innerText) ? document.body.innerText : "";
                var rx;
                if (regex) {
                    rx = new RegExp(pattern, caseSensitive ? "g" : "gi");
                } else {
                    // BUG FIX (missing `-` in regex-metachar escape):
                    // the escape pass now includes `-`, which is a regex
                    // metachar inside a character class. Without it, a
                    // user pattern like `a-b` would still be interpreted
                    // as a range when the resulting regex is constructed.
                    // The Swift triple-quote requires us to double-escape
                    // each backslash, so `[-]` written as a Swift literal
                    // is `[\\-]`. The full class adds `-` to the previous
                    // metachar set.
                    var escaped = pattern.replace(/[\\-.*+?^${}()|[\\]\\\\]/g, "\\\\$&");
                    rx = new RegExp(escaped, caseSensitive ? "g" : "gi");
                }
                var results = [];
                var m;
                var i = 0;
                while ((m = rx.exec(text)) != null && i < maxResults) {
                    var start = Math.max(0, m.index - contextChars);
                    var end = Math.min(text.length, m.index + m[0].length + contextChars);
                    results.push({ match: m[0], start: m.index, snippet: text.slice(start, end) });
                    i++;
                    if (m.index === rx.lastIndex) rx.lastIndex++;  // zero-width safeguard
                }
                return JSON.stringify({ ok: true, count: results.length, results: results });
            } catch (e) {
                return JSON.stringify({ ok: false, error: String(e && e.message ? e.message : e) });
            }
        })();
        """
        let raw = try await tab.webView.evaluateJavaScript(js)
        guard let s = raw as? String,
              let data = s.data(using: .utf8),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrowserUseError.javascriptFailed("searchPage returned non-string")
        }
        if let ok = dict["ok"] as? Bool, !ok {
            throw BrowserUseError.javascriptFailed(dict["error"] as? String ?? "unknown")
        }
        let pretty = (try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? s
        // BUG FIX: cap output size — high contextChars + maxResults * matching
        // snippets can exceed the chat context budget. Matches the cap on
        // findElements and handleEvaluate (the project guardrails unbounded-text rule).
        let cap = 65_536
        if pretty.count > cap {
            return String(pretty.prefix(cap))
                + "\n\n[Truncated — search_page result exceeded 64 KB. Lower context_chars or max_results.]"
        }
        return pretty
    }

    // MARK: - Event handlers

    private func handleNavigate(url: String, newTab: Bool) async throws -> String {
        if newTab {
            let id = try await session.createTab(url: url)
            lastSnapshotByTab.removeValue(forKey: id)
            return "Navigated to \(url) (tab: \(id))"
        }
        // No active tab? Open one. Mirrors browser-use's "if no tab, create" behavior.
        let tab: BrowserUseTab
        if let active = try? session.activeTab() {
            tab = active
        } else {
            let id = try await session.createTab(url: url)
            return "Navigated to \(url) (tab: \(id))"
        }
        try await session.loadURL(url, in: tab)
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Navigated to \(url) (tab: \(tab.id))"
    }

    private func handleGoBack() async throws -> String {
        let tab = try session.activeTab()
        try await session.runNavigation(in: tab) {
            tab.webView.goBack()
        }
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Went back."
    }

    private func handleGoForward() async throws -> String {
        let tab = try session.activeTab()
        try await session.runNavigation(in: tab) {
            tab.webView.goForward()
        }
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Went forward."
    }

    private func handleRefresh() async throws -> String {
        let tab = try session.activeTab()
        try await session.runNavigation(in: tab) {
            tab.webView.reload()
        }
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Refreshed page."
    }

    private func handleSwitchTab(tabId: String) throws -> String {
        try session.switchTo(tabId: tabId)
        return "Switched to tab \(tabId)."
    }

    private func handleCloseTab(tabId: String) throws -> String {
        try session.closeTab(tabId: tabId)
        lastSnapshotByTab.removeValue(forKey: tabId)
        let remaining = session.tabInfos().count
        return "Closed tab \(tabId). \(remaining) tab(s) remain."
    }

    private func handleClickIndex(index: Int) async throws -> String {
        let tab = try session.activeTab()
        let state = try await currentSnapshot(for: tab)
        let node = try domService.node(forAgentIndex: index, in: state)
        guard let xpath = node.xpath else {
            throw BrowserUseError.invalidIndex(index)
        }
        let xpathLiteral = jsStringLiteral(xpath)
        let js = """
        (function(){
            var el = document.evaluate(\(xpathLiteral), document, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null).singleNodeValue;
            if (!el) return JSON.stringify({ok:false, reason:"node not found"});
            el.scrollIntoView({block:"center", inline:"center"});
            var ev = new MouseEvent("click", {bubbles:true, cancelable:true, view:window});
            el.dispatchEvent(ev);
            return JSON.stringify({ok:true, tag:el.nodeName});
        })();
        """
        // Capture the URL BEFORE the click so the post-click settle can
        // distinguish "click triggered a navigation" (URL changed) from
        // "click only mutated the DOM" (URL stable). Without this the
        // readyState poll can return `complete` against the OLD page before
        // the new one even starts loading, and the next snapshot captures a
        // torn/stale tree.
        let preClickURL = tab.webView.url?.absoluteString
        let resultDict = try await runJSReturningDict(js, in: tab, context: "click")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            let reason = resultDict["reason"] as? String ?? "unknown"
            BiscuitsLog.vm.warning("browseruse: clickIndex(\(index)) failed: \(reason)")
            throw BrowserUseError.javascriptFailed("click failed: \(reason)")
        }
        let tag = resultDict["tag"] as? String ?? node.nodeName
        // Wait for any post-click DOM update. Bound by the smaller of the
        // profile's default-timeout-seconds and 2 seconds — clicks that
        // trigger long-running navigations should fail fast and let the
        // caller call browseruse_get_dom explicitly.
        let waitSeconds = min(profile.defaultTimeoutSeconds, 2.0)
        try await Task.sleep(nanoseconds: UInt64(max(0, waitSeconds) * 1_000_000_000))
        // If the click triggered a navigation, await readyState before walking
        // the new DOM so the cached snapshot doesn't capture a torn document.
        // Mirrors handleClickCoordinate (line below).
        try? await domService.waitForReadyState(in: tab)
        // BUG FIX (post-click navigation race): if the URL changed during the
        // settle window the click triggered a navigation. The first
        // waitForReadyState above may have completed against the OLD or NEW
        // document depending on timing. Poll once more after a short
        // breather so we observe `complete` against the post-navigation
        // document, not the transitional `loading` state.
        if let after = tab.webView.url?.absoluteString, after != preClickURL {
            try? await Task.sleep(nanoseconds: 250_000_000)
            try? await domService.waitForReadyState(in: tab)
        }
        // Refresh the cached snapshot so the next indexed action sees the
        // post-click DOM. Best-effort — a failure here doesn't break the
        // click result we're returning.
        if let refreshed = try? await domService.snapshot(for: tab) {
            lastSnapshotByTab[tab.id] = refreshed
        } else {
            lastSnapshotByTab.removeValue(forKey: tab.id)
        }
        return "Clicked element [\(index)] <\(tag.lowercased())>"
    }

    private func handleClickCoordinate(x: Int, y: Int) async throws -> String {
        let tab = try session.activeTab()
        // See handleClickIndex's `preClickURL` comment for why we capture
        // the URL before the click.
        let preClickURL = tab.webView.url?.absoluteString
        let js = """
        (function(){
            var el = document.elementFromPoint(\(x), \(y));
            if (!el) return JSON.stringify({ok:false, reason:"no element at point"});
            el.click();
            return JSON.stringify({ok:true, tag:el.nodeName});
        })();
        """
        let resultDict = try await runJSReturningDict(js, in: tab, context: "click_coordinate")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            let reason = resultDict["reason"] as? String ?? "unknown"
            throw BrowserUseError.javascriptFailed("click failed: \(reason)")
        }
        // Same post-click settle as handleClickIndex.
        let waitSeconds = min(profile.defaultTimeoutSeconds, 2.0)
        try await Task.sleep(nanoseconds: UInt64(max(0, waitSeconds) * 1_000_000_000))
        // Coordinate clicks frequently trigger navigations. Wait for the new
        // document to settle before any subsequent indexed action walks the
        // DOM, otherwise we risk operating on a torn tree mid-load.
        try? await domService.waitForReadyState(in: tab)
        if let after = tab.webView.url?.absoluteString, after != preClickURL {
            try? await Task.sleep(nanoseconds: 250_000_000)
            try? await domService.waitForReadyState(in: tab)
        }
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Clicked at (\(x), \(y))"
    }

    private func handleTypeText(index: Int, text: String, clear: Bool) async throws -> String {
        let tab = try session.activeTab()
        let state = try await currentSnapshot(for: tab)
        let node = try domService.node(forAgentIndex: index, in: state)
        guard let xpath = node.xpath else {
            throw BrowserUseError.invalidIndex(index)
        }
        let xpathLiteral = jsStringLiteral(xpath)
        let textLiteral = jsStringLiteral(text)
        let clearLiteral = clear ? "true" : "false"
        // For React-controlled inputs, route through the native value setter
        // so the framework's onChange picks up the synthetic write. Falls back
        // to direct assignment for textarea/contenteditable/native inputs that
        // don't have a controlled-component wrapper.
        let js = """
        (function(){
            var el = document.evaluate(\(xpathLiteral), document, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null).singleNodeValue;
            if (!el) return JSON.stringify({ok:false, reason:"node not found"});
            el.focus();
            var newText = \(textLiteral);
            var doClear = \(clearLiteral);
            try {
                if (el instanceof HTMLInputElement) {
                    var setterI = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value");
                    var fnI = setterI && setterI.set;
                    var combinedI = (doClear ? "" : (el.value || "")) + newText;
                    if (fnI) { fnI.call(el, combinedI); } else { el.value = combinedI; }
                } else if (el instanceof HTMLTextAreaElement) {
                    var setterT = Object.getOwnPropertyDescriptor(window.HTMLTextAreaElement.prototype, "value");
                    var fnT = setterT && setterT.set;
                    var combinedT = (doClear ? "" : (el.value || "")) + newText;
                    if (fnT) { fnT.call(el, combinedT); } else { el.value = combinedT; }
                } else if (el.isContentEditable) {
                    if (doClear) { el.textContent = ""; }
                    el.textContent = (el.textContent || "") + newText;
                } else {
                    el.value = (doClear ? "" : (el.value || "")) + newText;
                }
                el.dispatchEvent(new Event("input", {bubbles:true}));
                el.dispatchEvent(new Event("change", {bubbles:true}));
                return JSON.stringify({ok:true});
            } catch (e) {
                return JSON.stringify({ok:false, reason:String(e && e.message ? e.message : e)});
            }
        })();
        """
        let resultDict = try await runJSReturningDict(js, in: tab, context: "type")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            let reason = resultDict["reason"] as? String ?? "unknown"
            throw BrowserUseError.javascriptFailed("type failed: \(reason)")
        }
        // Drop the snapshot cache so the next indexed call re-walks the
        // post-edit DOM (input value changes commonly toggle other elements
        // visible/disabled).
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Typed \(text.count) chars into [\(index)]"
    }

    // NOTE: round-1 sendKeys uses the literal `keys` string as the
    // KeyboardEvent.key — no parsing of `+`-joined modifier combos (Cmd+a,
    // Ctrl+Shift+Tab). Modifier key dispatch via WebKit JS requires a
    // matching CGEvent posted at the host level, which we'd rather not do
    // from the agent's tool path because it mutates global keyboard state.
    // Single-character keys also dispatch a synthetic `input` event so that
    // pages listening only for `input` (not `keyup`) — common for
    // contenteditable rich-text editors and React-controlled fields — see
    // the typed character.
    private func handleSendKeys(keys: String) async throws -> String {
        let tab = try session.activeTab()
        let keysLiteral = jsStringLiteral(keys)
        let js = """
        (function(){
            var k = \(keysLiteral);
            var target = document.activeElement || document.body;
            try {
                target.dispatchEvent(new KeyboardEvent("keydown", {key:k, bubbles:true, cancelable:true}));
                target.dispatchEvent(new KeyboardEvent("keyup", {key:k, bubbles:true}));
                if (k.length === 1) {
                    target.dispatchEvent(new InputEvent("input", {data:k, bubbles:true, inputType:"insertText"}));
                }
                return JSON.stringify({ok:true});
            } catch (e) {
                return JSON.stringify({ok:false, reason:String(e && e.message ? e.message : e)});
            }
        })();
        """
        let resultDict = try await runJSReturningDict(js, in: tab, context: "send_keys")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            let reason = resultDict["reason"] as? String ?? "unknown"
            throw BrowserUseError.javascriptFailed("send_keys failed: \(reason)")
        }
        return "Sent keys: \(keys)"
    }

    private func handleScroll(down: Bool, pages: Double, index: Int?) async throws -> String {
        let tab = try session.activeTab()
        if let index = index {
            let state = try await currentSnapshot(for: tab)
            let node = try domService.node(forAgentIndex: index, in: state)
            guard let xpath = node.xpath else {
                throw BrowserUseError.invalidIndex(index)
            }
            let xpathLiteral = jsStringLiteral(xpath)
            let direction = down ? 1.0 : -1.0
            let js = """
            (function(){
                var el = document.evaluate(\(xpathLiteral), document, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null).singleNodeValue;
                if (!el) return JSON.stringify({ok:false, reason:"node not found"});
                var dy = (\(direction)) * (\(pages)) * (el.clientHeight || window.innerHeight);
                el.scrollBy(0, dy);
                return JSON.stringify({ok:true});
            })();
            """
            let resultDict = try await runJSReturningDict(js, in: tab, context: "scroll_element")
            guard let ok = resultDict["ok"] as? Bool, ok else {
                let reason = resultDict["reason"] as? String ?? "unknown"
                throw BrowserUseError.javascriptFailed("scroll failed: \(reason)")
            }
            return "Scrolled \(down ? "down" : "up") \(pages) pages on element [\(index)]"
        } else {
            let direction = down ? 1.0 : -1.0
            let js = """
            (function(){
                try {
                    window.scrollBy(0, (\(direction)) * (\(pages)) * window.innerHeight);
                    return JSON.stringify({ok:true});
                } catch (e) {
                    return JSON.stringify({ok:false, reason:String(e && e.message ? e.message : e)});
                }
            })();
            """
            let resultDict = try await runJSReturningDict(js, in: tab, context: "scroll_window")
            guard let ok = resultDict["ok"] as? Bool, ok else {
                let reason = resultDict["reason"] as? String ?? "unknown"
                throw BrowserUseError.javascriptFailed("scroll failed: \(reason)")
            }
            return "Scrolled \(down ? "down" : "up") \(pages) pages"
        }
    }

    private func handleScrollToText(text: String) async throws -> String {
        let tab = try session.activeTab()
        let textLiteral = jsStringLiteral(text)
        let js = """
        (function(){
            var needle = (\(textLiteral)).toLowerCase();
            var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, null);
            var node;
            while ((node = walker.nextNode())) {
                var v = (node.nodeValue || "").toLowerCase();
                if (v.indexOf(needle) !== -1) {
                    var parent = node.parentElement;
                    if (parent) {
                        parent.scrollIntoView({block:"center"});
                        return JSON.stringify({ok:true});
                    }
                }
            }
            return JSON.stringify({ok:false, reason:"text not found"});
        })();
        """
        let resultDict = try await runJSReturningDict(js, in: tab, context: "scroll_to_text")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            throw BrowserUseError.javascriptFailed("text not found: \(text)")
        }
        return "Scrolled to \"\(text)\""
    }

    // NOTE: upload_file requires native NSOpenPanel synthesis or CDP
    // File.setInputFiles equivalent; round 1 returns a clear error so the
    // agent fails fast instead of silently dropping the upload.
    private func handleUploadFile(index: Int, path: String) async throws -> String {
        _ = index; _ = path
        throw BrowserUseError.uploadFailed(
            "upload_file is not yet supported in this round (WKWebView restricts programmatic file input population)"
        )
    }

    private func handleGetDropdownOptions(index: Int) async throws -> String {
        let tab = try session.activeTab()
        let state = try await currentSnapshot(for: tab)
        let node = try domService.node(forAgentIndex: index, in: state)
        guard let xpath = node.xpath else {
            throw BrowserUseError.invalidIndex(index)
        }
        let xpathLiteral = jsStringLiteral(xpath)
        let js = """
        (function(){
            var el = document.evaluate(\(xpathLiteral), document, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null).singleNodeValue;
            if (!el || el.nodeName !== "SELECT") return JSON.stringify({ok:false, reason:"not a select"});
            var opts = [];
            for (var i = 0; i < el.options.length; i++) {
                opts.push({value: el.options[i].value, text: el.options[i].text, selected: el.options[i].selected});
            }
            return JSON.stringify({ok:true, options:opts});
        })();
        """
        let resultDict = try await runJSReturningDict(js, in: tab, context: "dropdown_options")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            let reason = resultDict["reason"] as? String ?? "unknown"
            throw BrowserUseError.javascriptFailed("dropdown options failed: \(reason)")
        }
        guard let options = resultDict["options"] as? [[String: Any]] else {
            return "No options available."
        }
        var lines: [String] = []
        for (i, opt) in options.enumerated() {
            let text = (opt["text"] as? String) ?? ""
            let value = (opt["value"] as? String) ?? ""
            let selected = (opt["selected"] as? Bool) ?? false
            let marker = selected ? " (selected)" : ""
            lines.append("\(i). \(text) [value=\(value)]\(marker)")
        }
        return lines.isEmpty ? "Dropdown has no options." : lines.joined(separator: "\n")
    }

    private func handleSelectDropdownOption(index: Int, text: String) async throws -> String {
        let tab = try session.activeTab()
        let state = try await currentSnapshot(for: tab)
        let node = try domService.node(forAgentIndex: index, in: state)
        guard let xpath = node.xpath else {
            throw BrowserUseError.invalidIndex(index)
        }
        let xpathLiteral = jsStringLiteral(xpath)
        let textLiteral = jsStringLiteral(text)
        let js = """
        (function(){
            var el = document.evaluate(\(xpathLiteral), document, null, XPathResult.FIRST_ORDERED_NODE_TYPE, null).singleNodeValue;
            if (!el || el.nodeName !== "SELECT") return JSON.stringify({ok:false, reason:"not a select"});
            var needle = \(textLiteral);
            for (var i = 0; i < el.options.length; i++) {
                if (el.options[i].text === needle || el.options[i].value === needle) {
                    el.value = el.options[i].value;
                    el.dispatchEvent(new Event("change", {bubbles:true}));
                    return JSON.stringify({ok:true});
                }
            }
            return JSON.stringify({ok:false, reason:"option not found"});
        })();
        """
        let resultDict = try await runJSReturningDict(js, in: tab, context: "select_dropdown")
        guard let ok = resultDict["ok"] as? Bool, ok else {
            let reason = resultDict["reason"] as? String ?? "unknown"
            throw BrowserUseError.javascriptFailed("select_dropdown failed: \(reason)")
        }
        // Dropdown change typically toggles other elements visible/disabled —
        // drop the snapshot cache so the next indexed action re-walks.
        lastSnapshotByTab.removeValue(forKey: tab.id)
        return "Selected '\(text)'"
    }

    private func handleWait(seconds: Double) async throws -> String {
        let clamped = min(max(seconds, 0), 30.0)
        try await Task.sleep(nanoseconds: UInt64(max(0, clamped) * 1_000_000_000))
        return "Waited \(clamped)s"
    }

    private func handleEvaluate(code: String) async throws -> String {
        let tab = try session.activeTab()
        let raw: Any?
        do {
            raw = try await tab.webView.evaluateJavaScript(code)
        } catch {
            throw BrowserUseError.javascriptFailed(error.localizedDescription)
        }
        let formatted = Self.formatEvaluateResult(raw)
        // 2026-05-10 audit: an LLM that evaluates `document.documentElement.outerHTML`
        // on a large page will dump megabytes into the agent's context.
        // Cap at 64 KB per the the project guardrails text-rendering rule. Truncation is
        // marked clearly so downstream parsers don't mistake a clipped JSON
        // fragment for valid output.
        let cap = 65_536
        if formatted.count > cap {
            return String(formatted.prefix(cap))
                + "\n\n[Truncated — result exceeded 64 KB. Narrow the JS expression to return only the data you need.]"
        }
        return formatted
    }

    /// Serialize a JS evaluation result the agent can read. JSON-stringify when
    /// the result is a JSON-encodable Foundation value (matches upstream
    /// browser-use's json.dumps(result)); fall back to `String(describing:)` for
    /// genuinely opaque values (e.g. WKDownloadRef, internal WebKit handles).
    private static func formatEvaluateResult(_ result: Any?) -> String {
        guard let result = result else { return "null" }
        if let s = result as? String { return s }
        if let n = result as? NSNumber {
            // Bool bridges as NSNumber on macOS — disambiguate via the obj-c type
            // encoding before falling through to numeric formatting.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            return n.stringValue
        }
        if result is NSNull { return "null" }
        if JSONSerialization.isValidJSONObject(result),
           let data = try? JSONSerialization.data(withJSONObject: result,
                                                  options: [.fragmentsAllowed, .sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return String(describing: result)
    }

    // MARK: - Helpers

    /// Return the cached snapshot for `tab` if present, otherwise re-walk the
    /// DOM and cache the result. Called by every indexed handler so a fresh
    /// agent call after a navigate doesn't have to call get_dom explicitly.
    private func currentSnapshot(for tab: BrowserUseTab) async throws -> SerializedDOMState {
        if let cached = lastSnapshotByTab[tab.id] {
            return cached
        }
        let state = try await domService.snapshot(for: tab)
        lastSnapshotByTab[tab.id] = state
        return state
    }

    /// Run a JS snippet that returns a JSON string and decode it into a
    /// `[String: Any]` dictionary. Wraps `evaluateJavaScript` failures and
    /// non-string returns into `BrowserUseError.javascriptFailed` with a
    /// context tag so the controller's caller knows which action failed.
    private func runJSReturningDict(
        _ js: String,
        in tab: BrowserUseTab,
        context: String
    ) async throws -> [String: Any] {
        let raw: Any?
        do {
            raw = try await tab.webView.evaluateJavaScript(js)
        } catch {
            throw BrowserUseError.javascriptFailed("\(context): \(error.localizedDescription)")
        }
        guard let str = raw as? String else {
            throw BrowserUseError.javascriptFailed("\(context): non-string return")
        }
        guard let data = str.data(using: .utf8) else {
            throw BrowserUseError.javascriptFailed("\(context): non-UTF8 return")
        }
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BrowserUseError.javascriptFailed("\(context): non-dict return")
        }
        return dict
    }

    /// Encode a Swift string as a JS string literal — wraps in double quotes
    /// and escapes via JSONEncoder, which produces a JS-compatible literal
    /// (JSON strings are a strict subset of JS strings). Eliminates the need
    /// to hand-escape XPaths / arbitrary text parameters before interpolating
    /// into a JS source.
    private func jsStringLiteral(_ s: String) -> String {
        // JSONEncoder always emits valid JSON strings; for a single string
        // value the result is `"escaped"`. Fall back to a hand-escaped path
        // only if encoding fails (which it shouldn't for arbitrary Swift
        // strings since String is always valid Unicode).
        if let data = try? JSONEncoder().encode(s),
           let literal = String(data: data, encoding: .utf8) {
            return literal
        }
        // Defensive fallback. Should not trigger in practice.
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }

    /// Compact textual rendering of a `BrowserStateSummary` for the LLM —
    /// title, url, page-info summary, tab list, then the LLM-formatted DOM.
    /// Mirrors browser-use's `BrowserStateSummary.summary` Python format.
    private func formatBrowserState(_ state: BrowserStateSummary) -> String {
        var lines: [String] = []
        lines.append("URL: \(state.url)")
        lines.append("Title: \(state.title)")
        let pi = state.pageInfo
        lines.append("Viewport: \(pi.viewportWidth)x\(pi.viewportHeight) | Page: \(pi.pageWidth)x\(pi.pageHeight) | Scroll: (\(pi.scrollX), \(pi.scrollY))")
        lines.append("Pixels above: \(pi.pixelsAbove) | below: \(pi.pixelsBelow)")
        if !state.tabs.isEmpty {
            let tabSummaries = state.tabs.map { t in
                let active = (t.tabId == state.activeTabId) ? "*" : " "
                return "  \(active) [\(t.tabId.prefix(8))] \(t.title) — \(t.url)"
            }
            lines.append("Tabs:")
            lines.append(contentsOf: tabSummaries)
        }
        if !state.browserErrors.isEmpty {
            lines.append("Errors:")
            for e in state.browserErrors { lines.append("  - \(e)") }
        }
        lines.append("DOM:")
        lines.append(state.domState.llmRepresentation())
        return lines.joined(separator: "\n")
    }
}
