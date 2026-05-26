import XCTest
@testable import Biscuits

/// Coverage for `VisualizationModels.swift`. The headliner test is
/// `VizTreeNode.nodeCount` — recent fix moved this from recursive to
/// iterative with a 1 million-node hard cap so an agent-supplied
/// 100_000-deep tree no longer blows the stack.
final class VisualizationModelsTests: XCTestCase {

    // MARK: - VizTreeNode.nodeCount

    func testNodeCountSingleLeaf() {
        let n = VizTreeNode(label: "x")
        XCTAssertEqual(n.nodeCount, 1)
    }

    func testNodeCountTwoLevels() {
        let n = VizTreeNode(label: "root", children: [
            VizTreeNode(label: "a"),
            VizTreeNode(label: "b"),
            VizTreeNode(label: "c"),
        ])
        XCTAssertEqual(n.nodeCount, 4)
    }

    func testNodeCountIsIterativeAndHandlesDeepSpine() {
        // 100_000-deep spine would blow the recursion stack if `nodeCount`
        // were recursive. Iterative walk handles it in O(n) time.
        let depth = 100_000
        var node = VizTreeNode(label: "leaf")
        for _ in 0..<depth {
            node = VizTreeNode(label: "n", children: [node])
        }
        // Confirm the count matches the depth+1 (root + spine).
        XCTAssertEqual(node.nodeCount, depth + 1)
    }

    func testNodeCountWideFanout() {
        let children = (0..<10_000).map { VizTreeNode(label: "k-\($0)") }
        let root = VizTreeNode(label: "r", children: children)
        XCTAssertEqual(root.nodeCount, 10_001)
    }

    /// Hard cap of 1_000_000 — pathological inputs are truncated at this
    /// number, not allowed to drive the walker indefinitely. We can't
    /// realistically build a 1.5M-node tree in test time, so we approximate
    /// with a structure that would overflow the cap if it were unbounded
    /// and assert nodeCount stops at the cap.
    func testNodeCountCapsAtOneMillion() {
        // Build a tree whose width is 1_100_000. The iterative walker pops
        // root, appends all children, then pops them one by one. The hard
        // cap stops counting at exactly 1_000_000.
        let kids = (0..<1_100_000).map { _ in VizTreeNode(label: "k") }
        let root = VizTreeNode(label: "r", children: kids)
        let count = root.nodeCount
        // Cap is exact: the walker bails the moment count >= 1M.
        XCTAssertEqual(count, 1_000_000, "nodeCount must cap at 1_000_000")
    }

    // MARK: - Codable round-trip sanity

    func testVizChartDataRoundTripsThroughJSON() throws {
        let original = VizChartData(
            title: "Sales",
            xLabel: "Q",
            yLabel: "$",
            series: [
                VizChartSeries(name: "2024", points: [
                    VizChartPoint(x: "Q1", y: 10),
                    VizChartPoint(x: "Q2", y: 15, label: "peak"),
                ], colorHex: "#FF0000"),
            ],
            style: "stacked"
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(VizChartData.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    func testVizGraphDataRoundTrips() throws {
        let graph = VizGraphData(
            title: "Flow",
            nodes: [
                VizGraphNode(id: "a", label: "Start", category: "k"),
                VizGraphNode(id: "b", label: "End", colorHex: "#0F0"),
            ],
            edges: [
                VizGraphEdge(from: "a", to: "b", label: "go", weight: 5),
            ]
        )
        let data = try JSONEncoder().encode(graph)
        let decoded = try JSONDecoder().decode(VizGraphData.self, from: data)
        XCTAssertEqual(decoded, graph)
    }

    func testVizHistogramDataDefaultsBinsToNil() {
        let h = VizHistogramData(title: "x", xLabel: nil, yLabel: nil, values: [1, 2, 3], bins: nil)
        XCTAssertNil(h.bins)
        XCTAssertEqual(h.values, [1, 2, 3])
    }

    // MARK: - VizChartData.flatPoints

    func testFlatPointsCollectsEveryPoint() {
        let d = VizChartData(
            title: "",
            series: [
                VizChartSeries(name: "a", points: [VizChartPoint(x: "1", y: 1), VizChartPoint(x: "2", y: 2)]),
                VizChartSeries(name: "b", points: [VizChartPoint(x: "1", y: 3)]),
            ]
        )
        XCTAssertEqual(d.flatPoints.count, 3)
        XCTAssertEqual(d.flatPoints.map(\.y), [1, 2, 3])
    }

    func testFlatPointsEmptyWhenNoSeries() {
        let d = VizChartData(title: "")
        XCTAssertTrue(d.flatPoints.isEmpty)
    }

    // MARK: - Identifiable

    func testVizTimelineEventIDComposition() {
        let e = VizTimelineEvent(
            date: "2026-01-01",
            title: "Launch",
            description: nil,
            colorHex: nil
        )
        XCTAssertEqual(e.id, "2026-01-01-Launch")
    }

    func testVizGanttTaskIDIsName() {
        let t = VizGanttTask(
            name: "Build",
            start: "2026-01-01",
            end: "2026-01-15",
            dependencies: nil,
            colorHex: nil
        )
        XCTAssertEqual(t.id, "Build")
    }

    func testVizChartSeriesIDIsName() {
        let s = VizChartSeries(name: "Q1", points: [])
        XCTAssertEqual(s.id, "Q1")
    }

    func testVizGraphNodeIDIsCustom() {
        let n = VizGraphNode(id: "n1", label: "First")
        XCTAssertEqual(n.id, "n1")
    }
}
