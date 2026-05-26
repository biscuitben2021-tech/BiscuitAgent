// SOURCE: browser_use/dom/views.py
//
// Swift mirrors of the data classes browser-use ships in `dom/views.py`. Each
// type maps 1:1 to its Python counterpart and is `Sendable, Codable, Equatable`
// so it can cross actor boundaries, serialize into JSON for replay, and be
// diffed in tests. Tree linkage is stored as IDs (parentNodeId / childrenNodeIds)
// rather than reference cycles — Swift's `Codable` cannot encode reference
// cycles, and the DOM service rebuilds parent/child relationships from the ID
// map when it needs them anyway.
import Foundation

/// Layout rectangle in CSS pixels relative to the document origin.
/// Mirrors `browser_use.dom.views.DOMRect`.
struct DOMRect: Sendable, Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

/// Subset of an Accessibility-tree node merged into a DOM node.
/// browser-use ships a much wider AXNode (with role-specific value types,
/// child IDs, etc.); we keep only the fields the LLM ever sees in its
/// representation: role and accessible name. Other AX properties land in
/// the `properties` map keyed by string.
// NOTE: drops upstream description / ax_node_id / ignored / child_ids — derived/internal-only.
struct EnhancedAXNode: Sendable, Codable, Equatable {
    let role: String?
    let name: String?
    let properties: [String: String]
}

/// Subset of a DOMSnapshot node merged into a DOM node — bounds in document
/// coordinates, computed styles relevant to interactivity (display, visibility,
/// pointer-events), and a precomputed `isClickable` heuristic from the snapshot.
// NOTE: drops upstream cursor_style / clientRects / scrollRects / paint_order / stacking_contexts — keep only the fields the agent's tool path consumes.
struct EnhancedSnapshotNode: Sendable, Codable, Equatable {
    let bounds: DOMRect?
    let computedStyles: [String: String]
    let isClickable: Bool
}

/// One node in the merged DOM-tree. Combines the DOM tree (from
/// `DOM.getDocument` in CDP land; from `document.documentElement` walk in
/// our WebKit port), the AX tree, and the layout snapshot.
///
/// Tree linkage uses IDs so the type is naturally Codable. Reconstruct
/// parent/child references via the `selectorMap` on `SerializedDOMState`.
// NOTE: drops upstream target_id / session_id / content_document / shadow_root_type / shadow_roots / _compound_children / hidden_elements_info / has_hidden_content / uuid — all CDP-only.
struct EnhancedDOMTreeNode: Sendable, Codable, Equatable {
    /// CDP DOM.NodeId — locally unique per document, assigned in walk order.
    let nodeId: Int
    /// Backend node ID — stable across navigation within a frame; used for
    /// rehashing when the DOM changes.
    let backendNodeId: Int
    /// `Node.nodeType` — 1=Element, 3=Text, 8=Comment, 9=Document, 11=DocumentFragment.
    let nodeType: Int
    /// Element tag name uppercased (`A`, `INPUT`, `DIV`), or text-node `#text`,
    /// or document `#document`. Matches browser-use's normalization.
    let nodeName: String
    let attributes: [String: String]
    /// Text-content for text nodes; `nil` for elements.
    let nodeValue: String?
    let isVisible: Bool
    let isScrollable: Bool
    let absolutePosition: DOMRect?
    /// Frame identifier when the node lives in an iframe; `nil` for main frame.
    let frameId: String?
    let axNode: EnhancedAXNode?
    let snapshotNode: EnhancedSnapshotNode?
    /// Whether the element has a JavaScript click listener attached.
    /// browser-use derives this from CDP's `DOMDebugger.getEventListeners`;
    /// our WebKit port derives it from in-page introspection of `onclick`,
    /// `addEventListener`, and a few common framework markers.
    let hasJsClickListener: Bool
    let parentNodeId: Int?
    let childrenNodeIds: [Int]
    /// Computed XPath to this node from the document root. Used for stable
    /// re-identification across snapshots when the DOM changes between
    /// agent calls.
    // NOTE: divergence from browser_use/dom/views.py — upstream stores xpath only on DOMInteractedElement; we put it on the tree node so the indexer can compute it once during the walk.
    let xpath: String?
}

/// "Simplified" DOM — the LLM-facing view. browser-use's simplifier prunes
/// non-content nodes (script, style, comment) and propagates `excludedByParent`
/// down so a hidden subtree does not show up in the prompt.
// NOTE: drops upstream is_new / ignored_by_paint_order / is_compound_component. is_new (post-action highlighting) is the most behaviorally meaningful loss; deferred to round 2.
struct SimplifiedNode: Sendable, Codable, Equatable {
    /// Matches `EnhancedDOMTreeNode.nodeId` — look up the full node in the
    /// `selectorMap` to read its attributes / bounds / etc.
    let nodeId: Int
    /// Whether this node should appear in the LLM representation.
    let shouldDisplay: Bool
    /// Whether this node is interactive (clickable, focusable, has a role).
    /// Drives index assignment.
    let isInteractive: Bool
    /// True when an ancestor was hidden — used by the LLM serializer to skip
    /// rendering an otherwise-displayable node whose container is invisible.
    let excludedByParent: Bool
    /// Whether this element hosts a Shadow DOM. The DOM service descends into
    /// the shadow tree separately; this flag is a hint for the serializer.
    let isShadowHost: Bool
    let children: [SimplifiedNode]
}

/// Hashable identity of an element interacted with — emitted by the
/// controller into the agent's history so the next snapshot can resolve
/// the same logical element even if its `nodeId` changed.
///
/// `elementHash`: SHA-256 of (parent path + static attrs + AX name).
/// `stableHash`: same hash with dynamically-generated classes (UUID-shaped,
///               long random suffixes) filtered out. Mirrors the
///               `browser_use.dom.views.DOMInteractedElement.stable_hash`
///               two-tier scheme.
struct DOMInteractedElement: Sendable, Codable, Equatable {
    let nodeId: Int
    let backendNodeId: Int
    let elementHash: String
    let stableHash: String
    let xpath: String?
    let axName: String?
    let bounds: DOMRect?
    let frameId: String?
    let nodeType: Int
    let attributes: [String: String]
}

/// The complete serialized DOM state shipped to the LLM. Emitted by
/// `BrowserUseDOMService.snapshot()` in the next subtask; consumed by
/// `BrowserUseTools` when handling agent calls referring to indexed elements.
struct SerializedDOMState: Sendable, Codable, Equatable {
    /// Root of the simplified tree. `nil` when the page hasn't loaded yet
    /// (about:blank, navigation in flight) or the DOM service hasn't run.
    let root: SimplifiedNode?

    /// `nodeId` → full enhanced node. Provides O(1) lookup so handlers can
    /// resolve an interactive node from the agent's index without retraversing
    /// the whole simplified tree.
    let selectorMap: [Int: EnhancedDOMTreeNode]

    /// Index assigned to each interactive node in `selectorMap`. The agent
    /// references elements by these compact numeric indices in click/type/etc.
    /// The index space is stable for the lifetime of one snapshot only —
    /// every new `browseruse_get_dom` returns a fresh index map.
    // NOTE: agentIndexMap is a Swift-port addition — upstream relies on insertion-ordered dict iteration over selector_map; Swift dicts are unordered so we materialize the index→nodeId map explicitly.
    let agentIndexMap: [Int: Int]  // agentIndex → nodeId

    /// Walk `root`, render each interactive node on its own line as
    /// `[<agentIndex>] <tagName> "<axName or text>"`, and inline structural
    /// nodes' concatenated text. Caps the result at `maxChars` with an
    /// ellipsis suffix.
    ///
    /// Why a custom representation instead of, say, a JSON dump: the LLM
    /// can act on indexed elements only if they appear with their indices
    /// in the prompt. browser-use's `LLMRepresentation` is the agreed
    /// format the agent has been trained / few-shotted on.
    func llmRepresentation(maxChars: Int = 12_000) -> String {
        guard let root = root else { return "" }

        // Build agentIndex lookup keyed by nodeId so the walker can fetch
        // the index without scanning the full map per node.
        var indexByNodeId: [Int: Int] = [:]
        indexByNodeId.reserveCapacity(agentIndexMap.count)
        for (agentIndex, nodeId) in agentIndexMap {
            indexByNodeId[nodeId] = agentIndex
        }

        var output = ""
        // Track whether we've already exceeded the cap so we can stop walking
        // entire subtrees rather than concatenating + slicing at the end.
        var capped = false

        func appendLine(_ line: String) {
            guard !capped else { return }
            // +1 for the newline. The cap reserves 1 trailing char for the
            // ellipsis so the consumer always sees the truncation marker.
            let projected = output.count + line.count + 1
            if projected >= maxChars {
                let remaining = max(0, maxChars - output.count - 1)
                if remaining > 0 {
                    output += String(line.prefix(remaining))
                }
                capped = true
                return
            }
            output += line
            output += "\n"
        }

        func textOf(_ node: EnhancedDOMTreeNode) -> String? {
            // Prefer accessible name; fall back to direct text-content via
            // the `name` AX property; fall back to `nodeValue` for text nodes.
            if let ax = node.axNode?.name, !ax.isEmpty { return ax }
            if let value = node.nodeValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
            // For inputs and similar, the placeholder/value attribute often
            // carries the most useful label.
            if let placeholder = node.attributes["placeholder"], !placeholder.isEmpty {
                return placeholder
            }
            if let value = node.attributes["value"], !value.isEmpty {
                return value
            }
            if let ariaLabel = node.attributes["aria-label"], !ariaLabel.isEmpty {
                return ariaLabel
            }
            return nil
        }

        /// Concatenate the trimmed text of all descendant text-nodes, used for
        /// non-interactive structural elements to preserve readable copy.
        func descendantTextOf(_ simplified: SimplifiedNode) -> String {
            guard !capped else { return "" }
            // Visit only nodes that should display and aren't excluded.
            guard simplified.shouldDisplay, !simplified.excludedByParent else { return "" }
            var pieces: [String] = []
            if let node = selectorMap[simplified.nodeId] {
                if node.nodeType == 3, // text node
                   let value = node.nodeValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty {
                    pieces.append(value)
                }
            }
            for child in simplified.children {
                let childText = descendantTextOf(child)
                if !childText.isEmpty { pieces.append(childText) }
            }
            return pieces.joined(separator: " ")
        }

        func walk(_ simplified: SimplifiedNode, depth: Int) {
            guard !capped else { return }
            guard simplified.shouldDisplay, !simplified.excludedByParent else {
                // Even if this subtree is hidden, browser-use still walks
                // down because shadow hosts may surface inside; we mirror
                // by descending only when the host flag is on.
                if simplified.isShadowHost {
                    for child in simplified.children { walk(child, depth: depth) }
                }
                return
            }

            if simplified.isInteractive,
               let node = selectorMap[simplified.nodeId] {
                let agentIndex = indexByNodeId[simplified.nodeId]
                let tagName = node.nodeName.lowercased()
                let label = textOf(node) ?? ""
                let trimmedLabel = label
                    .replacingOccurrences(of: "\n", with: " ")
                    .replacingOccurrences(of: "\r", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let displayLabel = trimmedLabel.count > 120
                    ? String(trimmedLabel.prefix(117)) + "..."
                    : trimmedLabel
                if let idx = agentIndex {
                    appendLine("[\(idx)] \(tagName) \"\(displayLabel)\"")
                } else {
                    // Defensive: an interactive node missing from the agent
                    // index map should still surface so the LLM can describe
                    // the page even though it can't act on this one.
                    appendLine("[-] \(tagName) \"\(displayLabel)\"")
                }
            } else if let node = selectorMap[simplified.nodeId],
                      node.nodeType == 1, // element
                      ["h1", "h2", "h3", "h4", "h5", "h6", "p", "li", "label", "summary"]
                          .contains(node.nodeName.lowercased()) {
                // Structural text-bearing element. Inline its descendant text
                // on a single line so block-level copy carries through.
                let text = descendantTextOf(simplified)
                    .replacingOccurrences(of: "\n", with: " ")
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    appendLine(trimmed)
                }
                // BUG FIX (HIGH): still descend into children so interactive
                // descendants (buttons, links, inputs nested inside structural
                // text elements) get their [N] index lines emitted. The old
                // `return` here silently ate all interactive children, making
                // them unclickable by the agent. Only the inlined text was
                // emitted; the indexed action lines were lost.
                for child in simplified.children {
                    walk(child, depth: depth + 1)
                    if capped { return }
                }
                return
            }

            for child in simplified.children {
                walk(child, depth: depth + 1)
                if capped { return }
            }
        }

        walk(root, depth: 0)
        if capped {
            output += "..."
        }
        return output
    }
}
