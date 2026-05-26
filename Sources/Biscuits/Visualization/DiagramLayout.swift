import Foundation
import CoreGraphics

// MARK: - Laid-out node

/// A tree node with a resolved `(x, y)` position, shared by mind map / org
/// chart / tree / flowchart renderers. `level` is the depth from the root.
struct LaidOutNode: Identifiable {
    let id: Int
    let label: String
    let note: String?
    let colorHex: String?
    let level: Int
    let parentID: Int?
    var position: CGPoint
    /// Child IDs in the laid-out graph. Used by the view layer to draw
    /// edges (parent → child line segments).
    var childIDs: [Int]
}

// MARK: - Reingold-Tilford (top-down / org-chart)

/// Hard caps applied to agent-supplied tree/graph inputs. The agent provides
/// these structures directly; without caps, a malicious or buggy plan can
/// drive recursion depth or node count high enough to blow the stack or
/// pin the main actor under SwiftUI layout. BUG FIX: enforce limits.
enum VizLimits {
    /// Max recursion depth for VizTreeNode walks. Above this, deeper children
    /// are dropped silently — the diagram still renders.
    static let maxTreeDepth: Int = 32
    /// Max total node count produced by a single tree layout call.
    static let maxTreeNodes: Int = 2_000
    /// Max graph nodes for force-directed / Sankey / flowchart layouts.
    /// Force-directed is O(n² × iterations); past this the layout stalls.
    static let maxGraphNodes: Int = 500
    /// Max graph edges to keep per layout (prevents pathological edge lists).
    static let maxGraphEdges: Int = 5_000
    /// Max bin count for histograms — bound the allocation.
    static let maxHistogramBins: Int = 200
    /// Max histogram input values to consider.
    static let maxHistogramValues: Int = 100_000
    /// Max heatmap cells to draw.
    static let maxHeatmapCells: Int = 5_000
    /// Max label string length rendered per node. Past this we truncate so
    /// SwiftUI's text measurement doesn't churn on attacker-supplied 1 MB
    /// strings inside a 200×200 canvas cell.
    static let maxLabelChars: Int = 200
}

/// Classic Reingold-Tilford for a rooted tree. Returns a list of nodes with
/// positions normalized into `[0, 1]` on both axes. The renderer scales them
/// into the destination canvas.
enum TreeLayout {
    static func layoutTopDown(root: VizTreeNode, canvas: CGSize) -> [LaidOutNode] {
        // First assign IDs and collect nodes in BFS order.
        var flat: [LaidOutNode] = []
        var idCounter = 0
        var childrenByID: [Int: [Int]] = [:]
        // BUG FIX: cap recursion depth AND total node count so an agent
        // can't crash the app by sending a 10,000-deep or 1,000,000-node tree.
        func visit(_ node: VizTreeNode, level: Int, parent: Int?) -> Int {
            let myID = idCounter
            idCounter += 1
            flat.append(
                LaidOutNode(
                    id: myID,
                    label: node.label,
                    note: node.note,
                    colorHex: node.colorHex,
                    level: level,
                    parentID: parent,
                    position: .zero,
                    childIDs: []
                )
            )
            var kids: [Int] = []
            if level < VizLimits.maxTreeDepth {
                for child in node.children ?? [] {
                    if idCounter >= VizLimits.maxTreeNodes { break }
                    let cid = visit(child, level: level + 1, parent: myID)
                    kids.append(cid)
                }
            }
            childrenByID[myID] = kids
            flat[myID].childIDs = kids
            return myID
        }
        _ = visit(root, level: 0, parent: nil)

        // Compute x as in-order leaf index; y as level.
        // First pass: assign x for leaves.
        var leafCounter: Double = 0
        var xByID: [Int: Double] = [:]

        func assignX(_ id: Int) {
            let kids = childrenByID[id] ?? []
            if kids.isEmpty {
                xByID[id] = leafCounter
                leafCounter += 1
                return
            }
            for k in kids { assignX(k) }
            // Parent sits at midpoint of its children's x values.
            let kidsX = kids.compactMap { xByID[$0] }
            let lo = kidsX.min() ?? 0
            let hi = kidsX.max() ?? 0
            xByID[id] = (lo + hi) / 2.0
        }
        assignX(0)

        let totalLeaves = max(1.0, leafCounter - 1)
        let maxLevel = flat.map { $0.level }.max() ?? 0
        let levelHeight = maxLevel == 0 ? 1.0 : Double(maxLevel)

        // Normalize into (canvas) with padding.
        let paddingX: CGFloat = 60
        let paddingY: CGFloat = 60
        let usableW = canvas.width - paddingX * 2
        let usableH = canvas.height - paddingY * 2

        for i in 0..<flat.count {
            let nx = xByID[flat[i].id] ?? 0
            let normX = totalLeaves > 0 ? nx / totalLeaves : 0.5
            let normY = Double(flat[i].level) / levelHeight
            flat[i].position = CGPoint(
                x: paddingX + CGFloat(normX) * usableW,
                y: paddingY + CGFloat(normY) * usableH
            )
        }
        return flat
    }

    /// Horizontal tree — root on the left, leaves on the right. Used by the
    /// file-tree style `viz_tree` renderer.
    static func layoutLeftRight(root: VizTreeNode, canvas: CGSize) -> [LaidOutNode] {
        // Produce top-down layout then swap axes.
        let topDown = layoutTopDown(root: root, canvas: CGSize(width: canvas.height, height: canvas.width))
        return topDown.map { node in
            var copy = node
            copy.position = CGPoint(x: node.position.y, y: node.position.x)
            return copy
        }
    }
}

// MARK: - Radial (mind map)

enum RadialLayout {
    /// Place the root at the canvas centre and arrange descendants on
    /// concentric rings, each ring partitioned by ancestor sector. This is
    /// the layout users recognise as a "mind map".
    static func layout(root: VizTreeNode, canvas: CGSize) -> [LaidOutNode] {
        var flat: [LaidOutNode] = []
        var idCounter = 0
        var childrenByID: [Int: [Int]] = [:]
        // BUG FIX: same recursion/total caps as TreeLayout — agent-supplied
        // tree depth/breadth could otherwise blow the stack.
        func visit(_ node: VizTreeNode, level: Int, parent: Int?) -> Int {
            let myID = idCounter
            idCounter += 1
            flat.append(
                LaidOutNode(
                    id: myID,
                    label: node.label,
                    note: node.note,
                    colorHex: node.colorHex,
                    level: level,
                    parentID: parent,
                    position: .zero,
                    childIDs: []
                )
            )
            var kids: [Int] = []
            if level < VizLimits.maxTreeDepth {
                for child in node.children ?? [] {
                    if idCounter >= VizLimits.maxTreeNodes { break }
                    let cid = visit(child, level: level + 1, parent: myID)
                    kids.append(cid)
                }
            }
            childrenByID[myID] = kids
            flat[myID].childIDs = kids
            return myID
        }
        _ = visit(root, level: 0, parent: nil)

        let centre = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
        let maxLevel = flat.map { $0.level }.max() ?? 0
        let maxRadius = min(canvas.width, canvas.height) / 2 - 50
        let levelCount = max(1, maxLevel)

        // Root sits at the centre.
        flat[0].position = centre

        // For each non-root node, assign an angle by subdividing its
        // parent's sector. Level 1 splits 2π evenly; deeper levels inherit
        // their parent's slice.
        var sectorByID: [Int: (start: Double, end: Double)] = [0: (0, 2 * .pi)]

        func placeChildren(of parentID: Int) {
            let kids = childrenByID[parentID] ?? []
            guard !kids.isEmpty else { return }
            let sector = sectorByID[parentID] ?? (0, 2 * .pi)
            let slice = (sector.end - sector.start) / Double(kids.count)
            for (i, kid) in kids.enumerated() {
                let start = sector.start + Double(i) * slice
                let end = start + slice
                sectorByID[kid] = (start, end)
                let mid = (start + end) / 2.0
                let levelRadius = maxRadius * Double(flat[kid].level) / Double(levelCount)
                let x = centre.x + CGFloat(cos(mid) * levelRadius)
                let y = centre.y + CGFloat(sin(mid) * levelRadius)
                flat[kid].position = CGPoint(x: x, y: y)
                placeChildren(of: kid)
            }
        }
        placeChildren(of: 0)

        return flat
    }
}

// MARK: - Force-directed (network / knowledge graph)

/// Fruchterman-Reingold force-directed layout. Runs a fixed number of
/// iterations — stable enough for small graphs (< 100 nodes) without the
/// complexity of convergence detection.
enum ForceDirectedLayout {
    struct LaidOutGraph {
        let positions: [String: CGPoint]
        let nodes: [VizGraphNode]
        let edges: [VizGraphEdge]
    }

    static func layout(graph: VizGraphData, canvas: CGSize, iterations: Int = 50) -> LaidOutGraph {
        guard !graph.nodes.isEmpty else {
            return LaidOutGraph(positions: [:], nodes: graph.nodes, edges: graph.edges)
        }
        // BUG FIX: clamp agent-supplied graph size so a 10,000-node payload
        // can't pin the main actor under an O(n² × iterations) inner loop.
        //
        // BUG FIX (silent truncation degrades centrality): the previous
        // implementation kept `graph.nodes.prefix(N)` — i.e. the first N
        // nodes in the order the agent supplied them. If the most-connected
        // nodes are anywhere after position N they get dropped, and edges
        // pointing at them are filtered out too — leaving the user with a
        // visually-disconnected cloud where the centerpiece nodes are gone.
        // Sort nodes by degree (count of incident edges) before capping so
        // the most-connected nodes survive. Ties resolve in the agent's
        // supplied order so deterministic small graphs render unchanged.
        let nodesCap: [VizGraphNode]
        if graph.nodes.count > VizLimits.maxGraphNodes {
            var degree: [String: Int] = [:]
            for e in graph.edges {
                degree[e.from, default: 0] += 1
                degree[e.to, default: 0] += 1
            }
            // Stable sort by degree (desc) — Swift's sort is not stable, so
            // we attach the original index as the tiebreaker.
            let indexed = graph.nodes.enumerated().map { ($0.offset, $0.element) }
            let ranked = indexed.sorted { lhs, rhs in
                let dl = degree[lhs.1.id, default: 0]
                let dr = degree[rhs.1.id, default: 0]
                if dl != dr { return dl > dr }
                return lhs.0 < rhs.0
            }
            nodesCap = ranked.prefix(VizLimits.maxGraphNodes).map { $0.1 }
        } else {
            nodesCap = Array(graph.nodes)
        }
        let allowedIDs = Set(nodesCap.map { $0.id })
        let edgesCap = graph.edges.lazy
            .filter { allowedIDs.contains($0.from) && allowedIDs.contains($0.to) }
            .prefix(VizLimits.maxGraphEdges)
        let edges = Array(edgesCap)
        // BUG FIX: guard against zero/negative canvas. When width or height is 0
        // (off-screen layout, pre-frame Preview), `area` collapses to 0 and
        // `k = sqrt(0) = 0`, then attractive `force = (dist*dist)/k = +inf`,
        // which propagates NaN/Inf through every position. Clamp to a minimum.
        let width = max(1.0, Double(canvas.width))
        let height = max(1.0, Double(canvas.height))
        let area = width * height
        let k = max(1e-6, sqrt(area / Double(nodesCap.count)))
        var positions: [String: (x: Double, y: Double)] = [:]
        var displacements: [String: (x: Double, y: Double)] = [:]

        // Seed positions on a circle so the first iteration has structure
        // to work with — random placement tends to fling nodes off-canvas.
        let radius = min(width, height) / 3
        for (i, node) in nodesCap.enumerated() {
            let angle = 2 * .pi * Double(i) / Double(nodesCap.count)
            positions[node.id] = (
                x: width / 2 + cos(angle) * radius,
                y: height / 2 + sin(angle) * radius
            )
        }

        var t = width / 10  // Cooling temperature

        for _ in 0..<iterations {
            // Reset displacements.
            for node in nodesCap { displacements[node.id] = (0, 0) }

            // Repulsive forces between every pair of nodes.
            for i in 0..<nodesCap.count {
                for j in (i + 1)..<nodesCap.count {
                    let a = nodesCap[i].id
                    let b = nodesCap[j].id
                    guard let pa = positions[a], let pb = positions[b] else { continue }
                    let dx = pa.x - pb.x
                    let dy = pa.y - pb.y
                    let dist = max(0.01, sqrt(dx * dx + dy * dy))
                    let force = (k * k) / dist
                    let fx = (dx / dist) * force
                    let fy = (dy / dist) * force
                    displacements[a]?.x += fx
                    displacements[a]?.y += fy
                    displacements[b]?.x -= fx
                    displacements[b]?.y -= fy
                }
            }

            // Attractive forces along edges.
            for edge in edges {
                guard let pa = positions[edge.from], let pb = positions[edge.to] else { continue }
                let dx = pa.x - pb.x
                let dy = pa.y - pb.y
                let dist = max(0.01, sqrt(dx * dx + dy * dy))
                let force = (dist * dist) / k
                let fx = (dx / dist) * force
                let fy = (dy / dist) * force
                displacements[edge.from]?.x -= fx
                displacements[edge.from]?.y -= fy
                displacements[edge.to]?.x += fx
                displacements[edge.to]?.y += fy
            }

            // Apply displacements limited by temperature, then clamp into canvas.
            for node in nodesCap {
                guard var pos = positions[node.id], let disp = displacements[node.id] else { continue }
                let dispMag = max(0.01, sqrt(disp.x * disp.x + disp.y * disp.y))
                let clampedMag = min(dispMag, t)
                pos.x += (disp.x / dispMag) * clampedMag
                pos.y += (disp.y / dispMag) * clampedMag
                // Clamp into the canvas frame with a margin.
                let margin = 40.0
                pos.x = min(max(pos.x, margin), width - margin)
                pos.y = min(max(pos.y, margin), height - margin)
                positions[node.id] = pos
            }

            // Cool the temperature linearly.
            t = max(1, t * 0.95)
        }

        var final: [String: CGPoint] = [:]
        for (k, v) in positions {
            final[k] = CGPoint(x: v.x, y: v.y)
        }
        return LaidOutGraph(positions: final, nodes: nodesCap, edges: edges)
    }
}

// MARK: - Sankey stage packing

/// Simple left-to-right Sankey layout. Nodes are placed into "stages"
/// determined by longest-path from any source node, then stacked
/// vertically within each stage proportional to their flow weight.
enum SankeyLayout {
    struct LaidOutSankey {
        let nodeFrames: [String: CGRect]
        let stages: [[String]]
        let edges: [VizGraphEdge]
    }

    static func layout(graph: VizGraphData, canvas: CGSize) -> LaidOutSankey {
        guard !graph.nodes.isEmpty else {
            return LaidOutSankey(nodeFrames: [:], stages: [], edges: graph.edges)
        }
        // BUG FIX: bound agent-supplied graph size. Per-edge work is O(n) in
        // weight lookup, so a million-edge payload would freeze the layout.
        let nodesCap = Array(graph.nodes.prefix(VizLimits.maxGraphNodes))
        let allowedIDs = Set(nodesCap.map { $0.id })
        let edges = Array(
            graph.edges.lazy
                .filter { allowedIDs.contains($0.from) && allowedIDs.contains($0.to) }
                .prefix(VizLimits.maxGraphEdges)
        )

        // Build adjacency + in-degree maps.
        var outgoing: [String: [String]] = [:]
        var incoming: [String: [String]] = [:]
        for edge in edges {
            outgoing[edge.from, default: []].append(edge.to)
            incoming[edge.to, default: []].append(edge.from)
        }

        // Stage = longest path from any node with no incoming edges.
        var stage: [String: Int] = [:]
        for node in nodesCap where incoming[node.id]?.isEmpty ?? true {
            stage[node.id] = 0
        }
        // Repeatedly relax until stable. Cap stage values so a cycle in the
        // edge list (which the Sankey "longest path" relaxation cannot detect)
        // cannot blow up `stages` array allocation below.
        // BUG FIX: previously `stage[edge.to] = fromStage + 1` had no upper
        // bound — a cycle (a→b→a) would grow stage values to nodes.count and
        // allocate an `nodes.count`-deep `stages` array (mostly empty).
        let maxAllowedStage = max(1, nodesCap.count)
        for _ in 0..<nodesCap.count {
            for edge in edges {
                let fromStage = stage[edge.from] ?? 0
                let toStage = stage[edge.to] ?? 0
                if toStage < fromStage + 1 {
                    stage[edge.to] = min(fromStage + 1, maxAllowedStage)
                }
            }
        }
        // Nodes that never got a stage (unreachable from any source) go to
        // stage 0 so they still render.
        for node in nodesCap where stage[node.id] == nil {
            stage[node.id] = 0
        }

        let maxStage = stage.values.max() ?? 0
        var stages: [[String]] = Array(repeating: [], count: maxStage + 1)
        for node in nodesCap {
            stages[stage[node.id] ?? 0].append(node.id)
        }

        // Compute node weights = sum of incoming + outgoing edge weights.
        // BUG FIX: replace O(n) `edges.first { ... }` per neighbour with a
        // pre-built `[edgeKey: weight]` lookup so the weight calc isn't O(E²).
        var edgeWeight: [String: Double] = [:]
        for edge in edges {
            edgeWeight["\(edge.from)→\(edge.to)"] = edge.weight ?? 1
        }
        func weight(for id: String) -> Double {
            let inW = (incoming[id] ?? []).reduce(0.0) { acc, from in
                acc + (edgeWeight["\(from)→\(id)"] ?? 1)
            }
            let outW = (outgoing[id] ?? []).reduce(0.0) { acc, to in
                acc + (edgeWeight["\(id)→\(to)"] ?? 1)
            }
            return max(inW, outW, 1)
        }

        // Layout stages.
        let marginX: CGFloat = 40
        let marginY: CGFloat = 40
        let stageSpacing = stages.count > 1
            ? (canvas.width - marginX * 2) / CGFloat(stages.count - 1)
            : 0
        let nodeWidth: CGFloat = 120
        let nodeMinHeight: CGFloat = 30
        let nodeGap: CGFloat = 12

        var frames: [String: CGRect] = [:]
        for (stageIdx, ids) in stages.enumerated() {
            let x = marginX + stageSpacing * CGFloat(stageIdx)
            // Sum weights to distribute the vertical space proportionally.
            let weights = ids.map { weight(for: $0) }
            let totalW = weights.reduce(0, +)
            let usableH = canvas.height - marginY * 2 - nodeGap * CGFloat(max(0, ids.count - 1))
            var y = marginY
            for (i, id) in ids.enumerated() {
                // BUG FIX: avoid division by zero when a stage has no nodes
                // (shouldn't happen by construction, but defensive).
                let share: Double
                if totalW > 0 {
                    share = weights[i] / totalW
                } else if !ids.isEmpty {
                    share = 1.0 / Double(ids.count)
                } else {
                    share = 1.0
                }
                let h = max(nodeMinHeight, CGFloat(share) * usableH)
                frames[id] = CGRect(x: x, y: y, width: nodeWidth, height: h)
                y += h + nodeGap
            }
        }

        return LaidOutSankey(nodeFrames: frames, stages: stages, edges: edges)
    }
}

// MARK: - Flowchart DAG layout (simple longest-path)

/// Same longest-path assignment as Sankey, but renders centred boxes with
/// arrows. Good for linear DAG flows like "Login → Dashboard → Checkout".
enum FlowchartLayout {
    struct LaidOutFlow {
        let nodeFrames: [String: CGRect]
        let edges: [VizGraphEdge]
    }

    static func layout(graph: VizGraphData, canvas: CGSize) -> LaidOutFlow {
        // Reuse sankey stage assignment, but paint nodes uniformly-sized.
        let sankey = SankeyLayout.layout(graph: graph, canvas: canvas)
        var frames: [String: CGRect] = [:]
        for (id, frame) in sankey.nodeFrames {
            // Cap box height so long flow lists don't make each box huge.
            let height: CGFloat = 50
            let centerY = frame.midY
            frames[id] = CGRect(
                x: frame.minX,
                y: centerY - height / 2,
                width: 140,
                height: height
            )
        }
        return LaidOutFlow(nodeFrames: frames, edges: sankey.edges)
    }
}
