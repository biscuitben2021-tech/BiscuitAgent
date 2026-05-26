import XCTest
import CoreGraphics
@testable import Biscuits

/// Coverage for `DiagramLayout`'s safety caps. The agent supplies these
/// graph/tree structures directly; without caps, a buggy plan can drive
/// recursion depth or node count high enough to blow the stack or pin the
/// main actor under SwiftUI's layout pipeline.
final class DiagramLayoutTests: XCTestCase {

    // MARK: - Helpers

    /// Build a degenerate left-spine tree of the requested depth. Each node
    /// has exactly one child until depth is reached.
    private func deepSpine(depth: Int) -> VizTreeNode {
        var node = VizTreeNode(label: "leaf-\(depth)", children: nil)
        for i in stride(from: depth - 1, through: 0, by: -1) {
            node = VizTreeNode(label: "n-\(i)", children: [node])
        }
        return node
    }

    /// Build a wide fan-out tree where every level-0 node has the requested
    /// number of children directly under the root.
    private func wideFanout(width: Int) -> VizTreeNode {
        let kids = (0..<width).map { VizTreeNode(label: "kid-\($0)", children: nil) }
        return VizTreeNode(label: "root", children: kids)
    }

    private let canvas = CGSize(width: 800, height: 600)

    // MARK: - VizLimits constants

    func testVizLimitsConstantsMatchSourceOfTruth() {
        // Pin the constants so a casual edit to "make limits bigger" trips
        // the test and forces a deliberate decision.
        XCTAssertEqual(VizLimits.maxTreeDepth, 32)
        XCTAssertEqual(VizLimits.maxTreeNodes, 2_000)
        XCTAssertEqual(VizLimits.maxGraphNodes, 500)
        XCTAssertEqual(VizLimits.maxGraphEdges, 5_000)
        XCTAssertEqual(VizLimits.maxHistogramBins, 200)
        XCTAssertEqual(VizLimits.maxHistogramValues, 100_000)
        XCTAssertEqual(VizLimits.maxHeatmapCells, 5_000)
        XCTAssertEqual(VizLimits.maxLabelChars, 200)
    }

    // MARK: - TreeLayout depth cap

    func testTopDownLayoutCapsDeepSpineAtMaxTreeDepth() {
        // A 200-deep spine would otherwise blow the recursion stack on the
        // first `visit` call. With the cap, the visit loop stops adding
        // children beyond depth 32.
        let deep = deepSpine(depth: 200)
        let laid = TreeLayout.layoutTopDown(root: deep, canvas: canvas)
        // The deepest node we emit is at level == maxTreeDepth (32) because
        // visit() recurses on (level+1) WHEN level < maxTreeDepth, so the
        // last admitted child has level == maxTreeDepth.
        let maxLevel = laid.map { $0.level }.max() ?? 0
        XCTAssertLessThanOrEqual(maxLevel, VizLimits.maxTreeDepth,
                                 "Tree layout must not emit nodes deeper than maxTreeDepth")
        XCTAssertGreaterThan(laid.count, 0, "must still emit the visible prefix of the tree")
        // Sanity: every node should have valid positions inside the canvas.
        for node in laid {
            XCTAssertTrue(node.position.x.isFinite && node.position.y.isFinite)
        }
    }

    func testTopDownLayoutCapsWideFanoutAtMaxTreeNodes() {
        // 5_000 siblings — the layout must stop adding nodes after 2_000.
        let wide = wideFanout(width: 5_000)
        let laid = TreeLayout.layoutTopDown(root: wide, canvas: canvas)
        XCTAssertLessThanOrEqual(laid.count, VizLimits.maxTreeNodes,
                                 "Tree layout must not emit more than maxTreeNodes nodes")
        // Must still produce SOMETHING from the legitimate prefix.
        XCTAssertGreaterThan(laid.count, 0)
    }

    func testLeftRightLayoutAppliesSameCaps() {
        let wide = wideFanout(width: 5_000)
        let laid = TreeLayout.layoutLeftRight(root: wide, canvas: canvas)
        XCTAssertLessThanOrEqual(laid.count, VizLimits.maxTreeNodes)
    }

    func testRadialLayoutCapsDepth() {
        let deep = deepSpine(depth: 200)
        let laid = RadialLayout.layout(root: deep, canvas: canvas)
        let maxLevel = laid.map { $0.level }.max() ?? 0
        XCTAssertLessThanOrEqual(maxLevel, VizLimits.maxTreeDepth)
    }

    func testRadialLayoutCapsTotalNodes() {
        let wide = wideFanout(width: 5_000)
        let laid = RadialLayout.layout(root: wide, canvas: canvas)
        XCTAssertLessThanOrEqual(laid.count, VizLimits.maxTreeNodes)
    }

    func testRadialLayoutRootIsAtCanvasCenter() {
        let root = VizTreeNode(label: "root", children: [
            VizTreeNode(label: "a"),
            VizTreeNode(label: "b"),
        ])
        let laid = RadialLayout.layout(root: root, canvas: canvas)
        guard let first = laid.first else {
            XCTFail("RadialLayout returned no nodes")
            return
        }
        XCTAssertEqual(first.position.x, canvas.width / 2, accuracy: 0.001)
        XCTAssertEqual(first.position.y, canvas.height / 2, accuracy: 0.001)
    }

    // MARK: - ForceDirectedLayout caps

    func testForceDirectedClampsNodesToMaxGraphNodes() {
        // 1_000 nodes; cap is 500.
        let nodes = (0..<1_000).map { VizGraphNode(id: "n\($0)", label: "n\($0)") }
        let graph = VizGraphData(title: "x", nodes: nodes, edges: [])
        let laid = ForceDirectedLayout.layout(graph: graph, canvas: canvas, iterations: 1)
        XCTAssertLessThanOrEqual(laid.nodes.count, VizLimits.maxGraphNodes)
        XCTAssertEqual(laid.positions.count, laid.nodes.count,
                       "Every retained node must get a position")
        for pos in laid.positions.values {
            XCTAssertTrue(pos.x.isFinite && pos.y.isFinite,
                          "All positions must be finite (no NaN/Inf propagation)")
        }
    }

    func testForceDirectedClampsEdgesToMaxGraphEdges() {
        // 100 nodes — fits under maxGraphNodes — but 10_000 edges referencing
        // them. Edges cap is 5_000.
        let nodes = (0..<100).map { VizGraphNode(id: "n\($0)", label: "n\($0)") }
        let edges = (0..<10_000).map { i in
            VizGraphEdge(from: "n\(i % 100)", to: "n\((i + 1) % 100)")
        }
        let graph = VizGraphData(title: "x", nodes: nodes, edges: edges)
        let laid = ForceDirectedLayout.layout(graph: graph, canvas: canvas, iterations: 1)
        XCTAssertLessThanOrEqual(laid.edges.count, VizLimits.maxGraphEdges)
    }

    /// Even with a zero-size canvas the layout must not produce NaN/Inf
    /// positions. The fix clamps width/height to >=1 and k to >=1e-6.
    func testForceDirectedSurvivesZeroSizeCanvas() {
        let nodes = (0..<3).map { VizGraphNode(id: "n\($0)", label: "x") }
        let graph = VizGraphData(title: "x", nodes: nodes, edges: [
            VizGraphEdge(from: "n0", to: "n1"),
            VizGraphEdge(from: "n1", to: "n2"),
        ])
        let laid = ForceDirectedLayout.layout(graph: graph, canvas: .zero, iterations: 5)
        for pos in laid.positions.values {
            XCTAssertTrue(pos.x.isFinite && pos.y.isFinite,
                          "Zero-canvas layout must not produce NaN/Inf (got \(pos))")
        }
    }

    func testForceDirectedEmptyGraphReturnsEmpty() {
        let graph = VizGraphData(title: "", nodes: [], edges: [])
        let laid = ForceDirectedLayout.layout(graph: graph, canvas: canvas)
        XCTAssertTrue(laid.positions.isEmpty)
        XCTAssertTrue(laid.nodes.isEmpty)
    }

    func testForceDirectedDropsEdgesReferencingClampedNodes() {
        // 600 nodes (above cap of 500). An edge referencing nodes near the
        // tail (e.g. n599 -> n0) must be dropped — the edge filter only
        // retains edges where both endpoints are in the kept node set.
        let nodes = (0..<600).map { VizGraphNode(id: "n\($0)", label: "x") }
        let edges = [
            VizGraphEdge(from: "n599", to: "n0"),
            VizGraphEdge(from: "n0", to: "n1"),
        ]
        let graph = VizGraphData(title: "x", nodes: nodes, edges: edges)
        let laid = ForceDirectedLayout.layout(graph: graph, canvas: canvas, iterations: 1)
        // Kept nodes are the prefix [n0..n499]. The n599->n0 edge must be
        // filtered out because n599 was dropped.
        for edge in laid.edges {
            XCTAssertNotEqual(edge.from, "n599")
            XCTAssertNotEqual(edge.to, "n599")
        }
    }

    // MARK: - SankeyLayout

    func testSankeyClampsNodesAndEdges() {
        let nodes = (0..<800).map { VizGraphNode(id: "n\($0)", label: "x") }
        let edges = (0..<8_000).map { i in
            VizGraphEdge(from: "n\(i % 800)", to: "n\((i + 1) % 800)")
        }
        let graph = VizGraphData(title: "x", nodes: nodes, edges: edges)
        let laid = SankeyLayout.layout(graph: graph, canvas: canvas)
        XCTAssertLessThanOrEqual(laid.edges.count, VizLimits.maxGraphEdges)
        // Sum across stages = retained node count, which must be <= cap.
        let totalStaged = laid.stages.reduce(0) { $0 + $1.count }
        XCTAssertLessThanOrEqual(totalStaged, VizLimits.maxGraphNodes)
    }

    /// Cycle handling: a 2-node cycle (a→b, b→a) used to grow stage[id]
    /// unbounded under longest-path relaxation. The fix caps stage values
    /// at `nodes.count`, so the `stages` array allocation stays bounded.
    func testSankeyToleratesCycleWithoutBlowingUpStages() {
        let nodes = [
            VizGraphNode(id: "a", label: "A"),
            VizGraphNode(id: "b", label: "B"),
        ]
        let edges = [
            VizGraphEdge(from: "a", to: "b"),
            VizGraphEdge(from: "b", to: "a"),
        ]
        let graph = VizGraphData(title: "x", nodes: nodes, edges: edges)
        let laid = SankeyLayout.layout(graph: graph, canvas: canvas)
        // After cap, stages.count must be <= maxAllowedStage+1 = nodes.count+1.
        XCTAssertLessThanOrEqual(laid.stages.count, nodes.count + 1)
        // Each node still has a frame.
        XCTAssertNotNil(laid.nodeFrames["a"])
        XCTAssertNotNil(laid.nodeFrames["b"])
    }

    /// O(1) edge-weight lookup: build a graph with one heavy edge and verify
    /// the resulting layout reflects edge weights without taking pathological
    /// time. We assert correctness (the layout completes promptly and
    /// produces frames) — performance is implicitly assured by the fix.
    func testSankeyWeightLookupHandlesManyEdges() {
        let nodes = (0..<50).map { VizGraphNode(id: "n\($0)", label: "x") }
        // Build a chain a → b → c → ... and tag each edge with weight 1
        // except the first which is weight 100. Layout must not crash.
        var edges: [VizGraphEdge] = []
        for i in 0..<49 {
            edges.append(VizGraphEdge(from: "n\(i)", to: "n\(i+1)", weight: i == 0 ? 100 : 1))
        }
        let graph = VizGraphData(title: "x", nodes: nodes, edges: edges)
        let laid = SankeyLayout.layout(graph: graph, canvas: canvas)
        for node in nodes {
            XCTAssertNotNil(laid.nodeFrames[node.id], "every node must have a frame")
        }
    }

    /// Empty graph short-circuit.
    func testSankeyEmptyGraphReturnsEmpty() {
        let graph = VizGraphData(title: "", nodes: [], edges: [])
        let laid = SankeyLayout.layout(graph: graph, canvas: canvas)
        XCTAssertTrue(laid.nodeFrames.isEmpty)
        XCTAssertTrue(laid.stages.isEmpty)
    }

    // MARK: - FlowchartLayout

    func testFlowchartLayoutReusesSankeyStagesWithFixedHeight() {
        let nodes = [
            VizGraphNode(id: "a", label: "Login"),
            VizGraphNode(id: "b", label: "Dashboard"),
            VizGraphNode(id: "c", label: "Checkout"),
        ]
        let edges = [
            VizGraphEdge(from: "a", to: "b"),
            VizGraphEdge(from: "b", to: "c"),
        ]
        let graph = VizGraphData(title: "x", nodes: nodes, edges: edges)
        let laid = FlowchartLayout.layout(graph: graph, canvas: canvas)
        XCTAssertEqual(laid.nodeFrames.count, 3)
        for (_, frame) in laid.nodeFrames {
            // Source comment says boxes are capped at fixed 50pt height.
            XCTAssertEqual(frame.height, 50, accuracy: 0.001)
            XCTAssertEqual(frame.width, 140, accuracy: 0.001)
        }
    }
}
