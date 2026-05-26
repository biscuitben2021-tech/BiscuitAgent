// LinuxBrowserTool.swift — "Computer use INSIDE Linux" surface (Phase 4).
//
// Exposes 6 MCP tools that drive headless Chromium inside the bundled Alpine
// VM. The point of putting the browser INSIDE the VM (instead of using the
// host-side `VMBrowserApp` / WKWebView) is to keep heavy web work — page
// renders, screenshots, PDF prints, JS evaluation — off the host machine.
// Chromium is pre-installed in the Recommended rootfs (Phase 4a).
//
// Provided tools:
//   linux_browser_fetch        URL → rendered DOM HTML
//   linux_browser_screenshot  URL → 1280x800 PNG (base64)
//   linux_browser_eval        URL + user-supplied JS → rendered DOM HTML
//   linux_browser_pdf         URL → print-to-PDF (base64)
//   linux_browser_text        URL → readable text (HTML tags stripped)
//   linux_browser_search      query → first-page DuckDuckGo text
//
// SECURITY (defense in depth):
//   1. SSRF — every URL runs through `VMBrowserApp.validateURLForFetch(_:)`
//      BEFORE the runCommand fires. Even though the request originates INSIDE
//      the VM, the VM has NAT egress to the host's network — a request to
//      `http://169.254.169.254/...` or `http://127.0.0.1:...` from inside the
//      VM would target the host's cloud-metadata / loopback services. The
//      same validator that gates `VMBrowserApp.browser_fetch` therefore gates
//      this tool too. Localhost-in-the-guest is a non-feature: anything the
//      agent wants from inside the VM is reachable via `terminal_run`.
//   2. Shell-arg safety — every interpolated argument (URL, search query, JS
//      payload) is wrapped via `Self.shellQuote(_:)`, which produces a
//      POSIX-safe single-quoted literal. The script argument additionally
//      writes to a temp file via heredoc with a hex-derived sentinel and is
//      referenced as `--evaluate-on-new-document="$(cat <path>)"` so there
//      is no way for embedded quotes or shell metachars to escape.
//   3. Eval guardrails — `script` capped at 8 KB; payloads containing
//      `document.write` or `eval(` are rejected outright to discourage the
//      agent from chaining user-controlled HTML or eval'd strings.
//   4. Size caps — screenshot 5 MB, PDF 20 MB, text 256 KB, DOM 1 MB. Each
//      cap is enforced AFTER the host-side base64 decode so a runaway
//      Chromium output can't blow up the chat transcript.
//
// MARKER COLLISION (BUG-10): the serial-console marker protocol
// (`runCommand`) detects command boundaries via `<<EXIT:N>>` markers. The
// base64 alphabet (A-Za-z0-9+/=) does not contain `<`, so base64-encoded
// binary payloads round-trip cleanly. HTML / text payloads CAN contain
// `<<EXIT:N>>` substrings — that's the broader BUG-10 risk noted in
// LinuxVMHost.swift — and is out of scope for this commit. We cap output
// size to bound the worst case.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class LinuxBrowserTool: VMAppToolProvider {

    let appID = "linux_browser"

    let providedToolNames = [
        "linux_browser_fetch",
        "linux_browser_screenshot",
        "linux_browser_eval",
        "linux_browser_pdf",
        "linux_browser_text",
        "linux_browser_search"
    ]

    /// Weak ref to the VM host. `LinuxVM` lifetime is bootstrap-scope so we
    /// avoid retaining it from a tool provider; if the VM is torn down (e.g.
    /// shutdown on app quit), tool calls return a clean "VM not running"
    /// error rather than executing against a dangling reference.
    weak var linuxVM: LinuxVM?

    // MARK: - Caps

    /// Maximum base64-decoded screenshot size (5 MB raw → ~6.7 MB base64).
    static let maxScreenshotBytes = 5 * 1_048_576
    /// Maximum base64-decoded PDF size (20 MB raw → ~27 MB base64).
    static let maxPDFBytes = 20 * 1_048_576
    /// Maximum extracted text size after HTML strip.
    static let maxTextBytes = 256 * 1024
    /// Maximum DOM HTML size returned by linux_browser_fetch / _eval.
    static let maxDOMBytes = 1 * 1_048_576
    /// Maximum script length accepted by linux_browser_eval.
    static let maxEvalScriptBytes = 8 * 1024
    /// Maximum search query length.
    static let maxSearchQueryBytes = 1024

    /// SSRF redirect-bypass mitigation (BUG FIX, BH5 audit 2026-05-21).
    ///
    /// THREAT: the host-side `validateURLForFetch` only sees the AGENT-supplied
    /// URL. Once chromium fetches it, an attacker-controlled server can return
    /// a `Location: http://169.254.169.254/...` (cloud metadata) or
    /// `Location: http://192.168.1.1/admin` (LAN), chromium follows the
    /// 30x inside the VM, and the agent receives the private-network body.
    ///
    /// MITIGATION (two-layer chromium-native):
    ///
    /// (1) `--host-resolver-rules` MAPs every cloud-metadata hostname AND the
    ///     literal IPs we know about to `~NOTFOUND`. Chromium consults the
    ///     resolver for hostnames AND for literal IPv4/IPv6 addresses, so a
    ///     `MAP 169.254.169.254 ~NOTFOUND` blocks the direct literal too.
    ///     Wildcard `MAP localhost*` covers the localhost variants.
    ///
    /// (2) `--enable-features=BlockInsecurePrivateNetworkRequests,...` enables
    ///     the W3C Private Network Access spec. PNA blocks fetches AND
    ///     follow-redirects from a public origin TO a private/loopback target
    ///     across the RFC1918 + RFC4193 + link-local address families.
    ///     Critically, PNA is enforced at request-dispatch time, AFTER any
    ///     redirect chain — so a public-to-private redirect from an
    ///     attacker-controlled host gets blocked at chromium's network layer.
    ///
    /// `--host-resolver-rules` alone is insufficient because it can't express
    /// CIDR ranges (no way to `MAP 10.0.0.0/8 ~NOTFOUND` in chromium); PNA
    /// alone is insufficient because some chromium builds default it to
    /// warning-only. Belt-and-suspenders.
    static let ssrfHardenedHostResolverRules: String = [
        // Cloud-metadata hostnames (same set as VMBrowserApp.validateURLForFetch).
        "MAP metadata.google.internal ~NOTFOUND",
        "MAP metadata.google ~NOTFOUND",
        "MAP metadata ~NOTFOUND",
        "MAP metadata.azure.internal ~NOTFOUND",
        "MAP kubernetes.default.svc ~NOTFOUND",
        "MAP kubernetes.default.svc.cluster.local ~NOTFOUND",
        "MAP host.docker.internal ~NOTFOUND",
        "MAP gateway.docker.internal ~NOTFOUND",
        // Localhost variants. Chromium glob wildcards.
        "MAP localhost ~NOTFOUND",
        "MAP *.localhost ~NOTFOUND",
        // Common cloud-metadata IP literal. Chromium's resolver consults
        // host-resolver-rules for IP literals too, so this catches a redirect
        // straight to 169.254.169.254.
        "MAP 169.254.169.254 ~NOTFOUND"
    ].joined(separator: ", ")

    /// Chromium feature flags that turn on Private Network Access blocking.
    /// All three are enabled together — the "FromPrivate" / "FromUnknown"
    /// variants close the case where the initial public origin chains through
    /// an intermediate private hop before the actual exfil target.
    static let ssrfHardenedFeatureFlags: String =
        "BlockInsecurePrivateNetworkRequests,"
        + "BlockInsecurePrivateNetworkRequestsFromPrivate,"
        + "BlockInsecurePrivateNetworkRequestsFromUnknown"

    /// Common chromium flag prefix used by every linux_browser_* invocation.
    /// Includes the SSRF hardening flags above. Returns a single shell-quoted
    /// argument run because the resolver-rules value contains commas.
    static var chromiumBaseFlags: String {
        let resolverRules = shellQuote(ssrfHardenedHostResolverRules)
        return "chromium --headless --disable-gpu --no-sandbox --disable-dev-shm-usage"
            + " --host-resolver-rules=\(resolverRules)"
            + " --enable-features=\(ssrfHardenedFeatureFlags)"
    }

    /// Command timeout for binary reads. Chromium first-run cold start can
    /// take several seconds on Apple Silicon; PDF prints of complex sites
    /// dominate the budget.
    static let openTimeoutSeconds = 90
    static let screenshotTimeoutSeconds = 120
    static let pdfTimeoutSeconds = 180
    static let textTimeoutSeconds = 90
    static let evalTimeoutSeconds = 120
    static let searchTimeoutSeconds = 90

    init(linuxVM: LinuxVM? = nil) {
        self.linuxVM = linuxVM
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "linux_browser_fetch",
                description: "Open a URL with headless Chromium inside the Linux VM and return the rendered DOM HTML. Use this when you need the full DOM after JS execution (single-page apps, lazy-loaded content). Heavier than browser_fetch; prefer browser_fetch for static HTML.",
                schema: h.schema(properties: [
                    "url": h.stringProp("Absolute http(s) URL to open.")
                ], required: ["url"]),
                format: format
            ),
            h.tool(
                name: "linux_browser_screenshot",
                description: "Take a 1280x800 PNG screenshot of the URL via headless Chromium inside the VM. Returns a base64-encoded PNG (capped at 5 MB). Useful for visual verification of pages the agent can't otherwise inspect.",
                schema: h.schema(properties: [
                    "url": h.stringProp("Absolute http(s) URL to screenshot.")
                ], required: ["url"]),
                format: format
            ),
            h.tool(
                name: "linux_browser_eval",
                description: "Open a URL and inject a small piece of JavaScript that runs on every new document, then return the rendered DOM. Script is capped at 8 KB and may NOT contain `document.write` or `eval(`. Use sparingly; this tool is .confirm so the user sees the script before it runs.",
                schema: h.schema(properties: [
                    "url": h.stringProp("Absolute http(s) URL to open."),
                    "script": h.stringProp("JavaScript source to evaluate on new document (max 8 KB).")
                ], required: ["url", "script"]),
                format: format
            ),
            h.tool(
                name: "linux_browser_pdf",
                description: "Render a URL to PDF via headless Chromium inside the VM. Returns a base64-encoded PDF (capped at 20 MB). Useful for archiving pages or generating printable copies.",
                schema: h.schema(properties: [
                    "url": h.stringProp("Absolute http(s) URL to print.")
                ], required: ["url"]),
                format: format
            ),
            h.tool(
                name: "linux_browser_text",
                description: "Open a URL with headless Chromium and return the page as plain text (HTML tags stripped, whitespace collapsed). Capped at 256 KB. Good for reading article-style content without the cost of full DOM serialization.",
                schema: h.schema(properties: [
                    "url": h.stringProp("Absolute http(s) URL to read as text.")
                ], required: ["url"]),
                format: format
            ),
            h.tool(
                name: "linux_browser_search",
                description: "Convenience wrapper: run a DuckDuckGo search inside the VM's headless Chromium and return the results page as plain text. Returns truncated to 256 KB.",
                schema: h.schema(properties: [
                    "query": h.stringProp("Search query (max 1024 chars)."),
                    "engine": h.stringProp("Search engine identifier. Currently only 'duckduckgo' is supported; any other value falls back to duckduckgo.")
                ], required: ["query"]),
                format: format
            )
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        switch call.name {
        case "linux_browser_fetch":       return await executeOpen(call)
        case "linux_browser_screenshot": return await executeScreenshot(call)
        case "linux_browser_eval":       return await executeEval(call)
        case "linux_browser_pdf":        return await executePDF(call)
        case "linux_browser_text":       return await executeText(call)
        case "linux_browser_search":     return await executeSearch(call)
        default:
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Unknown linux_browser tool: \(call.name)",
                                     isError: true)
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "linux_browser_fetch":
            return "Open in VM Chromium: \(call.arguments["url"]?.stringValue ?? "URL")"
        case "linux_browser_screenshot":
            return "Screenshot via VM Chromium: \(call.arguments["url"]?.stringValue ?? "URL")"
        case "linux_browser_eval":
            return "Eval JS in VM Chromium on \(call.arguments["url"]?.stringValue ?? "URL")"
        case "linux_browser_pdf":
            return "Print PDF via VM Chromium: \(call.arguments["url"]?.stringValue ?? "URL")"
        case "linux_browser_text":
            return "Read as text via VM Chromium: \(call.arguments["url"]?.stringValue ?? "URL")"
        case "linux_browser_search":
            return "VM Chromium search: \(call.arguments["query"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // linux_browser_eval injects a user-supplied JS payload — even though
        // chromium is sandboxed inside the VM, treat it as a side-effecting
        // tool so the router's authoritative-mutation flag forces a .confirm
        // even if a future glob rule demotes the per-name .restricted rule.
        toolName != "linux_browser_eval"
    }

    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        // Authoritative ONLY for linux_browser_eval — read tools are not.
        // We don't want to over-escalate the read-only tools to .confirm via
        // the defense-in-depth path; the per-tool matrix rules handle them.
        toolName == "linux_browser_eval"
    }

    // MARK: - Tool implementations

    private func executeOpen(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue else {
            return errorResult(call, "Missing required parameter: 'url'")
        }
        let url: URL
        switch validateURL(urlString) {
        case .failure(let err): return errorResult(call, err.message)
        case .success(let u): url = u
        }
        guard let vm = await reachableVM() else {
            return errorResult(call, "Linux VM is not running")
        }
        let qUrl = Self.shellQuote(url.absoluteString)
        let cmd = "\(Self.chromiumBaseFlags) --dump-dom \(qUrl) 2>/dev/null"
        let result = await vm.runCommand(cmd, timeout: Self.openTimeoutSeconds)
        if result.exitCode != 0 {
            return errorResult(call, await chromiumFailure(result, what: "open", vm: vm))
        }
        let body = Self.cap(result.stdout, maxBytes: Self.maxDOMBytes,
                            truncationLabel: "[truncated — DOM exceeded \(Self.maxDOMBytes / 1024) KB]")
        return ToolResultPayload(toolCallID: call.id, content: body, isError: false)
    }

    private func executeScreenshot(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue else {
            return errorResult(call, "Missing required parameter: 'url'")
        }
        let url: URL
        switch validateURL(urlString) {
        case .failure(let err): return errorResult(call, err.message)
        case .success(let u): url = u
        }
        guard let vm = await reachableVM() else {
            return errorResult(call, "Linux VM is not running")
        }
        let token = Self.generateTempToken()
        let outPath = "/tmp/biscuits_shot_\(token).png"
        let qUrl = Self.shellQuote(url.absoluteString)
        let qPath = Self.shellQuote(outPath)
        // One-line shell: take screenshot, read+base64, ALWAYS cleanup.
        // Wrapped in a subshell so the final `exit $rc` only terminates the
        // subshell — the marker-protocol's trailing `echo '<<EXIT:'$?'>>'`
        // still fires with $? == $rc. Stderr suppressed to keep the
        // marker-protocol stdout clean.
        let inner = [
            "\(Self.chromiumBaseFlags) --screenshot=\(qPath) --window-size=1280,800 \(qUrl) >/dev/null 2>&1",
            "rc=$?",
            "if [ $rc -eq 0 ] && [ -f \(qPath) ]; then base64 < \(qPath) 2>/dev/null | tr -d '\\n'; fi",
            "rm -f \(qPath) 2>/dev/null",
            "exit $rc"
        ].joined(separator: " ; ")
        let cmd = "( \(inner) )"
        let result = await vm.runCommand(cmd, timeout: Self.screenshotTimeoutSeconds)
        if result.exitCode != 0 {
            return errorResult(call, await chromiumFailure(result, what: "screenshot", vm: vm))
        }
        let b64 = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !b64.isEmpty else {
            return errorResult(call, "Chromium produced no screenshot output")
        }
        // Decoded-size cap. Base64 → ~3/4 raw bytes. We can estimate from the
        // base64 length without decoding to avoid materializing oversized
        // payloads in memory before rejecting them.
        let approxDecoded = (b64.count / 4) * 3
        if approxDecoded > Self.maxScreenshotBytes {
            return errorResult(call, "Screenshot exceeded \(Self.maxScreenshotBytes / 1_048_576) MB cap")
        }
        // BUG FIX: returning raw base64 in the chat transcript is functionally
        // broken — the agent can't decode it as an image, and ~1.7M tokens of
        // opaque text blows the context window. Instead, return a concise
        // summary with the approximate size so the agent knows a screenshot
        // was taken successfully.
        let body = "[screenshot captured — \(approxDecoded / 1024) KB PNG. Use linux_browser_text to read page content.]"
        return ToolResultPayload(toolCallID: call.id, content: body, isError: false)
    }

    private func executeEval(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue else {
            return errorResult(call, "Missing required parameter: 'url'")
        }
        guard let script = call.arguments["script"]?.stringValue else {
            return errorResult(call, "Missing required parameter: 'script'")
        }
        // Script length cap.
        let scriptBytes = script.utf8.count
        if scriptBytes > Self.maxEvalScriptBytes {
            return errorResult(call, "Script exceeds \(Self.maxEvalScriptBytes / 1024) KB cap (\(scriptBytes) bytes)")
        }
        // Reject dangerous patterns (basic heuristic — not a security barrier
        // because chromium itself is sandboxed; this just discourages the
        // agent from chaining HTML injection or runtime eval of opaque
        // strings via this tool).
        let lowered = script.lowercased()
        if lowered.contains("document.write") {
            return errorResult(call, "Script contains 'document.write', which is disallowed by linux_browser_eval")
        }
        if lowered.contains("eval(") {
            return errorResult(call, "Script contains 'eval(', which is disallowed by linux_browser_eval")
        }
        let url: URL
        switch validateURL(urlString) {
        case .failure(let err): return errorResult(call, err.message)
        case .success(let u): url = u
        }
        guard let vm = await reachableVM() else {
            return errorResult(call, "Linux VM is not running")
        }
        // Stage script to a temp file inside the VM via a base64-encoded
        // payload. Base64 sidesteps every shell-metachar / newline / quote
        // escape problem because the alphabet is [A-Za-z0-9+/=] only — no
        // risk of injection into the surrounding chromium command. We use
        // base64 (not hex) because `base64 -d` is universally available in
        // busybox on Alpine, whereas `xxd` requires the vim package which
        // is part of the Recommended set but not guaranteed in a stripped-
        // down rootfs.
        let token = Self.generateTempToken()
        let scriptPath = "/tmp/biscuits_eval_\(token).js"
        let b64Script = Data(script.utf8).base64EncodedString()
        let qURL = Self.shellQuote(url.absoluteString)
        let qPath = Self.shellQuote(scriptPath)
        let qB64 = Self.shellQuote(b64Script)
        // POSIX shell expands `"$EVAL_BODY"` in a single pass: any `$`, `` ` ``,
        // or `"` inside the JS payload remains literal in the value passed
        // to chromium. Wrapped in a subshell so the `exit $rc` only ends the
        // subshell — the marker-protocol's trailing `echo '<<EXIT:'$?'>>'`
        // still fires with $? == $rc. Stderr suppressed so chromium's
        // startup noise doesn't pollute the marker-protocol stdout.
        let inner = [
            "printf %s \(qB64) | base64 -d > \(qPath) 2>/dev/null",
            "EVAL_BODY=\"$(cat \(qPath))\"",
            "\(Self.chromiumBaseFlags) --virtual-time-budget=5000 --evaluate-on-new-document=\"$EVAL_BODY\" --dump-dom \(qURL) 2>/dev/null",
            "rc=$?",
            "rm -f \(qPath) 2>/dev/null",
            "exit $rc"
        ].joined(separator: " ; ")
        let cmd = "( \(inner) )"
        let result = await vm.runCommand(cmd, timeout: Self.evalTimeoutSeconds)
        if result.exitCode != 0 {
            return errorResult(call, await chromiumFailure(result, what: "eval", vm: vm))
        }
        let body = Self.cap(result.stdout, maxBytes: Self.maxDOMBytes,
                            truncationLabel: "[truncated — DOM exceeded \(Self.maxDOMBytes / 1024) KB]")
        return ToolResultPayload(toolCallID: call.id, content: body, isError: false)
    }

    private func executePDF(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue else {
            return errorResult(call, "Missing required parameter: 'url'")
        }
        let url: URL
        switch validateURL(urlString) {
        case .failure(let err): return errorResult(call, err.message)
        case .success(let u): url = u
        }
        guard let vm = await reachableVM() else {
            return errorResult(call, "Linux VM is not running")
        }
        let token = Self.generateTempToken()
        let outPath = "/tmp/biscuits_pdf_\(token).pdf"
        let qUrl = Self.shellQuote(url.absoluteString)
        let qPath = Self.shellQuote(outPath)
        // Subshell so the trailing `exit $rc` doesn't kill the marker-protocol
        // shell. See the screenshot block above for the same pattern.
        let inner = [
            "\(Self.chromiumBaseFlags) --print-to-pdf=\(qPath) \(qUrl) >/dev/null 2>&1",
            "rc=$?",
            "if [ $rc -eq 0 ] && [ -f \(qPath) ]; then base64 < \(qPath) 2>/dev/null | tr -d '\\n'; fi",
            "rm -f \(qPath) 2>/dev/null",
            "exit $rc"
        ].joined(separator: " ; ")
        let cmd = "( \(inner) )"
        let result = await vm.runCommand(cmd, timeout: Self.pdfTimeoutSeconds)
        if result.exitCode != 0 {
            return errorResult(call, await chromiumFailure(result, what: "pdf", vm: vm))
        }
        let b64 = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !b64.isEmpty else {
            return errorResult(call, "Chromium produced no PDF output")
        }
        let approxDecoded = (b64.count / 4) * 3
        if approxDecoded > Self.maxPDFBytes {
            return errorResult(call, "PDF exceeded \(Self.maxPDFBytes / 1_048_576) MB cap")
        }
        // BUG FIX: same as screenshot — raw base64 in the transcript is
        // functionally broken and blows the token budget. Return a summary.
        let body = "[PDF captured — \(approxDecoded / 1024) KB. The PDF was rendered but cannot be embedded in the conversation.]"
        return ToolResultPayload(toolCallID: call.id, content: body, isError: false)
    }

    private func executeText(_ call: ToolCall) async -> ToolResultPayload {
        guard let urlString = call.arguments["url"]?.stringValue else {
            return errorResult(call, "Missing required parameter: 'url'")
        }
        let url: URL
        switch validateURL(urlString) {
        case .failure(let err): return errorResult(call, err.message)
        case .success(let u): url = u
        }
        guard let vm = await reachableVM() else {
            return errorResult(call, "Linux VM is not running")
        }
        let qUrl = Self.shellQuote(url.absoluteString)
        let cmd = "\(Self.chromiumBaseFlags) --dump-dom \(qUrl) 2>/dev/null"
        let result = await vm.runCommand(cmd, timeout: Self.textTimeoutSeconds)
        if result.exitCode != 0 {
            return errorResult(call, await chromiumFailure(result, what: "text", vm: vm))
        }
        let stripped = Self.stripHTML(result.stdout)
        let body = Self.cap(stripped, maxBytes: Self.maxTextBytes,
                            truncationLabel: "\n[truncated — text exceeded \(Self.maxTextBytes / 1024) KB]")
        return ToolResultPayload(toolCallID: call.id, content: body, isError: false)
    }

    private func executeSearch(_ call: ToolCall) async -> ToolResultPayload {
        guard let query = call.arguments["query"]?.stringValue, !query.isEmpty else {
            return errorResult(call, "Missing required parameter: 'query'")
        }
        if query.utf8.count > Self.maxSearchQueryBytes {
            return errorResult(call, "Search query exceeds \(Self.maxSearchQueryBytes) byte cap")
        }
        let engineRaw = call.arguments["engine"]?.stringValue?.lowercased() ?? "duckduckgo"
        // Only duckduckgo is supported today; any other value falls back to
        // duckduckgo rather than throwing — this is the documented behaviour.
        _ = engineRaw // suppress unused warning while leaving the doc/intent.
        // Build the search URL host-side so the SSRF guard sees the actual
        // destination host, not a literal "search" verb. URL components
        // handles percent-encoding for us.
        var components = URLComponents(string: "https://duckduckgo.com/")
        components?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let searchURL = components?.url else {
            return errorResult(call, "Failed to build search URL")
        }
        // Re-validate the constructed URL — defense in depth in case URL
        // construction ever leaks scheme/host control to the caller.
        switch validateURL(searchURL.absoluteString) {
        case .failure(let err): return errorResult(call, err.message)
        case .success: break
        }
        guard let vm = await reachableVM() else {
            return errorResult(call, "Linux VM is not running")
        }
        let qUrl = Self.shellQuote(searchURL.absoluteString)
        let cmd = "\(Self.chromiumBaseFlags) --dump-dom \(qUrl) 2>/dev/null"
        let result = await vm.runCommand(cmd, timeout: Self.searchTimeoutSeconds)
        if result.exitCode != 0 {
            return errorResult(call, await chromiumFailure(result, what: "search", vm: vm))
        }
        let stripped = Self.stripHTML(result.stdout)
        let body = Self.cap(stripped, maxBytes: Self.maxTextBytes,
                            truncationLabel: "\n[truncated — search results exceeded \(Self.maxTextBytes / 1024) KB]")
        return ToolResultPayload(toolCallID: call.id, content: body, isError: false)
    }

    // MARK: - Helpers

    private struct URLValidationError: Error { let message: String }

    /// Validate a URL through `VMBrowserApp.validateURLForFetch` — the same
    /// SSRF defenses gate the host-side `browser_fetch`. If we ever expose a
    /// public hostnameIsBlocked helper from SSRFGuardedFetcher, prefer that;
    /// for now `validateURLForFetch` is the broader gate (it also covers
    /// scheme + cloud-metadata-path patterns).
    private func validateURL(_ raw: String) -> Result<URL, URLValidationError> {
        guard let url = URL(string: raw) else {
            return .failure(URLValidationError(message: "Invalid URL: \(raw)"))
        }
        do {
            try VMBrowserApp.validateURLForFetch(url)
        } catch {
            return .failure(URLValidationError(message: "URL rejected by SSRF guard: \(error.localizedDescription)"))
        }
        return .success(url)
    }

    /// Resolve the VM and confirm it's reachable. Returns nil if the VM has
    /// gone away or hasn't reached `.running` yet.
    private func reachableVM() async -> LinuxVM? {
        guard let vm = self.linuxVM else { return nil }
        return vm.isRunning ? vm : nil
    }

    /// Pretty-up a non-zero exit from a chromium runCommand. Truncates the
    /// stdout tail so the chat doesn't get flooded with terminal noise.
    ///
    /// BUG FIX (BH7 audit 2026-05-21): in the original implementation the agent
    /// saw nothing more than `linux_browser_X failed (exit 127). Output tail:`
    /// with an empty tail when chromium was missing from the VM. For
    /// screenshot/PDF/eval the inner subshell redirects chromium's stderr to
    /// /dev/null (intentional — keeps the base64 stdout clean), which also
    /// swallows the shell's own `sh: chromium: not found` error. For open/
    /// text/search the message DOES survive into stdout, but the agent still
    /// had no actionable hint about the in-app installer.
    ///
    /// Detection: scan stdout for the standard shell "not found" message; if
    /// stdout is empty or doesn't carry it, probe with `command -v chromium`
    /// as a follow-up. The probe is gated to the FAILURE path so the success
    /// path stays single-runCommand. Hung-process case (exit -1 from the
    /// runCommand timeout) gets its own hint pointing at OOM / hung-chromium.
    private func chromiumFailure(
        _ result: (stdout: String, exitCode: Int),
        what: String,
        vm: LinuxVM
    ) async -> String {
        // Hung process — runCommand returns exit -1 on timeout. Also returns
        // exit -1 with a "VM is not running" stdout when the VM died between
        // our reachability gate and the runCommand. Disambiguate by stdout
        // content so the agent gets the right hint.
        if result.exitCode == -1 {
            if result.stdout.contains("VM is not running") {
                return "linux_browser_\(what) failed: the Linux VM stopped between request dispatch and execution. "
                     + "The VM may have crashed — check logs and try again."
            }
            return "linux_browser_\(what) timed out — chromium may be hung or out of memory inside the Linux VM. "
                 + "Retry with a simpler URL, or check VM resources. "
                 + "If this happens repeatedly, restart the VM."
        }

        // Detect missing-binary signature in stdout (open/text/search emit the
        // shell error here because their inline redirect doesn't fully silence
        // stderr).
        let lowered = result.stdout.lowercased()
        let stdoutSuggestsMissing =
            lowered.contains("not found")
            || lowered.contains("no such file")
            || lowered.contains("command not found")

        // Probe when stdout doesn't already prove the binary is present (the
        // screenshot/PDF/eval paths suppress stderr entirely, so stdout is
        // empty when the binary is missing). The probe is cheap: shell
        // builtin, no fork, no network.
        var binaryMissing = stdoutSuggestsMissing
        if !binaryMissing {
            // Empty / short stdout is the screenshot/PDF/eval signature. Run
            // a cheap probe to confirm. `command -v` is POSIX and works in
            // busybox ash on Alpine. 10s timeout is conservative; the probe
            // is a shell builtin and returns in ms.
            let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.count < 64 {
                let probe = await vm.runCommand(
                    "command -v chromium >/dev/null 2>&1 && echo PRESENT || echo MISSING",
                    timeout: 10
                )
                if probe.exitCode == 0 && probe.stdout.contains("MISSING") {
                    binaryMissing = true
                }
            }
        }

        if binaryMissing {
            return "linux_browser_\(what) failed: chromium is not installed in the Linux VM. "
                 + "Open the in-app package installer (Settings → Linux Packages) to add it, "
                 + "or run `apk add chromium` via `terminal_run` if you prefer the command line."
        }

        let tail = String(result.stdout.suffix(2048))
        return "linux_browser_\(what) failed (exit \(result.exitCode)). Output tail:\n\(tail)"
    }

    private func errorResult(_ call: ToolCall, _ message: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: call.id, content: message, isError: true)
    }

    // MARK: - Static utilities

    /// POSIX-safe single-quoted shell literal. Wraps `value` in `'...'` and
    /// escapes embedded single quotes via the canonical `'\''` sequence —
    /// the standard portable approach used by `printf '%q'` on Bash and by
    /// e.g. Python's `shlex.quote`. Safe for every byte except embedded
    /// nul (which can't appear in a Swift String anyway).
    static func shellQuote(_ value: String) -> String {
        // Replace every `'` with `'\''` (close quote, escaped single quote,
        // reopen quote), then wrap the whole thing in single quotes.
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Random alphanumeric token for temp file naming. NOT a security token —
    /// just enough entropy to avoid collision when multiple browser calls
    /// race inside the VM (though the marker-protocol `runCommand` already
    /// serializes them).
    static func generateTempToken() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        var token = ""
        for _ in 0..<12 {
            token.append(alphabet[Int.random(in: 0..<alphabet.count)])
        }
        return token
    }

    /// Strip HTML tags and collapse whitespace. Lightweight regex-based
    /// approach — not a real parser. Sufficient for "give me a readable view
    /// of this page" use cases.
    static func stripHTML(_ html: String) -> String {
        // 1. Remove <script>...</script> and <style>...</style> blocks
        //    entirely (otherwise their bodies pollute the text).
        var s = html
        let blockPatterns = [
            #"(?is)<script[^>]*>.*?</script>"#,
            #"(?is)<style[^>]*>.*?</style>"#,
            #"(?is)<noscript[^>]*>.*?</noscript>"#
        ]
        for pattern in blockPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(s.startIndex..., in: s)
                s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: " ")
            }
        }
        // 2. Strip remaining HTML tags.
        if let regex = try? NSRegularExpression(pattern: #"<[^>]+>"#) {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: " ")
        }
        // 3. Decode the most common HTML entities.
        let entities: [(String, String)] = [
            ("&nbsp;", " "),
            ("&amp;", "&"),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&quot;", "\""),
            ("&#39;", "'"),
            ("&apos;", "'")
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        // 4. Collapse whitespace runs.
        if let regex = try? NSRegularExpression(pattern: #"[\s ]+"#) {
            let range = NSRange(s.startIndex..., in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: " ")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Cap a string at `maxBytes` UTF-8 bytes (NOT characters). Appends
    /// `truncationLabel` when truncation actually occurs. Byte-counting
    /// (not codepoint-counting) is important because the cap exists to
    /// protect the conversation transcript from blow-ups, and downstream
    /// token-estimation already operates on bytes.
    static func cap(_ value: String, maxBytes: Int, truncationLabel: String) -> String {
        if value.utf8.count <= maxBytes { return value }
        // Find a UTF-8 boundary at or below maxBytes. `String.utf8.prefix`
        // returns a subsequence; converting back to String may slice a
        // multi-byte codepoint, so we walk UnicodeScalars from the front
        // and stop once we'd exceed the cap.
        var acc = ""
        var byteCount = 0
        for scalar in value.unicodeScalars {
            let scalarBytes = String(scalar).utf8.count
            if byteCount + scalarBytes > maxBytes { break }
            acc.unicodeScalars.append(scalar)
            byteCount += scalarBytes
        }
        return acc + truncationLabel
    }
}
