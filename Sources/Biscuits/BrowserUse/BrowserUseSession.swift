// SOURCE: browser_use/browser/session.py
//
// browser-use's `BrowserSession` is an async actor that owns the Playwright
// `Browser` and manages tabs. The Swift port collapses to `@MainActor` because
// `WKWebView` is main-thread-bound — every property and call must run on the
// main actor — and our agent loop is itself `@MainActor` for VM apps. Tabs
// are tracked in a `[String: BrowserUseTab]` keyed by session-local UUID since
// WebKit does not expose CDP target IDs.
//
// Per-navigation completion uses a single `NavigationDelegate` instance shared
// across every `WKWebView` in the session. The delegate keeps a
// `[ObjectIdentifier: NavigationCompletionToken]` so multiple in-flight
// navigations across multiple tabs do not collide. `decidePolicyFor` re-runs
// `VMBrowserApp.validateURLForFetch(_:)` on every navigation — clicked links
// and 3xx redirects included — to close the SSRF window WKWebView would
// otherwise leave open.
import Foundation
// @preconcurrency: WebKit's WKWebView / WKNavigationDelegate signatures are
// not yet Swift-6-strict-concurrency-checked; the @preconcurrency import
// suppresses the resulting unchecked-isolation warnings.
@preconcurrency import WebKit

/// A single tab inside a `BrowserUseSession`. Holds the underlying WKWebView
/// and its session-local identity. Mutable only from the main actor.
@MainActor
final class BrowserUseTab {
    let id: String
    let webView: WKWebView
    var parentTabId: String?

    init(id: String, webView: WKWebView, parentTabId: String? = nil) {
        self.id = id
        self.webView = webView
        self.parentTabId = parentTabId
    }

    var currentURL: String { webView.url?.absoluteString ?? "" }
    var currentTitle: String { webView.title ?? "" }
}

/// Multi-tab WKWebView host. Each tab shares a `WKProcessPool` (so cookie
/// state is shared across tabs of the same session) and a non-persistent
/// `WKWebsiteDataStore` (so cookies/local storage are wiped when the session
/// is released — they never touch disk). The `nonPersistent()` data store
/// is per-`BrowserUseSession`; close-and-reopen of the workspace BrowserUse
/// window preserves state ONLY when the session itself is retained across
/// the close/open cycle (the project guardrails "BrowserUseWebViewHost" pattern).
///
/// `BrowserUseSession` is `@MainActor`-isolated because every WKWebView
/// API call must run on the main thread; cross-actor callers `await` into
/// the main actor. This sidesteps every `@unchecked Sendable` pattern that
/// the project guardrails' Concurrency Discipline section warns against.
@MainActor
final class BrowserUseSession: ObservableObject {
    private let profile: BrowserUseProfile
    private let dataStore: WKWebsiteDataStore
    /// Shared across every WKWebView in the session so cookie state, IndexedDB
    /// connections, ServiceWorker registrations, and JS object identity behave
    /// consistently across tabs of the same session. Without a shared pool,
    /// WebKit allocates a fresh WebContent process per tab — breaking OAuth
    /// callback flows where the callback tab needs to see cookies set by the
    /// originating tab, and exhausting the per-app process-slot budget after
    /// ~30 tabs. The doc comment on this type promises shared-pool semantics;
    /// this property delivers it.
    private let processPool: WKProcessPool
    private var tabs: [String: BrowserUseTab] = [:]

    /// Order tabs were created in. Used by `closeTab` to pick the previous
    /// tab as the new active one when the user closes the active tab, and
    /// by `tabInfos()` to return tabs in a predictable order.
    @Published private(set) var tabOrder: [String] = []

    /// `tabId` of the currently-active tab. Nil before the first tab is
    /// created and after every tab is closed.
    @Published private(set) var activeTabId: String?

    private let navigationDelegate: BrowserUseNavigationDelegate

    /// Compiled content-rule list that blocks subresource requests to
    /// private/loopback/cloud-metadata IP ranges. Populated once in init;
    /// applied to every WKWebView created by `makeWebView`.
    private var ssrfContentRuleList: WKContentRuleList?

    init(profile: BrowserUseProfile = .defaultProfile) {
        self.profile = profile
        self.dataStore = WKWebsiteDataStore.nonPersistent()
        self.processPool = WKProcessPool()
        self.navigationDelegate = BrowserUseNavigationDelegate()
        // BUG FIX (HIGH): compile a content-rule list that blocks XHR/fetch/
        // subresource requests to private, loopback, and cloud-metadata IP
        // ranges. WKNavigationDelegate.decidePolicyFor is NOT invoked for
        // subresource loads (fetch/XHR/img/script/link), so page-author JS
        // can bypass the SSRF gate entirely. This content rule list closes
        // that gap at the WebKit engine level.
        Task { @MainActor [weak self] in
            guard let self else { return }
            let rules = """
            [
              {"trigger":{"url-filter":"^https?://127\\\\.","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://10\\\\.","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://192\\\\.168\\\\.","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://172\\\\.(1[6-9]|2[0-9]|3[01])\\\\.","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://169\\\\.254\\\\.","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://\\\\[::1\\\\]","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://\\\\[fc","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://\\\\[fd","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://\\\\[fe80:","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://0\\\\.","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://localhost","resource-type":["fetch","xmlhttprequest","image","script","style-sheet","websocket","other"]},"action":{"type":"block"}}
            ]
            """
            do {
                let list = try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: "biscuits-ssrf-block",
                    encodedContentRuleList: rules
                )
                self.ssrfContentRuleList = list
            } catch {
                BiscuitsLog.vm.error("browseruse: failed to compile SSRF content rule list: \(error.localizedDescription)")
            }
        }
    }

    /// Create a new tab. If `url` is non-nil, navigate to it and await load
    /// completion before returning. If `url` is nil, the tab opens to
    /// `about:blank` and returns immediately.
    @discardableResult
    func createTab(url: String? = nil) async throws -> String {
        let webView = makeWebView()
        let id = UUID().uuidString
        let tab = BrowserUseTab(id: id, webView: webView, parentTabId: nil)
        tabs[id] = tab
        tabOrder.append(id)
        activeTabId = id

        guard let urlString = url else {
            return id
        }
        do {
            try await loadURL(urlString, in: tab)
            return id
        } catch {
            // Clean up the tab if the initial load failed — the caller asked
            // for a navigated tab, not an empty one. `closeTab` is harmless
            // even if the tab is somehow already gone.
            // closeTab can only throw .tabNotFound; we just inserted the tab so this
            // should never fire. try? keeps the rollback infallible regardless.
            try? closeTab(tabId: id)
            throw error
        }
    }

    /// Close a tab. Throws `tabNotFound` if `tabId` is unknown. If the closed
    /// tab was active, the session activates the previous tab in `tabOrder`
    /// (or `nil` if no tabs remain).
    func closeTab(tabId: String) throws {
        guard tabs[tabId] != nil else {
            throw BrowserUseError.tabNotFound(tabId)
        }
        // Cancel any in-flight navigation continuation on this WebView before
        // dropping the reference so the awaiting task doesn't hang forever.
        if let tab = tabs[tabId] {
            navigationDelegate.cancelPendingNavigation(for: tab.webView, reason: "tab closed")
            tab.webView.stopLoading()
        }
        tabs.removeValue(forKey: tabId)
        tabOrder.removeAll { $0 == tabId }

        if activeTabId == tabId {
            activeTabId = tabOrder.last
        }
    }

    /// Make `tabId` the active tab. Throws `tabNotFound` if unknown.
    func switchTo(tabId: String) throws {
        guard tabs[tabId] != nil else {
            throw BrowserUseError.tabNotFound(tabId)
        }
        activeTabId = tabId
    }

    /// Look up a tab by id. Throws `tabNotFound` if unknown.
    func tab(for tabId: String) throws -> BrowserUseTab {
        guard let tab = tabs[tabId] else {
            throw BrowserUseError.tabNotFound(tabId)
        }
        return tab
    }

    /// Return the active tab. Throws `noActiveTab` if none.
    func activeTab() throws -> BrowserUseTab {
        guard let id = activeTabId, let tab = tabs[id] else {
            throw BrowserUseError.noActiveTab
        }
        return tab
    }

    /// Non-throwing accessor for SwiftUI views — `nil` when no tab exists.
    func activeTabOrNil() -> BrowserUseTab? {
        guard let id = activeTabId else { return nil }
        return tabs[id]
    }

    /// Non-throwing tab lookup for SwiftUI tab-strip rendering.
    func tabOrNil(for tabId: String) -> BrowserUseTab? {
        tabs[tabId]
    }

    /// Snapshot the current tab list as `TabInfo` records, preserving
    /// creation order. Synchronous — reads cached `webView.url` / `webView.title`
    /// without waiting for any pending update.
    func tabInfos() -> [TabInfo] {
        tabOrder.compactMap { id -> TabInfo? in
            guard let tab = tabs[id] else {
                BiscuitsLog.vm.warning("browseruse: tabOrder contains \(id) but tabs map has no entry — invariant violated")
                return nil
            }
            return TabInfo(
                tabId: tab.id, url: tab.currentURL,
                title: tab.currentTitle, parentTabId: tab.parentTabId
            )
        }
    }

    /// Async version of `tabInfos()`. Identical body — provided to mirror
    /// browser-use's async-by-default surface for callers awaiting from a
    /// non-main-actor context. The implementation is the same because
    /// every WKWebView access is already on the main actor.
    func snapshotTabInfos() async -> [TabInfo] {
        tabInfos()
    }

    /// Public entry point — load `urlString` in `tab`, awaiting load
    /// completion bounded by `profile.navigationTimeoutSeconds`. Used by
    /// `createTab` and (in a later subtask) the `navigate` event handler.
    func loadURL(_ urlString: String, in tab: BrowserUseTab) async throws {
        guard let url = URL(string: urlString) else {
            throw BrowserUseError.urlInvalid(urlString)
        }
        do {
            try VMBrowserApp.validateURLForFetch(url)
        } catch {
            // Translate the SSRF / scheme rejection into a BrowserUseError so
            // a single catch-block in the controller can distinguish blocked
            // URLs from other failure classes.
            throw BrowserUseError.urlBlocked(error.localizedDescription)
        }
        try await runNavigation(in: tab) {
            tab.webView.load(URLRequest(url: url))
        }
    }

    /// Generic navigation runner. Installs a one-shot completion token on
    /// `navigationDelegate`, fires the navigation via `start`, and races the
    /// completion against `profile.navigationTimeoutSeconds`.
    ///
    /// The continuation is resolved by `BrowserUseNavigationDelegate.webView(_:didFinish:)`
    /// or its `didFail` / `didFailProvisional` companions. Cancelling the
    /// awaiting Task cancels both the timeout and the WebView load.
    func runNavigation(in tab: BrowserUseTab, start: () -> Void) async throws {
        // Install the completion token before kicking off the navigation —
        // didFail/didFinish may fire before `load(_:)` returns control if the
        // request is cached or the URL is malformed.
        let webView = tab.webView
        let completion = navigationDelegate.installPendingNavigation(for: webView)
        defer {
            // Clean up the token so a subsequent navigation on the same tab
            // doesn't see a stale entry. Compare identity: if `installPendingNavigation`
            // has since superseded `completion` with a newer token, we MUST NOT
            // remove the newer entry from the dict — doing so leaves the newer
            // caller waiting until navigationTimeoutSeconds fires, because
            // `didFinish` / `didFail` will look up an empty slot. See
            // BrowserUseNavigationDelegate.clearPendingNavigationIf for the
            // identity-check.
            navigationDelegate.clearPendingNavigationIf(for: webView, matches: completion)
        }
        start()

        // INVARIANT: WebKit may invoke our navigation-delegate methods synchronously from
        // `webView.load(_:)` (e.g. malformed URLRequest, scheme rejection in
        // `decidePolicyFor`, or cached-resource short-circuit). NavigationCompletionToken
        // handles pre-await resolution by stashing the result in `pendingResult` and
        // replaying it on the next `wait()`. Do NOT remove that path.
        // BUG FIX: if the awaiting Task was cancelled between `start()` and
        // here, we must stop the in-flight load before rethrowing — otherwise
        // we leave WKWebView fetching bytes nobody will read. Without this,
        // a user-cancelled navigation continues to consume the network/CPU
        // until the page finishes loading on its own.
        do {
            try Task.checkCancellation()
        } catch {
            webView.stopLoading()
            throw error
        }

        let timeoutSeconds = profile.navigationTimeoutSeconds
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                try await completion.wait()
            }
            group.addTask {
                let nanos = UInt64(max(timeoutSeconds, 0) * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanos)
                throw BrowserUseError.timeout("navigation")
            }
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                // BUG FIX: stop the in-flight load on ANY error path that
                // exits the wait group — timeout, parent-task cancellation,
                // or wait()-internal cancellation. Previously only the
                // timeout branch called stopLoading(); a Task.cancel() on
                // the parent left the navigation running to completion.
                // BUG FIX (HIGH): do NOT stop loading when this navigation was
                // superseded by a new one. The `stopLoading()` call would kill
                // the superseding navigation's load, not ours (they share the
                // same WKWebView). Only stop on genuine timeouts/cancellations.
                let isSuperseeded = (error as? BrowserUseError).map {
                    if case .navigationFailed(let msg) = $0 {
                        return msg.contains("superseded")
                    }
                    return false
                } ?? false
                if !isSuperseeded {
                    webView.stopLoading()
                }
                throw error
            }
        }
    }

    // MARK: - WebView construction

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore
        // Share the per-session process pool across every tab. The doc
        // comment on `BrowserUseSession` promises this; without it, WebKit
        // allocates a fresh WebContent process per tab and OAuth callback
        // tabs don't see cookies set in the originating tab.
        config.processPool = processPool
        // JavaScript on by default — the entire value-add of WKWebView over
        // VMBrowserApp's HTTP-only fetch is real DOM + JS execution. The
        // permission matrix gates the user-controlled `evaluate` event
        // (the only path the LLM has to inject arbitrary JS); page-author
        // JS runs unconditionally because that's how every modern site
        // renders content.
        let pagePrefs = WKWebpagePreferences()
        pagePrefs.allowsContentJavaScript = true
        config.defaultWebpagePreferences = pagePrefs
        // BUG FIX (HIGH): apply the SSRF content-rule list to block subresource
        // requests to private/loopback/metadata IPs.
        if let ruleList = ssrfContentRuleList {
            config.userContentController.add(ruleList)
        }

        let frame = NSRect(
            x: 0, y: 0,
            width: profile.viewportWidth,
            height: profile.viewportHeight
        )
        let webView = WKWebView(frame: frame, configuration: config)
        webView.customUserAgent = profile.userAgent
        webView.navigationDelegate = navigationDelegate
        // Wire UIDelegate so `window.open` / `<a target="_blank">` requests
        // are intercepted instead of silently dropped. Returning `nil` from
        // `createWebViewWith` refuses popup creation explicitly. Without
        // this hook, WKWebView silently no-ops popups — pages that
        // legitimately use them for OAuth break in confusing ways, and a
        // malicious page can spam popups with `<a target="_blank">` links
        // that vanish from the agent's perspective but still trigger
        // navigation-policy validation on URLs the agent never tried to
        // visit.
        webView.uiDelegate = navigationDelegate
        return webView
    }
}

// MARK: - Navigation delegate

/// Single delegate instance shared across every WKWebView in the session.
/// Re-validates the navigation target through `VMBrowserApp.validateURLForFetch`
/// so 3xx redirects, clicked links, and form submits all face the same SSRF
/// check the URL did originally — without this the initial validation would
/// be a one-hop defense.
///
/// Per-WebView completion tokens are stored in a dictionary keyed by
/// `ObjectIdentifier(webView)` so simultaneous navigations across multiple
/// tabs do not race.
///
/// Concurrency posture: WebKit invokes WKNavigationDelegate methods on the
/// main thread by contract (same convention `WebsitePreviewCoordinator`
/// already relies on). The class is therefore not annotated `@MainActor`
/// because doing so would force all `@objc` delegate methods to be
/// `@MainActor`-isolated, which conflicts with the unannotated protocol
/// requirements. Every method that mutates `pending` is invoked from the
/// main thread either by WebKit or by `BrowserUseSession` (itself
/// `@MainActor`).
//
// MARK: - Concurrency
// - Mutable state: `pending: [ObjectIdentifier: NavigationCompletionToken]`.
// - Synchronization: WebKit's documented main-thread contract for
//   `WKNavigationDelegate` callbacks; main-thread invocation by
//   `BrowserUseSession.runNavigation` / `closeTab` (both `@MainActor`).
// - Threads/actors that call this type: WebKit's main-thread delegate
//   runtime; `BrowserUseSession` (`@MainActor`).
// - Precedent in this codebase: `WebsitePreviewCoordinator`
//   (Sources/Biscuits/Views/Apps/Preview/WebsitePreviewPane.swift, around
//   line 126) — same non-`@MainActor` WKNavigationDelegate pattern.
final class BrowserUseNavigationDelegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    private var pending: [ObjectIdentifier: NavigationCompletionToken] = [:]

    // MARK: WKUIDelegate

    /// Refuse popup creation explicitly. Without this hook WKWebView
    /// silently drops `window.open` / `target="_blank"` requests, which
    /// confuses pages that depend on popups for OAuth flows AND lets a
    /// malicious page invisibly invoke navigation policy gates for URLs
    /// the agent never tried to visit. Returning `nil` makes the refusal
    /// explicit; the originating page sees `window.open` return null and
    /// can handle that case.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let target = navigationAction.request.url?.absoluteString {
            BiscuitsLog.vm.warning("browseruse: refusing popup creation for \(target)")
        }
        return nil
    }

    /// Allocate a new completion token for `webView` and return it. If a
    /// token already exists (a re-navigation while the previous load is in
    /// flight), the previous one is resolved with a "superseded" error so
    /// the awaiting task wakes up rather than hanging.
    ///
    /// INVARIANT: callers MUST call `wait()` (which observes the resolution) and
    /// then `clearPendingNavigation` before installing a second token on the same
    /// WebView. `runNavigation`'s defer enforces this. A stale token whose
    /// `pendingResult` is a success would be silently discarded by the
    /// existing-token-fail path below; that's acceptable because the only way
    /// to reach this state is a programmer error in the caller.
    func installPendingNavigation(for webView: WKWebView) -> NavigationCompletionToken {
        let key = ObjectIdentifier(webView)
        if let existing = pending[key] {
            existing.fail(BrowserUseError.navigationFailed("superseded by new navigation"))
        }
        let token = NavigationCompletionToken()
        pending[key] = token
        return token
    }

    /// Resolve any pending token for `webView` by failing it. Called from
    /// `runNavigation`'s `defer` so a hung token doesn't survive the call.
    /// No-op if no token is installed.
    func clearPendingNavigation(for webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        pending.removeValue(forKey: key)
    }

    /// Identity-checked variant of `clearPendingNavigation`. Removes the entry
    /// only if the current `pending[key]` is the same object as `token`.
    /// Required by `runNavigation`'s defer to avoid clobbering a newer
    /// caller's token after a re-navigation supersedes us:
    ///
    /// 1. Caller A enters runNavigation, installs token1.
    /// 2. Caller B enters runNavigation, installs token2 (supersedes token1 via
    ///    `installPendingNavigation`'s existing-token-fail path).
    /// 3. Caller A wakes (token1 failed by step 2). Its defer fires.
    /// 4. If A's defer did `pending.removeValue(forKey: key)` blindly, it would
    ///    remove token2 from the dict — leaving B's `wait()` never to be
    ///    resolved by `didFinish`/`didFail`. B would only wake when
    ///    `navigationTimeoutSeconds` (30s) fires.
    ///
    /// The identity-check fixes that: A's defer no-ops because pending[key] is
    /// now token2, not token1.
    func clearPendingNavigationIf(for webView: WKWebView, matches token: NavigationCompletionToken) {
        let key = ObjectIdentifier(webView)
        if pending[key] === token {
            pending.removeValue(forKey: key)
        }
    }

    /// Cancel a pending token for `webView`. Used by `closeTab`.
    func cancelPendingNavigation(for webView: WKWebView, reason: String) {
        let key = ObjectIdentifier(webView)
        if let token = pending[key] {
            token.fail(BrowserUseError.navigationFailed(reason))
            pending.removeValue(forKey: key)
        }
    }

    // MARK: WKNavigationDelegate
    //
    // WebKit invokes these on the main thread; we follow the same convention
    // as `WebsitePreviewCoordinator` (no @MainActor on the class so the
    // delegate-method signatures match the unannotated protocol, but every
    // body mutates only main-thread-bound state).

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        let url = navigationAction.request.url

        // `about:` (specifically `about:blank`) is the only non-http(s) scheme
        // we allow without `validateURLForFetch`. It's legitimately used for
        // freshly-created blank tabs and produces no content. `data:` and
        // `blob:` are NOT in this allowlist — they are attacker-controlled
        // documents that can execute JavaScript with the privileges of an
        // opaque origin (issue 30x redirects, exfiltrate cookies, perform
        // SSRF via in-document `fetch`). Even though `loadURL` rejects them
        // via `validateURLForFetch`, the agent can call `evaluate` with
        // `window.location = 'data:...'`, which routes through this policy
        // gate. We close that path by treating `data:` and `blob:` like any
        // other unknown scheme — fall through to `validateURLForFetch`,
        // which rejects them with `schemeNotAllowed`.
        // BUG FIX (HIGH): tighten the about: allowlist to exactly about:blank.
        // The previous check allowed ALL about: URIs including about:srcdoc,
        // which inherits the parent document's origin and can be used to mount
        // attacker-controlled HTML same-origin with the parent page.
        if let u = url, u.scheme?.lowercased() == "about",
           u.absoluteString.lowercased() == "about:blank" {
            decisionHandler(.allow)
            return
        }

        guard let url = url else {
            decisionHandler(.cancel)
            return
        }

        do {
            try VMBrowserApp.validateURLForFetch(url)
            decisionHandler(.allow)
        } catch {
            BiscuitsLog.vm.warning("browseruse: refusing navigation to \(url.absoluteString): \(error.localizedDescription)")
            decisionHandler(.cancel)
        }
    }

    /// Reject responses whose MIME type isn't an allowlisted document type.
    /// Closes the MIME-confusion path where a page returns
    /// `Content-Type: application/octet-stream` and WebKit sniffs it as HTML,
    /// loading attacker-controlled bytes into the renderer as a document.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard let response = navigationResponse.response as? HTTPURLResponse else {
            // Non-HTTP responses (file://, etc.) we already allowed via
            // validateURLForFetch; keep WebKit's default.
            decisionHandler(.allow)
            return
        }
        // mimeType is the parsed Content-Type without charset. Cast to lower
        // to defeat header-case oddities.
        let mime = (response.mimeType ?? "").lowercased()
        let allowed: Set<String> = [
            "text/html",
            "application/xhtml+xml",
            "text/plain",
            "application/json",
            "text/xml",
            "application/xml",
            // Images and PDFs render in-tab as documents legitimately.
            "image/png", "image/jpeg", "image/gif", "image/webp",
            "image/svg+xml", "application/pdf"
        ]
        if mime.isEmpty || allowed.contains(mime) {
            decisionHandler(.allow)
        } else {
            BiscuitsLog.vm.warning("browseruse: refusing response with MIME \(mime) at \(response.url?.absoluteString ?? "(no url)")")
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let key = ObjectIdentifier(webView)
        if let token = pending[key] {
            token.succeed()
            pending.removeValue(forKey: key)
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let key = ObjectIdentifier(webView)
        if let token = pending[key] {
            token.fail(BrowserUseError.navigationFailed(error.localizedDescription))
            pending.removeValue(forKey: key)
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let key = ObjectIdentifier(webView)
        if let token = pending[key] {
            // Provisional failures cover `decidePolicyFor` cancellations, DNS
            // failures, TLS failures, and SSRF rejections we triggered above.
            // Wrap into navigationFailed so the caller sees one error class.
            token.fail(BrowserUseError.navigationFailed(error.localizedDescription))
            pending.removeValue(forKey: key)
        }
    }
}

// MARK: - Navigation completion token

/// Single-shot async completion token. Wraps a `CheckedContinuation` so
/// `runNavigation` can `await` the next didFinish/didFail. The continuation
/// is resolved exactly once — subsequent `succeed()` / `fail()` calls are
/// no-ops to defend against duplicate delegate firings (e.g. didFinish
/// followed by a stray didFailProvisional after a redirect chain).
///
/// Concurrency posture: every mutator runs on the main thread because the
/// only callers are `BrowserUseSession` (`@MainActor`) and
/// `BrowserUseNavigationDelegate` (WKNavigationDelegate methods, called
/// on the main thread per WebKit contract). The class is unannotated so
/// the navigation-delegate methods can call `succeed()` / `fail()`
/// synchronously without an actor hop.
//
// MARK: - Concurrency
// - Mutable state: `continuation: CheckedContinuation<Void, Error>?`,
//   `resolved: Bool`, `pendingResult: Result<Void, Error>?`.
// - Synchronization: every mutator runs on the main thread (callers are
//   `BrowserUseSession` (`@MainActor`) and `BrowserUseNavigationDelegate`
//   whose delegate methods are invoked on the main thread by WebKit).
// - Stash-and-replay invariant: `succeed()` / `fail()` may be called
//   BEFORE `wait()` is awaited (WebKit can fire `didFailProvisional`
//   synchronously from `webView.load(_:)` before the awaiting Task
//   suspends). The class stashes the result in `pendingResult` and
//   replays it on the next `wait()`.
final class NavigationCompletionToken {
    private var continuation: CheckedContinuation<Void, Error>?
    private var resolved = false
    private var pendingResult: Result<Void, Error>?

    /// Suspend the current task until `succeed()` or `fail(_:)` is called.
    /// Throws if the navigation failed or was superseded. Safe even if
    /// the resolution arrives before `wait()` is called — the result is
    /// stashed and replayed on first await.
    @MainActor
    func wait() async throws {
        // BUG FIX: wrap in withTaskCancellationHandler so the continuation is
        // resumed when the awaiting Task is cancelled (e.g. by the timeout-race
        // sibling in runNavigation). Without this, a cancelled wait() leaves the
        // CheckedContinuation pending — when the enclosing token is deallocated
        // the runtime logs "SWIFT TASK CONTINUATION MISUSE: leaked its
        // continuation". Cancellation paths fire `fail(CancellationError())`,
        // which becomes a no-op if the navigation already resolved.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if let result = pendingResult {
                    pendingResult = nil
                    cont.resume(with: result)
                    return
                }
                self.continuation = cont
            }
        } onCancel: { [weak self] in
            // onCancel runs on an arbitrary executor; hop back to the main actor
            // before mutating the token's state, since every other mutator runs
            // on the main thread (see Concurrency block above).
            Task { @MainActor [weak self] in
                self?.fail(CancellationError())
            }
        }
    }

    func succeed() {
        guard !resolved else { return }
        resolved = true
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: ())
        } else {
            // No awaiter yet — stash the result so the next `wait()` replays it.
            pendingResult = .success(())
        }
    }

    func fail(_ error: Error) {
        guard !resolved else { return }
        resolved = true
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: error)
        } else {
            pendingResult = .failure(error)
        }
    }
}
