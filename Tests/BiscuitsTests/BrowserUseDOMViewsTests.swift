import XCTest
@testable import Biscuits

/// Tests for the pure data types in `BrowserUseDOMViews.swift`. The only
/// non-trivial logic on these types is `SerializedDOMState.llmRepresentation`
/// — every other property is plain stored state. Codable round-trips also
/// pin the wire format because `SerializedDOMState` is persisted to JSON for
/// replay.
final class BrowserUseDOMViewsTests: XCTestCase {

    // MARK: - llmRepresentation

    func testLLMRepresentationEmptyWhenRootIsNil() {
        let state = SerializedDOMState(root: nil, selectorMap: [:], agentIndexMap: [:])
        XCTAssertEqual(state.llmRepresentation(), "")
    }

    func testLLMRepresentationRendersInteractiveNodeWithAgentIndex() {
        // Single interactive element: <button>Click me</button>
        let button = EnhancedDOMTreeNode(
            nodeId: 1,
            backendNodeId: 1,
            nodeType: 1,
            nodeName: "BUTTON",
            attributes: [:],
            nodeValue: nil,
            isVisible: true,
            isScrollable: false,
            absolutePosition: nil,
            frameId: nil,
            axNode: EnhancedAXNode(role: "button", name: "Click me", properties: [:]),
            snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: true),
            hasJsClickListener: false,
            parentNodeId: nil,
            childrenNodeIds: [],
            xpath: "/html/body[1]/button[1]"
        )
        let root = SimplifiedNode(
            nodeId: 1,
            shouldDisplay: true,
            isInteractive: true,
            excludedByParent: false,
            isShadowHost: false,
            children: []
        )
        let state = SerializedDOMState(
            root: root,
            selectorMap: [1: button],
            agentIndexMap: [0: 1]
        )
        let rendered = state.llmRepresentation()
        XCTAssertTrue(rendered.contains("[0]"))
        XCTAssertTrue(rendered.contains("button"))
        XCTAssertTrue(rendered.contains("Click me"))
    }

    func testLLMRepresentationSurfacesInteractiveNodeMissingFromIndexMap() {
        // An interactive node whose nodeId is NOT in agentIndexMap renders as
        // "[-]" so the LLM can still describe the page even when it can't
        // act on the element. This is a defensive invariant in the walker.
        let node = EnhancedDOMTreeNode(
            nodeId: 7,
            backendNodeId: 7,
            nodeType: 1,
            nodeName: "INPUT",
            attributes: ["placeholder": "Search"],
            nodeValue: nil,
            isVisible: true,
            isScrollable: false,
            absolutePosition: nil,
            frameId: nil,
            axNode: EnhancedAXNode(role: "textbox", name: nil, properties: [:]),
            snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: false),
            hasJsClickListener: false,
            parentNodeId: nil,
            childrenNodeIds: [],
            xpath: nil
        )
        let root = SimplifiedNode(
            nodeId: 7,
            shouldDisplay: true,
            isInteractive: true,
            excludedByParent: false,
            isShadowHost: false,
            children: []
        )
        let state = SerializedDOMState(
            root: root,
            selectorMap: [7: node],
            agentIndexMap: [:] // intentionally empty
        )
        let rendered = state.llmRepresentation()
        XCTAssertTrue(rendered.contains("[-]"))
        // Placeholder fallback path of textOf.
        XCTAssertTrue(rendered.contains("Search"))
    }

    func testLLMRepresentationRespectsMaxCharsAndAppendsEllipsis() {
        // Build a tree with many interactive nodes whose labels alone exceed
        // a small cap. The cap must be honored and an ellipsis suffix added.
        var selectorMap: [Int: EnhancedDOMTreeNode] = [:]
        var agentIndexMap: [Int: Int] = [:]
        var children: [SimplifiedNode] = []
        let manyLabel = String(repeating: "x", count: 100)
        for i in 0..<50 {
            let node = EnhancedDOMTreeNode(
                nodeId: i,
                backendNodeId: i,
                nodeType: 1,
                nodeName: "A",
                attributes: [:],
                nodeValue: nil,
                isVisible: true,
                isScrollable: false,
                absolutePosition: nil,
                frameId: nil,
                axNode: EnhancedAXNode(role: "link", name: manyLabel, properties: [:]),
                snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: true),
                hasJsClickListener: false,
                parentNodeId: 999,
                childrenNodeIds: [],
                xpath: nil
            )
            selectorMap[i] = node
            agentIndexMap[i] = i
            children.append(SimplifiedNode(
                nodeId: i,
                shouldDisplay: true,
                isInteractive: true,
                excludedByParent: false,
                isShadowHost: false,
                children: []
            ))
        }
        // Wrap children under a non-interactive root.
        let rootNode = EnhancedDOMTreeNode(
            nodeId: 999, backendNodeId: 999, nodeType: 1, nodeName: "DIV",
            attributes: [:], nodeValue: nil, isVisible: true, isScrollable: false,
            absolutePosition: nil, frameId: nil, axNode: nil,
            snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: false),
            hasJsClickListener: false, parentNodeId: nil, childrenNodeIds: Array(0..<50),
            xpath: nil
        )
        selectorMap[999] = rootNode
        let root = SimplifiedNode(
            nodeId: 999,
            shouldDisplay: true,
            isInteractive: false,
            excludedByParent: false,
            isShadowHost: false,
            children: children
        )
        let state = SerializedDOMState(
            root: root,
            selectorMap: selectorMap,
            agentIndexMap: agentIndexMap
        )
        // Cap at 500 characters — 50 lines of ~120 chars each would be ~6 KB
        // so truncation MUST kick in.
        let rendered = state.llmRepresentation(maxChars: 500)
        XCTAssertLessThanOrEqual(rendered.count, 500)
        XCTAssertTrue(rendered.hasSuffix("..."))
    }

    func testLLMRepresentationSkipsExcludedByParentSubtree() {
        let child = EnhancedDOMTreeNode(
            nodeId: 2, backendNodeId: 2, nodeType: 1, nodeName: "BUTTON",
            attributes: [:], nodeValue: nil, isVisible: true, isScrollable: false,
            absolutePosition: nil, frameId: nil,
            axNode: EnhancedAXNode(role: "button", name: "Hidden inside", properties: [:]),
            snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: true),
            hasJsClickListener: false, parentNodeId: 1, childrenNodeIds: [],
            xpath: nil
        )
        let parent = EnhancedDOMTreeNode(
            nodeId: 1, backendNodeId: 1, nodeType: 1, nodeName: "DIV",
            attributes: [:], nodeValue: nil, isVisible: false, isScrollable: false,
            absolutePosition: nil, frameId: nil, axNode: nil,
            snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: false),
            hasJsClickListener: false, parentNodeId: nil, childrenNodeIds: [2],
            xpath: nil
        )
        let root = SimplifiedNode(
            nodeId: 1,
            shouldDisplay: false,            // parent is hidden
            isInteractive: false,
            excludedByParent: false,
            isShadowHost: false,
            children: [
                SimplifiedNode(
                    nodeId: 2,
                    shouldDisplay: true,
                    isInteractive: true,
                    excludedByParent: true,  // inherited
                    isShadowHost: false,
                    children: []
                )
            ]
        )
        let state = SerializedDOMState(
            root: root,
            selectorMap: [1: parent, 2: child],
            agentIndexMap: [0: 2]
        )
        let rendered = state.llmRepresentation()
        XCTAssertFalse(rendered.contains("Hidden inside"))
    }

    // MARK: - Codable round-trips (replay store wire format)

    func testDOMRectCodableRoundtrip() throws {
        let r = DOMRect(x: 1, y: 2, width: 3, height: 4)
        let data = try JSONEncoder().encode(r)
        let decoded = try JSONDecoder().decode(DOMRect.self, from: data)
        XCTAssertEqual(decoded, r)
    }

    func testSerializedDOMStateCodableRoundtripPreservesAgentIndexMap() throws {
        let node = EnhancedDOMTreeNode(
            nodeId: 5, backendNodeId: 5, nodeType: 1, nodeName: "A",
            attributes: ["href": "/x"], nodeValue: nil,
            isVisible: true, isScrollable: false, absolutePosition: nil, frameId: nil,
            axNode: EnhancedAXNode(role: "link", name: "Open", properties: [:]),
            snapshotNode: EnhancedSnapshotNode(bounds: nil, computedStyles: [:], isClickable: true),
            hasJsClickListener: false, parentNodeId: nil, childrenNodeIds: [],
            xpath: "/html/body[1]/a[1]"
        )
        let root = SimplifiedNode(
            nodeId: 5, shouldDisplay: true, isInteractive: true,
            excludedByParent: false, isShadowHost: false, children: []
        )
        let state = SerializedDOMState(
            root: root,
            selectorMap: [5: node],
            agentIndexMap: [0: 5]
        )
        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(SerializedDOMState.self, from: data)
        XCTAssertEqual(decoded.agentIndexMap[0], 5)
        XCTAssertEqual(decoded.selectorMap[5]?.nodeName, "A")
        XCTAssertEqual(decoded.selectorMap[5]?.xpath, "/html/body[1]/a[1]")
    }

    // MARK: - TabInfo identity

    func testTabInfoIdentityIsTabId() {
        let info = TabInfo(tabId: "abc-123", url: "https://example.com", title: "ex", parentTabId: nil)
        XCTAssertEqual(info.id, "abc-123")
    }
}
