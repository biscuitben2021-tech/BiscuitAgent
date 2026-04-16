import SwiftUI
import CoreGraphics

// MARK: - Shared diagram card

/// Same visual chrome as `VizChartCard` but with the drawing surface as a
/// `Canvas` — gives the diagram subviews a concrete rect to lay out into.
private struct VizDiagramCard<Content: View>: View {
    let title: String
    let size: CGSize
    let content: Content

    init(title: String, size: CGSize, @ViewBuilder content: () -> Content) {
        self.title = title
        self.size = size
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.black)
            }
            content
                .frame(width: size.width, height: size.height)
        }
        .padding(24)
        .background(Color.white)
    }
}

// MARK: - Mind map

struct VizMindMapView: View {
    let title: String
    let root: VizTreeNode
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let nodes = RadialLayout.layout(root: root, canvas: canvas)
            ZStack {
                // Edges
                Canvas { ctx, _ in
                    for node in nodes where node.parentID != nil {
                        guard let parent = nodes.first(where: { $0.id == node.parentID }) else { continue }
                        var path = Path()
                        path.move(to: parent.position)
                        path.addLine(to: node.position)
                        ctx.stroke(path, with: .color(Color.gray.opacity(0.5)), lineWidth: 1.5)
                    }
                }
                // Nodes
                ForEach(nodes) { node in
                    nodeBubble(node)
                        .position(node.position)
                }
            }
        }
    }

    @ViewBuilder
    private func nodeBubble(_ node: LaidOutNode) -> some View {
        let color = VizPalette.resolve(hex: node.colorHex, fallbackIndex: node.level)
        VStack(spacing: 2) {
            Text(node.label)
                .font(.system(size: node.level == 0 ? 16 : 12, weight: node.level == 0 ? .bold : .medium))
                .foregroundColor(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let note = node.note, !note.isEmpty {
                Text(note)
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, node.level == 0 ? 14 : 10)
        .padding(.vertical, node.level == 0 ? 10 : 6)
        .background(
            Capsule()
                .fill(color)
                .shadow(color: .black.opacity(0.1), radius: 3, y: 2)
        )
    }
}

// MARK: - Flowchart

struct VizFlowchartView: View {
    let title: String
    let graph: VizGraphData
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let layout = FlowchartLayout.layout(graph: graph, canvas: canvas)
            ZStack {
                // Edges with arrows
                Canvas { ctx, _ in
                    for edge in layout.edges {
                        guard let from = layout.nodeFrames[edge.from],
                              let to = layout.nodeFrames[edge.to] else { continue }
                        let start = CGPoint(x: from.maxX, y: from.midY)
                        let end = CGPoint(x: to.minX, y: to.midY)
                        var path = Path()
                        path.move(to: start)
                        // Elbow through the midpoint so arrows don't cross
                        // nodes in the next column.
                        let midX = (start.x + end.x) / 2
                        path.addLine(to: CGPoint(x: midX, y: start.y))
                        path.addLine(to: CGPoint(x: midX, y: end.y))
                        path.addLine(to: end)
                        ctx.stroke(path, with: .color(.gray), lineWidth: 1.5)
                        // Arrowhead
                        let arrow = arrowHead(at: end, pointing: .east)
                        ctx.fill(arrow, with: .color(.gray))
                    }
                }
                // Nodes
                ForEach(graph.nodes) { node in
                    if let frame = layout.nodeFrames[node.id] {
                        nodeBox(node)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func nodeBox(_ node: VizGraphNode) -> some View {
        let colorIndex = abs(node.category?.hashValue ?? node.id.hashValue) % VizPalette.colors.count
        let color = VizPalette.resolve(hex: node.colorHex, fallbackIndex: colorIndex)
        Text(node.label)
            .font(.system(size: 12, weight: .medium))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(color)
                    .shadow(color: .black.opacity(0.15), radius: 3, y: 2)
            )
    }

    private enum ArrowDirection { case east, south }

    private func arrowHead(at point: CGPoint, pointing: ArrowDirection) -> Path {
        var path = Path()
        let size: CGFloat = 6
        switch pointing {
        case .east:
            path.move(to: point)
            path.addLine(to: CGPoint(x: point.x - size, y: point.y - size / 2))
            path.addLine(to: CGPoint(x: point.x - size, y: point.y + size / 2))
        case .south:
            path.move(to: point)
            path.addLine(to: CGPoint(x: point.x - size / 2, y: point.y - size))
            path.addLine(to: CGPoint(x: point.x + size / 2, y: point.y - size))
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Org chart

struct VizOrgChartView: View {
    let title: String
    let root: VizTreeNode
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let nodes = TreeLayout.layoutTopDown(root: root, canvas: canvas)
            ZStack {
                // Edges — parent bottom to child top
                Canvas { ctx, _ in
                    for node in nodes where node.parentID != nil {
                        guard let parent = nodes.first(where: { $0.id == node.parentID }) else { continue }
                        var path = Path()
                        path.move(to: CGPoint(x: parent.position.x, y: parent.position.y + 18))
                        let midY = (parent.position.y + node.position.y) / 2
                        path.addLine(to: CGPoint(x: parent.position.x, y: midY))
                        path.addLine(to: CGPoint(x: node.position.x, y: midY))
                        path.addLine(to: CGPoint(x: node.position.x, y: node.position.y - 18))
                        ctx.stroke(path, with: .color(.gray), lineWidth: 1.5)
                    }
                }
                ForEach(nodes) { node in
                    orgBox(node)
                        .position(node.position)
                }
            }
        }
    }

    @ViewBuilder
    private func orgBox(_ node: LaidOutNode) -> some View {
        let color = VizPalette.resolve(hex: node.colorHex, fallbackIndex: node.level)
        VStack(spacing: 2) {
            Text(node.label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
            if let note = node.note {
                Text(note)
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(color)
                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        )
    }
}

// MARK: - Tree (file-tree style)

struct VizTreeView: View {
    let title: String
    let root: VizTreeNode
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let nodes = TreeLayout.layoutLeftRight(root: root, canvas: canvas)
            ZStack {
                Canvas { ctx, _ in
                    for node in nodes where node.parentID != nil {
                        guard let parent = nodes.first(where: { $0.id == node.parentID }) else { continue }
                        var path = Path()
                        path.move(to: CGPoint(x: parent.position.x + 40, y: parent.position.y))
                        let midX = (parent.position.x + node.position.x) / 2
                        path.addLine(to: CGPoint(x: midX, y: parent.position.y))
                        path.addLine(to: CGPoint(x: midX, y: node.position.y))
                        path.addLine(to: CGPoint(x: node.position.x - 40, y: node.position.y))
                        ctx.stroke(path, with: .color(.gray.opacity(0.6)), lineWidth: 1.2)
                    }
                }
                ForEach(nodes) { node in
                    treeLabel(node).position(node.position)
                }
            }
        }
    }

    @ViewBuilder
    private func treeLabel(_ node: LaidOutNode) -> some View {
        HStack(spacing: 4) {
            Image(systemName: node.childIDs.isEmpty ? "doc.text" : "folder.fill")
                .font(.system(size: 10))
                .foregroundColor(node.childIDs.isEmpty ? .gray : VizPalette.color(at: 0))
            Text(node.label)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(.black)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.08))
        )
    }
}

// MARK: - Timeline

struct VizTimelineView: View {
    let title: String
    let events: [VizTimelineEvent]
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let sorted = events.sorted { $0.date < $1.date }
            let step = sorted.count > 1
                ? (canvas.width - 80) / CGFloat(max(1, sorted.count - 1))
                : 0
            ZStack {
                // Axis
                Canvas { ctx, _ in
                    let y = canvas.height / 2
                    var path = Path()
                    path.move(to: CGPoint(x: 40, y: y))
                    path.addLine(to: CGPoint(x: canvas.width - 40, y: y))
                    ctx.stroke(path, with: .color(.gray), lineWidth: 2)
                }
                // Events
                ForEach(Array(sorted.enumerated()), id: \.offset) { idx, event in
                    let x = 40 + CGFloat(idx) * step
                    let y = canvas.height / 2
                    let above = idx % 2 == 0
                    VStack(spacing: 4) {
                        if above {
                            eventCard(event, index: idx)
                            Rectangle().fill(Color.gray).frame(width: 1, height: 12)
                            dot(index: idx)
                        } else {
                            dot(index: idx)
                            Rectangle().fill(Color.gray).frame(width: 1, height: 12)
                            eventCard(event, index: idx)
                        }
                    }
                    .position(x: x, y: y)
                }
            }
        }
    }

    private func dot(index: Int) -> some View {
        Circle()
            .fill(VizPalette.color(at: index))
            .frame(width: 10, height: 10)
    }

    @ViewBuilder
    private func eventCard(_ event: VizTimelineEvent, index: Int) -> some View {
        let color = VizPalette.resolve(hex: event.colorHex, fallbackIndex: index)
        VStack(alignment: .leading, spacing: 2) {
            Text(event.title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)
            Text(event.date)
                .font(.system(size: 9))
                .foregroundColor(.white.opacity(0.8))
            if let desc = event.description, !desc.isEmpty {
                Text(desc)
                    .font(.system(size: 9))
                    .foregroundColor(.white.opacity(0.85))
                    .lineLimit(2)
            }
        }
        .padding(6)
        .frame(maxWidth: 140)
        .background(
            RoundedRectangle(cornerRadius: 5).fill(color)
        )
    }
}

// MARK: - Venn

struct VizVennView: View {
    let title: String
    let data: VizVennData
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            ZStack {
                let sets = Array(data.sets.prefix(3))
                let centre = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                let radius = min(canvas.width, canvas.height) / 3.2
                let offset = radius * 0.55
                let positions = vennCenters(count: sets.count, centre: centre, offset: offset)
                // Draw circles
                Canvas { ctx, _ in
                    for (i, centre) in positions.enumerated() {
                        let rect = CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)
                        ctx.fill(Path(ellipseIn: rect), with: .color(VizPalette.color(at: i).opacity(0.35)))
                        ctx.stroke(Path(ellipseIn: rect), with: .color(VizPalette.color(at: i)), lineWidth: 2)
                    }
                }
                // Labels
                ForEach(Array(sets.enumerated()), id: \.offset) { i, region in
                    let pos = positions[i]
                    VStack(spacing: 2) {
                        Text(region.label)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(.black)
                        Text(region.items.prefix(4).joined(separator: ", "))
                            .font(.system(size: 9))
                            .foregroundColor(.black.opacity(0.7))
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                    }
                    .frame(maxWidth: 140)
                    .position(x: pos.x, y: pos.y - radius * 0.6)
                }
                // Intersection label
                if let intersection = data.intersection, !intersection.isEmpty {
                    Text(intersection.prefix(3).joined(separator: ", "))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.black)
                        .padding(4)
                        .background(Color.white.opacity(0.8))
                        .cornerRadius(4)
                        .position(x: centre.x, y: centre.y)
                }
            }
        }
    }

    private func vennCenters(count: Int, centre: CGPoint, offset: CGFloat) -> [CGPoint] {
        switch count {
        case 1: return [centre]
        case 2:
            return [
                CGPoint(x: centre.x - offset, y: centre.y),
                CGPoint(x: centre.x + offset, y: centre.y)
            ]
        default:
            // 3 circles arranged in a triangle so all three pairs and the
            // central triple intersection exist.
            let h = offset * 0.87
            return [
                CGPoint(x: centre.x - offset, y: centre.y + h),
                CGPoint(x: centre.x + offset, y: centre.y + h),
                CGPoint(x: centre.x, y: centre.y - h)
            ]
        }
    }
}

// MARK: - Sankey

struct VizSankeyView: View {
    let title: String
    let graph: VizGraphData
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let layout = SankeyLayout.layout(graph: graph, canvas: canvas)
            ZStack {
                // Edges (flows)
                Canvas { ctx, _ in
                    for edge in layout.edges {
                        guard let from = layout.nodeFrames[edge.from],
                              let to = layout.nodeFrames[edge.to] else { continue }
                        let start = CGPoint(x: from.maxX, y: from.midY)
                        let end = CGPoint(x: to.minX, y: to.midY)
                        var path = Path()
                        path.move(to: start)
                        let c1 = CGPoint(x: (start.x + end.x) / 2, y: start.y)
                        let c2 = CGPoint(x: (start.x + end.x) / 2, y: end.y)
                        path.addCurve(to: end, control1: c1, control2: c2)
                        let thickness = CGFloat(max(2, (edge.weight ?? 1) * 2))
                        ctx.stroke(path, with: .color(.gray.opacity(0.35)), lineWidth: thickness)
                    }
                }
                // Nodes
                ForEach(graph.nodes) { node in
                    if let frame = layout.nodeFrames[node.id] {
                        let colorIdx = abs(node.category?.hashValue ?? node.id.hashValue) % VizPalette.colors.count
                        let color = VizPalette.resolve(hex: node.colorHex, fallbackIndex: colorIdx)
                        Text(node.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(6)
                            .frame(width: frame.width, height: frame.height)
                            .background(RoundedRectangle(cornerRadius: 4).fill(color))
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
        }
    }
}

// MARK: - Network (force-directed)

struct VizNetworkView: View {
    let title: String
    let graph: VizGraphData
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let laid = ForceDirectedLayout.layout(graph: graph, canvas: canvas)
            ZStack {
                Canvas { ctx, _ in
                    for edge in laid.edges {
                        guard let a = laid.positions[edge.from],
                              let b = laid.positions[edge.to] else { continue }
                        var path = Path()
                        path.move(to: a)
                        path.addLine(to: b)
                        ctx.stroke(path, with: .color(.gray.opacity(0.4)), lineWidth: 1)
                    }
                }
                ForEach(graph.nodes) { node in
                    if let pos = laid.positions[node.id] {
                        let colorIdx = abs(node.category?.hashValue ?? node.id.hashValue) % VizPalette.colors.count
                        let color = VizPalette.resolve(hex: node.colorHex, fallbackIndex: colorIdx)
                        Text(node.label)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(color))
                            .position(pos)
                    }
                }
            }
        }
    }
}

// MARK: - Gantt

struct VizGanttView: View {
    let title: String
    let data: VizGanttData
    let canvas: CGSize

    var body: some View {
        VizDiagramCard(title: title, size: canvas) {
            let (timeline, barFrames) = buildLayout()
            ZStack {
                // Time axis
                Canvas { ctx, _ in
                    let y = canvas.height - 30
                    var path = Path()
                    path.move(to: CGPoint(x: 140, y: y))
                    path.addLine(to: CGPoint(x: canvas.width - 20, y: y))
                    ctx.stroke(path, with: .color(.gray), lineWidth: 1)
                }
                // Axis labels (start / end)
                HStack {
                    Text(timeline.start)
                        .font(.system(size: 9))
                        .foregroundColor(.gray)
                    Spacer()
                    Text(timeline.end)
                        .font(.system(size: 9))
                        .foregroundColor(.gray)
                }
                .frame(width: canvas.width - 160)
                .position(x: 140 + (canvas.width - 160) / 2, y: canvas.height - 15)

                // Task rows
                ForEach(Array(data.tasks.enumerated()), id: \.offset) { idx, task in
                    if let frame = barFrames[task.name] {
                        HStack {
                            Text(task.name)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.black)
                                .lineLimit(1)
                                .frame(width: 120, alignment: .trailing)
                            Spacer()
                        }
                        .position(x: 70, y: frame.midY)

                        RoundedRectangle(cornerRadius: 4)
                            .fill(VizPalette.resolve(hex: task.colorHex, fallbackIndex: idx))
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
            }
        }
    }

    private struct Timeline {
        let start: String
        let end: String
        let range: TimeInterval
        let startDate: Date
    }

    private func buildLayout() -> (Timeline, [String: CGRect]) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        let dates = data.tasks.compactMap { task -> (Date, Date, String)? in
            guard let s = formatter.date(from: task.start), let e = formatter.date(from: task.end) else { return nil }
            return (s, e, task.name)
        }
        guard let minDate = dates.map({ $0.0 }).min(),
              let maxDate = dates.map({ $0.1 }).max(),
              maxDate > minDate else {
            return (Timeline(start: "", end: "", range: 1, startDate: Date()), [:])
        }
        let range = maxDate.timeIntervalSince(minDate)
        let barAreaX: CGFloat = 140
        let barAreaWidth = canvas.width - 160
        let rowHeight: CGFloat = 24
        let topPadding: CGFloat = 20

        var frames: [String: CGRect] = [:]
        for (i, entry) in dates.enumerated() {
            let startOffset = entry.0.timeIntervalSince(minDate) / range
            let duration = entry.1.timeIntervalSince(entry.0) / range
            let x = barAreaX + CGFloat(startOffset) * barAreaWidth
            let w = max(4, CGFloat(duration) * barAreaWidth)
            let y = topPadding + CGFloat(i) * rowHeight
            frames[entry.2] = CGRect(x: x, y: y, width: w, height: rowHeight * 0.7)
        }
        return (
            Timeline(
                start: formatter.string(from: minDate),
                end: formatter.string(from: maxDate),
                range: range,
                startDate: minDate
            ),
            frames
        )
    }
}
