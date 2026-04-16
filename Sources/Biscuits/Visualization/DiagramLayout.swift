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

/// Classic Reingold-Tilford for a rooted tree. Returns a list of nodes with
/// positions normalized into `[0, 1]` on both axes. The renderer scales them
/// into the destination canvas.
enum TreeLayout {
    static func layoutTopDown(root: VizTreeNode, canvas: CGSize) -> [LaidOutNode] {
        // First assign IDs and collect nodes in BFS order.
        var flat: [LaidOutNode] = []
        var idCounter = 0
        var childrenByID: [Int: [Int]] = [:]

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
            for child in node.children ?? [] {
                let cid = visit(child, level: level + 1, parent: myID)
                kids.append(cid)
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
            for child in node.children ?? [] {
                let cid = visit(child, level: level + 1, parent: myID)
                kids.append(cid)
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
        let width = Double(canvas.width)
        let height = Double(canvas.height)
        let area = width * height
        let k = sqrt(area / Double(graph.nodes.count))
        var positions: [String: (x: Double, y: Double)] = [:]
        var displacements: [String: (x: Double, y: Double)] = [:]

        // Seed positions on a circle so the first iteration has structure
        // to work with — random placement tends to fling nodes off-canvas.
        let radius = min(width, height) / 3
        for (i, node) in graph.nodes.enumerated() {
            let angle = 2 * .pi * Double(i) / Double(graph.nodes.count)
            positions[node.id] = (
                x: width / 2 + cos(angle) * radius,
                y: height / 2 + sin(angle) * radius
            )
        }

        var t = width / 10  // Cooling temperature

        for _ in 0..<iterations {
            // Reset displacements.
            for node in graph.nodes { displacements[node.id] = (0, 0) }

            // Repulsive forces between every pair of nodes.
            for i in 0..<graph.nodes.count {
                for j in (i + 1)..<graph.nodes.count {
                    let a = graph.nodes[i].id
                    let b = graph.nodes[j].id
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
            for edge in graph.edges {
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
            for node in graph.nodes {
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
        return LaidOutGraph(positions: final, nodes: graph.nodes, edges: graph.edges)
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

        // Build adjacency + in-degree maps.
        var outgoing: [String: [String]] = [:]
        var incoming: [String: [String]] = [:]
        for edge in graph.edges {
            outgoing[edge.from, default: []].append(edge.to)
            incoming[edge.to, default: []].append(edge.from)
        }

        // Stage = longest path from any node with no incoming edges.
        var stage: [String: Int] = [:]
        for node in graph.nodes where incoming[node.id]?.isEmpty ?? true {
            stage[node.id] = 0
        }
        // Repeatedly relax until stable.
        for _ in 0..<graph.nodes.count {
            for edge in graph.edges {
                let fromStage = stage[edge.from] ?? 0
                let toStage = stage[edge.to] ?? 0
                if toStage < fromStage + 1 {
                    stage[edge.to] = fromStage + 1
                }
            }
        }
        // Nodes that never got a stage (unreachable from any source) go to
        // stage 0 so they still render.
        for node in graph.nodes where stage[node.id] == nil {
            stage[node.id] = 0
        }

        let maxStage = stage.values.max() ?? 0
        var stages: [[String]] = Array(repeating: [], count: maxStage + 1)
        for node in graph.nodes {
            stages[stage[node.id] ?? 0].append(node.id)
        }

        // Compute node weights = sum of incoming + outgoing edge weights.
        func weight(for id: String) -> Double {
            let inW = (incoming[id] ?? []).compactMap { from in
                graph.edges.first { $0.from == from && $0.to == id }?.weight ?? 1
            }.reduce(0, +)
            let outW = (outgoing[id] ?? []).compactMap { to in
                graph.edges.first { $0.from == id && $0.to == to }?.weight ?? 1
            }.reduce(0, +)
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
                let share = totalW > 0 ? weights[i] / totalW : 1.0 / Double(ids.count)
                let h = max(nodeMinHeight, CGFloat(share) * usableH)
                frames[id] = CGRect(x: x, y: y, width: nodeWidth, height: h)
                y += h + nodeGap
            }
        }

        return LaidOutSankey(nodeFrames: frames, stages: stages, edges: graph.edges)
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
