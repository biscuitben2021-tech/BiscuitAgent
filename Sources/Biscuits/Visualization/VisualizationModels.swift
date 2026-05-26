import Foundation
import CoreGraphics

// MARK: - Chart Data Models (for Swift Charts backends)

/// A single (x, y) point. `x` is a string so the caller can pass categorical
/// axes ("North", "South") or numeric labels ("2020") without us guessing.
struct VizChartPoint: Codable, Equatable {
    let x: String
    let y: Double
    /// Optional label painted on top of the point (bubble / scatter only).
    let label: String?

    init(x: String, y: Double, label: String? = nil) {
        self.x = x
        self.y = y
        self.label = label
    }
}

struct VizChartSeries: Codable, Equatable, Identifiable {
    var id: String { name }
    let name: String
    let points: [VizChartPoint]
    /// Optional hex color for the series. When omitted, the renderer picks
    /// one from a stable palette.
    let colorHex: String?

    init(name: String, points: [VizChartPoint], colorHex: String? = nil) {
        self.name = name
        self.points = points
        self.colorHex = colorHex
    }
}

struct VizChartData: Codable, Equatable {
    let title: String
    let xLabel: String?
    let yLabel: String?
    let series: [VizChartSeries]
    /// Optional rendering hint — e.g. "stacked" for bar/area charts. Meaning
    /// is per-renderer; unknown values are ignored.
    let style: String?

    init(title: String = "", xLabel: String? = nil, yLabel: String? = nil, series: [VizChartSeries] = [], style: String? = nil) {
        self.title = title
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.series = series
        self.style = style
    }

    /// Flatten all points across series. Convenience for single-series
    /// charts (pie, donut, histogram).
    var flatPoints: [VizChartPoint] {
        series.flatMap { $0.points }
    }
}

// MARK: - Scatter / Bubble

struct VizScatterPoint: Codable, Equatable {
    let x: Double
    let y: Double
    /// Optional size (bubble only). Ignored by scatter.
    let size: Double?
    /// Optional category grouping. Points with the same category render in
    /// the same color.
    let category: String?
    let label: String?

    init(x: Double, y: Double, size: Double? = nil, category: String? = nil, label: String? = nil) {
        self.x = x
        self.y = y
        self.size = size
        self.category = category
        self.label = label
    }
}

struct VizScatterData: Codable, Equatable {
    let title: String
    let xLabel: String?
    let yLabel: String?
    let points: [VizScatterPoint]
}

// MARK: - Histogram

struct VizHistogramData: Codable, Equatable {
    let title: String
    let xLabel: String?
    let yLabel: String?
    let values: [Double]
    /// Number of bins. Defaults to 10 in the renderer when omitted.
    let bins: Int?
}

// MARK: - Heatmap

struct VizHeatmapCell: Codable, Equatable {
    let row: String
    let column: String
    let value: Double
}

struct VizHeatmapData: Codable, Equatable {
    let title: String
    let xLabel: String?
    let yLabel: String?
    let cells: [VizHeatmapCell]
    /// Optional min/max for consistent color mapping. When omitted the
    /// renderer derives them from the cells.
    let minValue: Double?
    let maxValue: Double?
}

// MARK: - Mind map / tree / org chart / flowchart / network (Diagrams)

/// Recursive tree node used by mind maps, org charts, and the generic tree
/// view. `id` is auto-assigned during layout; callers don't provide it.
struct VizTreeNode: Codable, Equatable {
    let label: String
    let children: [VizTreeNode]?
    /// Optional annotation shown under the label (small grey text).
    let note: String?
    /// Optional hex color override for this node.
    let colorHex: String?

    init(label: String, children: [VizTreeNode]? = nil, note: String? = nil, colorHex: String? = nil) {
        self.label = label
        self.children = children
        self.note = note
        self.colorHex = colorHex
    }

    /// Total node count in the subtree rooted here (including self). Used
    /// by layout algorithms to pre-size their layout buffers.
    /// BUG FIX: explicit iterative walk so an agent-supplied 10,000-deep
    /// tree cannot blow the stack here even before the layout routine has
    /// a chance to apply its own caps.
    var nodeCount: Int {
        var count = 0
        var stack: [VizTreeNode] = [self]
        // 1,000,000 is high enough to never matter for legitimate inputs but
        // low enough to keep this O(n) traversal from running unbounded.
        let hardCap = 1_000_000
        while let n = stack.popLast() {
            count += 1
            if count >= hardCap { break }
            if let kids = n.children { stack.append(contentsOf: kids) }
        }
        return count
    }
}

/// Generic directed graph node for flowchart / network / sankey diagrams.
struct VizGraphNode: Codable, Equatable, Identifiable {
    let id: String
    let label: String
    /// Optional category — nodes sharing a category render in the same color.
    let category: String?
    /// Optional hex color override. Takes precedence over category.
    let colorHex: String?

    init(id: String, label: String, category: String? = nil, colorHex: String? = nil) {
        self.id = id
        self.label = label
        self.category = category
        self.colorHex = colorHex
    }
}

struct VizGraphEdge: Codable, Equatable {
    let from: String
    let to: String
    /// Optional edge label rendered at the midpoint.
    let label: String?
    /// Optional flow weight (sankey only) or edge thickness hint.
    let weight: Double?

    init(from: String, to: String, label: String? = nil, weight: Double? = nil) {
        self.from = from
        self.to = to
        self.label = label
        self.weight = weight
    }
}

struct VizGraphData: Codable, Equatable {
    let title: String
    let nodes: [VizGraphNode]
    let edges: [VizGraphEdge]
}

// MARK: - Timeline

struct VizTimelineEvent: Codable, Equatable, Identifiable {
    var id: String { "\(date)-\(title)" }
    /// Date as ISO string so callers don't have to know Swift `Date` encoding.
    let date: String
    let title: String
    let description: String?
    let colorHex: String?
}

struct VizTimelineData: Codable, Equatable {
    let title: String
    let events: [VizTimelineEvent]
}

// MARK: - Venn

struct VizVennRegion: Codable, Equatable {
    /// Label of the set.
    let label: String
    /// Items unique to this set (rendered in the non-overlapping part).
    let items: [String]
}

struct VizVennData: Codable, Equatable {
    let title: String
    /// 2- or 3-element array of sets. More than 3 is clamped to 3.
    let sets: [VizVennRegion]
    /// Items that appear in ALL sets. Rendered in the centre intersection.
    let intersection: [String]?
}

// MARK: - Gantt

struct VizGanttTask: Codable, Equatable, Identifiable {
    var id: String { name }
    let name: String
    /// ISO date string — start.
    let start: String
    /// ISO date string — end.
    let end: String
    /// Optional task IDs this task depends on.
    let dependencies: [String]?
    let colorHex: String?
}

struct VizGanttData: Codable, Equatable {
    let title: String
    let tasks: [VizGanttTask]
}

// MARK: - Auto dispatch

/// Output of the `viz_auto` meta tool. Picks the best chart type for a set
/// of loose key→value pairs based on a simple heuristic.
enum VizAutoChoice: String, Codable {
    case bar, line, pie, scatter, histogram, timeline, tree
}

// MARK: - Shared result

/// Everything every viz tool needs to return to the agent: the VM path the
/// PNG was saved under, a caption, and the tool call ID. Keeps the
/// VisualizationTool execute function DRY.
struct VizRenderResult {
    let vmPath: String
    let caption: String
    let widthPx: Int
    let heightPx: Int
}
