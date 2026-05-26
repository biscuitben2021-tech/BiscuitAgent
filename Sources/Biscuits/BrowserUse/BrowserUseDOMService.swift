// SOURCE: browser_use/dom/service.py
//
// browser-use's DOM service drives Chromium via CDP — `DOMSnapshot.captureSnapshot`
// + `Accessibility.getFullAXTree` + `DOM.getDocument` are merged into a single
// per-node record (`EnhancedDOMTreeNode`). WKWebView exposes none of those
// commands, so the WebKit port reimplements the walk in JavaScript that we
// inject via `evaluateJavaScript`. The injected IIFE returns a single JSON
// string the Swift side decodes into the same record types upstream produces.
//
// Round-1 limitations vs upstream — each carries a `// NOTE:` at the
// relevant call site:
//   - Cross-origin iframes are skipped (we cannot reach into `contentDocument`
//     across origin boundaries; the JS try/catch swallows the SecurityError).
//   - Shadow DOM is not walked (browser-use descends into open shadow roots;
//     this round leaves shadow trees opaque — a future round will mirror
//     browser-use's `getInnerHTML(includeShadowDOM=true)` walk).
//   - Listener detection is limited to property-handler attributes
//     (`onclick`, `onmousedown`, `onpointerdown`, `onkeydown`); we cannot
//     enumerate `addEventListener` targets without CDP's
//     `DOMDebugger.getEventListeners`.
import Foundation
@preconcurrency import WebKit

@MainActor
final class BrowserUseDOMService {
    private let session: BrowserUseSession
    private let profile: BrowserUseProfile

    init(session: BrowserUseSession, profile: BrowserUseProfile = .defaultProfile) {
        self.session = session
        self.profile = profile
    }

    /// Run the DOM walker on the active tab. Throws if no active tab.
    func snapshot() async throws -> SerializedDOMState {
        let tab = try session.activeTab()
        return try await snapshot(for: tab)
    }

    /// Run the walker on a specific tab. Injects `walkerScript` via
    /// `evaluateJavaScript`, decodes the resulting JSON string into a
    /// private `RawSnapshot`, and reshapes that into the upstream
    /// record types (`EnhancedDOMTreeNode`, `SimplifiedNode`,
    /// `SerializedDOMState`).
    func snapshot(for tab: BrowserUseTab) async throws -> SerializedDOMState {
        let result: Any?
        do {
            result = try await tab.webView.evaluateJavaScript(Self.walkerScript)
        } catch {
            throw BrowserUseError.javascriptFailed("DOM walker: \(error.localizedDescription)")
        }
        guard let jsonString = result as? String else {
            throw BrowserUseError.javascriptFailed("DOM walker did not return a string")
        }
        guard let jsonData = jsonString.data(using: .utf8) else {
            throw BrowserUseError.javascriptFailed("DOM walker returned non-UTF8 string")
        }
        let raw: RawSnapshot
        do {
            raw = try JSONDecoder().decode(RawSnapshot.self, from: jsonData)
        } catch {
            throw BrowserUseError.javascriptFailed("DOM walker JSON decode: \(error.localizedDescription)")
        }
        return mapSnapshot(raw)
    }

    /// Convenience: get the raw `EnhancedDOMTreeNode` for a given agent index.
    /// Throws `BrowserUseError.invalidIndex` if out of range or the underlying
    /// node has been pruned from the selectorMap (which would be an invariant
    /// violation — both maps are built atomically in `mapSnapshot`).
    func node(forAgentIndex agentIndex: Int, in state: SerializedDOMState) throws -> EnhancedDOMTreeNode {
        guard let nodeId = state.agentIndexMap[agentIndex],
              let node = state.selectorMap[nodeId] else {
            throw BrowserUseError.invalidIndex(agentIndex)
        }
        return node
    }

    /// Wait until `document.readyState === "complete"` or until the
    /// `profile.defaultTimeoutSeconds` budget expires. Polls every 100ms —
    /// WKWebView does not surface a readyState observer, so we cannot push
    /// the wait without paying ~1 evaluateJavaScript / 100ms.
    func waitForReadyState(in tab: BrowserUseTab) async throws {
        let pollIntervalNanos: UInt64 = 100_000_000  // 100ms
        let deadline = Date().addingTimeInterval(profile.defaultTimeoutSeconds)
        while Date() < deadline {
            try Task.checkCancellation()
            let result = try? await tab.webView.evaluateJavaScript("document.readyState")
            if let state = result as? String, state == "complete" {
                return
            }
            try await Task.sleep(nanoseconds: pollIntervalNanos)
        }
        throw BrowserUseError.timeout("readyState")
    }

    // MARK: - Snapshot mapping

    /// Build the `SerializedDOMState` from the raw walker output. Two passes:
    ///   1. Materialize every raw node into an `EnhancedDOMTreeNode` keyed by
    ///      `nodeId` for O(1) lookup.
    ///   2. Walk from `rootNodeId` building `SimplifiedNode` records — children
    ///      are looked up by id from the raw node array (built once, not the
    ///      enhanced map, so we keep walker order).
    private func mapSnapshot(_ raw: RawSnapshot) -> SerializedDOMState {
        // Index raw nodes by id for child-lookup during the simplification walk.
        var rawById: [Int: RawNode] = [:]
        rawById.reserveCapacity(raw.nodes.count)
        for node in raw.nodes {
            rawById[node.nodeId] = node
        }

        // Selector map: nodeId → EnhancedDOMTreeNode.
        var selectorMap: [Int: EnhancedDOMTreeNode] = [:]
        selectorMap.reserveCapacity(raw.nodes.count)
        for node in raw.nodes {
            selectorMap[node.nodeId] = enhancedNode(from: node)
        }

        // Agent index map: agentIndex → nodeId. The walker emits the array
        // in document order, so position in the array IS the agent index.
        var agentIndexMap: [Int: Int] = [:]
        agentIndexMap.reserveCapacity(raw.agentIndexToNodeId.count)
        for (agentIndex, nodeId) in raw.agentIndexToNodeId.enumerated() {
            agentIndexMap[agentIndex] = nodeId
        }

        // Build the simplified tree from the root.
        let root: SimplifiedNode?
        if let rootId = raw.rootNodeId {
            root = simplifiedNode(
                rootId: rootId,
                rawById: rawById,
                selectorMap: selectorMap,
                inheritedExcluded: false
            )
        } else {
            root = nil
        }

        return SerializedDOMState(
            root: root,
            selectorMap: selectorMap,
            agentIndexMap: agentIndexMap
        )
    }

    /// Translate a `RawNode` into the upstream `EnhancedDOMTreeNode` record,
    /// fanning out the AX subset and snapshot subset into their nested records.
    private func enhancedNode(from raw: RawNode) -> EnhancedDOMTreeNode {
        let axNode: EnhancedAXNode? = (raw.isInteractive)
            ? EnhancedAXNode(
                role: raw.axRole,
                name: raw.axName,
                properties: raw.axProps
            )
            : nil
        let snapshotNode = EnhancedSnapshotNode(
            bounds: raw.snapshotBounds.map(domRect(from:)),
            computedStyles: raw.snapshotComputedStyles,
            isClickable: raw.snapshotIsClickable
        )
        return EnhancedDOMTreeNode(
            nodeId: raw.nodeId,
            backendNodeId: raw.backendNodeId,
            nodeType: raw.nodeType,
            nodeName: raw.nodeName,
            attributes: raw.attributes,
            nodeValue: raw.nodeValue,
            isVisible: raw.isVisible,
            isScrollable: raw.isScrollable,
            absolutePosition: raw.absolutePosition.map(domRect(from:)),
            frameId: raw.frameId,
            axNode: axNode,
            snapshotNode: snapshotNode,
            hasJsClickListener: raw.hasJsClickListener,
            parentNodeId: raw.parentNodeId,
            childrenNodeIds: raw.childrenNodeIds,
            xpath: raw.xpath
        )
    }

    /// Walk the raw tree from `rootId` building `SimplifiedNode` records. The
    /// `shouldDisplay` flag is the simplifier's first cut — visible AND not in
    /// `<head>` AND not a script/style/noscript. The walker already filters
    /// HEAD/SCRIPT/STYLE/NOSCRIPT/META/LINK/TEMPLATE entirely, so the check
    /// here is defensive against a walker change reintroducing them.
    private func simplifiedNode(
        rootId: Int,
        rawById: [Int: RawNode],
        selectorMap: [Int: EnhancedDOMTreeNode],
        inheritedExcluded: Bool = false
    ) -> SimplifiedNode? {
        guard let raw = rawById[rootId] else { return nil }
        // Defensive `shouldDisplay`: walker already excludes head/script/style;
        // the visibility flag is the only check that varies per node.
        let shouldDisplay = raw.isVisible
            && raw.nodeName != "HEAD"
            && raw.nodeName != "SCRIPT"
            && raw.nodeName != "STYLE"
            && raw.nodeName != "NOSCRIPT"
        // Once an ancestor is excluded (invisible / head / script-style), every
        // descendant inherits that exclusion regardless of its own visibility
        // flag. The LLM serializer uses `excludedByParent` to suppress these
        // subtrees when rendering for the agent.
        let excludedByParent = inheritedExcluded || !shouldDisplay
        let children: [SimplifiedNode] = raw.childrenNodeIds.compactMap { childId in
            simplifiedNode(
                rootId: childId,
                rawById: rawById,
                selectorMap: selectorMap,
                inheritedExcluded: excludedByParent
            )
        }
        return SimplifiedNode(
            nodeId: raw.nodeId,
            shouldDisplay: shouldDisplay,
            isInteractive: raw.isInteractive && shouldDisplay,
            excludedByParent: excludedByParent,
            // Shadow DOM not walked in round 1; mark every node as a non-host.
            isShadowHost: false,
            children: children
        )
    }

    private func domRect(from raw: RawDOMRect) -> DOMRect {
        DOMRect(x: raw.x, y: raw.y, width: raw.width, height: raw.height)
    }

    // MARK: - Raw snapshot decoding

    /// Decoded shape of the JSON returned by the JS walker.
    private struct RawSnapshot: Decodable {
        let nodes: [RawNode]
        let agentIndexToNodeId: [Int]
        let rootNodeId: Int?
    }

    private struct RawNode: Decodable {
        let nodeId: Int
        let backendNodeId: Int
        let nodeType: Int
        let nodeName: String
        let attributes: [String: String]
        let nodeValue: String?
        let isVisible: Bool
        let isScrollable: Bool
        let absolutePosition: RawDOMRect?
        let frameId: String?
        let hasJsClickListener: Bool
        let parentNodeId: Int?
        let childrenNodeIds: [Int]
        let xpath: String?
        let isInteractive: Bool
        let axName: String?
        let axRole: String?
        let axProps: [String: String]
        let snapshotIsClickable: Bool
        let snapshotComputedStyles: [String: String]
        let snapshotBounds: RawDOMRect?
    }

    private struct RawDOMRect: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    // MARK: - Walker script

    // NOTE: shadow DOM walked only when shadow root is open + same-origin in
    // upstream; round-1 port skips shadow DOM entirely. Cross-origin iframes
    // also skipped (the contentDocument access throws SecurityError, which we
    // swallow inside the JS try/catch).
    /// IIFE returning a single JSON string. Single source of truth for what
    /// the agent's "see the DOM" call surfaces. Every change here requires
    /// re-aligning `RawSnapshot` / `RawNode` above.
    static let walkerScript: String = """
    (function() {
        var allowedAttrs = ["id","class","name","type","role","href","value","placeholder","alt","title","aria-label","aria-labelledby","aria-describedby","aria-role","aria-disabled","aria-expanded","aria-checked","aria-selected","aria-pressed","aria-haspopup","contenteditable","tabindex","data-testid","for","action","src"];
        // NOTE: iframe descent is bounded so a page with deeply-nested
        // srcdoc iframes (`<iframe srcdoc="<iframe srcdoc=...'/>">`) cannot
        // recurse past WebKit's call-stack limit and crash the entire
        // snapshot — leaving every indexed action unrecoverable. Hitting
        // the cap records the iframe element itself with frameId
        // "depth-limit" and skips its children so the rest of the walk
        // still completes.
        var MAX_IFRAME_DEPTH = 5;
        var nodes = [];
        var agentIndexToNodeId = [];
        var nodeIdCounter = 0;
        function isElementVisible(el) {
            if (!(el instanceof Element)) return true;
            var rect = el.getBoundingClientRect();
            if (rect.width === 0 && rect.height === 0) {
                return false;
            }
            var cs = window.getComputedStyle(el);
            if (cs.display === "none" || cs.visibility === "hidden" || parseFloat(cs.opacity) === 0) {
                return false;
            }
            return true;
        }
        // Validate a tag name against [a-zA-Z][a-zA-Z0-9-]*. SVG/MathML and
        // custom-element tags can carry colons, quotes, brackets, and other
        // characters that would corrupt XPath structure when concatenated.
        // Returning null forces the caller to fall back to "*" as the step
        // name — which still indexes correctly via the position predicate
        // and cannot be exploited to land on an unintended sibling.
        function isSafeXPathTag(s) {
            if (!s || s.length > 64) return false;
            if (!/^[a-zA-Z][a-zA-Z0-9-]*$/.test(s)) return false;
            return true;
        }
        function getXPath(el) {
            if (!(el instanceof Element)) return null;
            // BUG FIX (HIGH): for elements inside an iframe's contentDocument,
            // the parent walk terminates at the iframe's documentElement (not
            // the outer document's). The resulting XPath is then relative to
            // the iframe document and would fail if evaluated against the outer
            // document. Return null for iframe-internal elements so downstream
            // code falls back to coordinate-click instead of an invalid XPath.
            if (el.ownerDocument !== document) return null;
            if (el === document.documentElement) return "/html";
            var parts = [];
            var n = el;
            while (n && n !== document.documentElement) {
                var rawName = ((n.localName || n.nodeName) || "").toLowerCase();
                var safe = isSafeXPathTag(rawName);
                // For unsafe tag names (SVG with colons, custom-elements with
                // unusual characters, etc.) fall back to the wildcard step
                // "*" — the position predicate alone is enough to locate the
                // element deterministically because we filter siblings by the
                // SAME raw name comparison the walker uses.
                var stepName = safe ? rawName : "*";
                var siblings = (n.parentNode ? Array.prototype.filter.call(n.parentNode.children, function(c){
                    var cName = ((c.localName || c.nodeName) || "").toLowerCase();
                    return safe ? (cName === rawName) : !isSafeXPathTag(cName);
                }) : []);
                var idx = siblings.indexOf(n) + 1;
                parts.unshift(stepName + "[" + idx + "]");
                n = n.parentElement;
            }
            return "/html/" + parts.join("/");
        }
        function isInteractiveTag(name) {
            // Parity with upstream browser-use's is_interactive_element: SUMMARY/
            // DETAILS/AREA/DIALOG are interactive in addition to the form-control set.
            return name === "A" || name === "BUTTON" || name === "INPUT" || name === "SELECT" ||
                name === "TEXTAREA" || name === "LABEL" || name === "SUMMARY" ||
                name === "DETAILS" || name === "AREA" || name === "DIALOG";
        }
        function isInteractive(el) {
            if (!(el instanceof Element)) return false;
            if (isInteractiveTag(el.nodeName)) return true;
            var role = el.getAttribute("role");
            if (role && /^(button|link|checkbox|radio|menuitem|tab|switch|combobox|listbox|option|textbox|searchbox|spinbutton|slider)$/.test(role)) return true;
            if (el.getAttribute("contenteditable") === "true") return true;
            var ti = el.getAttribute("tabindex");
            if (ti != null && parseInt(ti, 10) >= 0) return true;
            if (el.onclick != null || el.onmousedown != null || el.onpointerdown != null || el.onkeydown != null) return true;
            // Draggable elements respond to drag interaction — treat as interactive.
            if (el.getAttribute("draggable") === "true") return true;
            // Media elements with controls visible respond to clicks (play/pause,
            // scrub, volume). Read the reflected boolean property, not the
            // attribute, since `controls` is set programmatically on most pages.
            if ((el.nodeName === "VIDEO" || el.nodeName === "AUDIO") && el.controls === true) return true;
            return false;
        }
        function getAxName(el) {
            if (!(el instanceof Element)) return null;
            var lab = el.getAttribute("aria-label");
            if (lab) return lab.trim();
            var labelledBy = el.getAttribute("aria-labelledby");
            if (labelledBy) {
                var ref = document.getElementById(labelledBy);
                if (ref) return (ref.textContent || "").trim();
            }
            var visible = (el.textContent || "").trim();
            if (visible.length > 0 && visible.length < 200) return visible;
            var p = el.getAttribute("placeholder"); if (p) return p;
            var a = el.getAttribute("alt"); if (a) return a;
            var t = el.getAttribute("title"); if (t) return t;
            return null;
        }
        function getAxRole(el) {
            if (!(el instanceof Element)) return null;
            var r = el.getAttribute("role"); if (r) return r;
            var n = el.nodeName;
            if (n === "A" && el.getAttribute("href")) return "link";
            if (n === "BUTTON") return "button";
            if (n === "INPUT") {
                var t = (el.getAttribute("type") || "text").toLowerCase();
                if (t === "checkbox") return "checkbox";
                if (t === "radio") return "radio";
                if (t === "submit" || t === "button" || t === "reset") return "button";
                return "textbox";
            }
            if (n === "SELECT") return "combobox";
            if (n === "TEXTAREA") return "textbox";
            return null;
        }
        function getAxProps(el) {
            var props = {};
            var keys = ["aria-disabled","aria-expanded","aria-checked","aria-selected","aria-pressed","aria-haspopup"];
            for (var i = 0; i < keys.length; i++) {
                var v = el.getAttribute(keys[i]);
                if (v != null) props[keys[i]] = v;
            }
            return props;
        }
        function getComputedStyleSubset(el) {
            var cs = window.getComputedStyle(el);
            var out = {};
            var keys = ["display","visibility","cursor","pointer-events","background-color","color"];
            for (var i = 0; i < keys.length; i++) {
                out[keys[i]] = cs.getPropertyValue(keys[i]);
            }
            return out;
        }
        function isScrollable(el) {
            if (!(el instanceof Element)) return false;
            var cs = window.getComputedStyle(el);
            var oy = cs.getPropertyValue("overflow-y");
            return el.scrollHeight > el.clientHeight && (oy === "auto" || oy === "scroll");
        }
        // BUG FIX (frame identity drift): the previous walker assigned
        // `frameId: null` to every node and only marked the IFRAME element
        // itself with `"depth-limit"` when we capped recursion. Descendants
        // of legitimate (non-capped) iframes inherited no frame identity,
        // so the agent had no way to tell "click [5] inside the ad iframe"
        // from "click [5] on the main page." Track the current frame id
        // through recursion and stamp every node with it.
        function visit(el, parentNodeId, iframeDepth, currentFrameId) {
            var nodeType = el.nodeType;
            if (nodeType !== 1 && nodeType !== 3) return null;
            if (nodeType === 3) {
                var v = (el.nodeValue || "").trim();
                if (v.length === 0) return null;
                var tid = nodeIdCounter++;
                nodes.push({
                    nodeId: tid, backendNodeId: tid, nodeType: 3, nodeName: "#text",
                    attributes: {}, nodeValue: v, isVisible: true, isScrollable: false,
                    absolutePosition: null, frameId: currentFrameId, hasJsClickListener: false,
                    parentNodeId: parentNodeId, childrenNodeIds: [], xpath: null,
                    isInteractive: false, axName: null, axRole: null, axProps: {},
                    snapshotIsClickable: false, snapshotComputedStyles: {}, snapshotBounds: null
                });
                return tid;
            }
            if (el.nodeName === "SCRIPT" || el.nodeName === "STYLE" || el.nodeName === "NOSCRIPT" ||
                el.nodeName === "HEAD" || el.nodeName === "META" || el.nodeName === "LINK" ||
                el.nodeName === "TEMPLATE") {
                return null;
            }
            var visible = isElementVisible(el);
            var rect = el.getBoundingClientRect();
            var abs = visible ? { x: rect.left + window.scrollX, y: rect.top + window.scrollY,
                                    width: rect.width, height: rect.height } : null;
            var attrs = {};
            for (var i = 0; i < el.attributes.length; i++) {
                var a = el.attributes[i];
                if (allowedAttrs.indexOf(a.name) !== -1) attrs[a.name] = a.value;
            }
            var inter = visible && isInteractive(el);
            var id = nodeIdCounter++;
            var isIframe = (el.nodeName === "IFRAME" || el.nodeName === "FRAME");
            var atDepthLimit = isIframe && iframeDepth >= MAX_IFRAME_DEPTH;
            // The iframe element itself records its OWN frame's id (its
            // parent's frame), but children we descend into the
            // contentDocument get a fresh synthetic id (see below).
            var entry = {
                nodeId: id, backendNodeId: id,
                nodeType: 1, nodeName: el.nodeName,
                attributes: attrs, nodeValue: null,
                isVisible: visible, isScrollable: isScrollable(el),
                absolutePosition: abs,
                frameId: atDepthLimit ? "depth-limit" : currentFrameId,
                hasJsClickListener: el.onclick != null || el.onmousedown != null || el.onpointerdown != null,
                parentNodeId: parentNodeId, childrenNodeIds: [], xpath: getXPath(el),
                isInteractive: inter,
                axName: inter ? getAxName(el) : null,
                axRole: inter ? getAxRole(el) : null,
                axProps: inter ? getAxProps(el) : {},
                snapshotIsClickable: el.onclick != null,
                snapshotComputedStyles: getComputedStyleSubset(el),
                snapshotBounds: abs
            };
            nodes.push(entry);
            if (inter) agentIndexToNodeId.push(id);
            // At the iframe depth cap, skip the iframe's children entirely
            // (both light-DOM kids and the contentDocument descent) so we
            // cannot recurse further. The iframe element itself is still
            // recorded with the "depth-limit" marker.
            if (atDepthLimit) {
                return id;
            }
            var kids = el.childNodes;
            for (var j = 0; j < kids.length; j++) {
                var cid = visit(kids[j], id, iframeDepth, currentFrameId);
                if (cid != null) entry.childrenNodeIds.push(cid);
            }
            if (isIframe) {
                try {
                    var doc = el.contentDocument;
                    if (doc && doc.documentElement) {
                        // Synthetic frame id for the contentDocument
                        // descent. Children of this iframe will all carry
                        // this id so the agent can disambiguate same-tag
                        // elements between the main page and the iframe.
                        var nextFrameId = "frame-" + iframeDepth + "-" + id;
                        var fid = visit(doc.documentElement, id, iframeDepth + 1, nextFrameId);
                        if (fid != null) entry.childrenNodeIds.push(fid);
                    }
                } catch (_) { /* cross-origin — ignore */ }
            }
            return id;
        }
        var rootId = document.documentElement ? visit(document.documentElement, null, 0, null) : null;
        return JSON.stringify({ nodes: nodes, agentIndexToNodeId: agentIndexToNodeId, rootNodeId: rootId });
    })();
    """
}
