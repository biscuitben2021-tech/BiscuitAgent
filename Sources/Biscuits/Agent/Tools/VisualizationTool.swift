import Foundation
import SwiftUI

/// Provider for the `visualizations` MCP surface — 9 charts + 9 diagrams + 1
/// meta dispatcher = 19 `viz_*` tools. Every tool:
///
///  1. Takes a single `data` string argument containing a JSON-encoded payload.
///     (We route through a string because `ToolValue` only carries scalars, so
///     nested series/points get dropped by the existing parseAnthropic path.)
///  2. Decodes that payload into the appropriate model from
///     `VisualizationModels.swift`.
///  3. Constructs the matching SwiftUI view (Swift Charts for data, Canvas for
///     diagrams) and passes it through `VisualizationRenderer` to get PNG bytes.
///  4. Persists the PNG via `WorkspaceOrganizer.save(kind: .chart, …)` — the
///     organizer handles directory creation, the shared-dir fast path, and
///     firing the auto-export hook.
///  5. Returns a `ToolResultPayload` whose `content` is a single-line
///     `/root/Workspace/Charts/…` path plus size hint. `RichToolResultView`
///     (FEATURE 5) picks that path up and renders an inline thumbnail.
///
/// Why one file for the whole surface: all 19 tools share the same schema
/// shape, the same decode/render/save pipeline, and the same error handling.
/// Splitting them would just duplicate boilerplate.
@MainActor
final class VisualizationTool: VMAppToolProvider {
    private let organizer: WorkspaceOrganizer

    /// Default canvas the agent gets when it doesn't specify one. 2x scale
    /// means the final PNG is 1920×1280 — retina-quality without being
    /// wasteful for a chat-inline card.
    private let defaultChartSize = CGSize(width: 960, height: 640)
    private let defaultDiagramSize = CGSize(width: 1100, height: 700)

    init(organizer: WorkspaceOrganizer) {
        self.organizer = organizer
    }

    // MARK: - VMAppToolProvider

    var appID: String { "visualizations" }

    var providedToolNames: [String] {
        Self.chartTools + Self.diagramTools + ["viz_auto"]
    }

    private static let chartTools: [String] = [
        "viz_bar_chart", "viz_line_chart", "viz_area_chart",
        "viz_pie_chart", "viz_donut_chart",
        "viz_scatter_plot", "viz_bubble_chart",
        "viz_histogram", "viz_heatmap"
    ]

    private static let diagramTools: [String] = [
        "viz_mindmap", "viz_flowchart", "viz_orgchart",
        "viz_tree", "viz_timeline", "viz_venn",
        "viz_sankey", "viz_network", "viz_gantt"
    ]

    func isReadOnly(_ toolName: String) -> Bool {
        // These tools don't read or modify user data — they produce a new
        // visualization file in the sandboxed workspace. Mark them read-only
        // so the permission matrix defaults to .auto (same tier as
        // `image_generate` et al).
        providedToolNames.contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "viz_bar_chart":    return "Rendering bar chart"
        case "viz_line_chart":   return "Rendering line chart"
        case "viz_area_chart":   return "Rendering area chart"
        case "viz_pie_chart":    return "Rendering pie chart"
        case "viz_donut_chart":  return "Rendering donut chart"
        case "viz_scatter_plot": return "Rendering scatter plot"
        case "viz_bubble_chart": return "Rendering bubble chart"
        case "viz_histogram":    return "Rendering histogram"
        case "viz_heatmap":      return "Rendering heatmap"
        case "viz_mindmap":      return "Rendering mind map"
        case "viz_flowchart":    return "Rendering flowchart"
        case "viz_orgchart":     return "Rendering org chart"
        case "viz_tree":         return "Rendering tree diagram"
        case "viz_timeline":     return "Rendering timeline"
        case "viz_venn":         return "Rendering Venn diagram"
        case "viz_sankey":       return "Rendering Sankey diagram"
        case "viz_network":      return "Rendering network graph"
        case "viz_gantt":        return "Rendering Gantt chart"
        case "viz_auto":         return "Rendering visualization (auto)"
        default:                 return call.name
        }
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        var defs: [[String: Any]] = []

        // Charts
        defs.append(MCPToolHelper.tool(
            name: "viz_bar_chart",
            description: """
            Render a bar chart to PNG. Supports single, grouped, and stacked \
            bars. The result is saved to the workspace and the path is \
            returned. Use for categorical comparisons (e.g. sales by region, \
            feature usage counts).
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Sales","xLabel":"Region","yLabel":"Revenue","series":[{"name":"Q1","points":[{"x":"North","y":1200},{"x":"South","y":950}]}],"style":"grouped"}
            `style` may be "grouped" (default) or "stacked".
            """,
            schema: Self.dataSchema(exampleHint: "VizChartData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_line_chart",
            description: """
            Render a line chart to PNG. Supports multiple series. Use for \
            trends over an ordered axis (time series, progression).
            PAYLOAD (JSON-encoded in `data`):
            {"title":"MRR","xLabel":"Month","yLabel":"USD","series":[{"name":"2025","points":[{"x":"Jan","y":1000},{"x":"Feb","y":1200}]}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizChartData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_area_chart",
            description: """
            Render an area chart to PNG. Good for showing cumulative \
            contribution or part-of-whole across an ordered axis.
            PAYLOAD (JSON-encoded in `data`): same shape as viz_line_chart.
            """,
            schema: Self.dataSchema(exampleHint: "VizChartData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_pie_chart",
            description: """
            Render a pie chart to PNG. Use for part-of-whole of a single \
            series (e.g. market share). Pass a single series; labels come \
            from point `x` values.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Market Share","series":[{"name":"share","points":[{"x":"iOS","y":60},{"x":"Android","y":35},{"x":"Other","y":5}]}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizChartData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_donut_chart",
            description: """
            Render a donut chart (pie with a hollow center). Same payload as \
            viz_pie_chart — use when you want to annotate a total in the \
            middle or just prefer donut aesthetics.
            PAYLOAD (JSON-encoded in `data`): same shape as viz_pie_chart.
            """,
            schema: Self.dataSchema(exampleHint: "VizChartData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_scatter_plot",
            description: """
            Render a scatter plot to PNG. Shows relationships between two \
            numeric dimensions. Points can be grouped by `category` which \
            color-codes them.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Height vs Weight","xLabel":"Height (cm)","yLabel":"Weight (kg)","points":[{"x":170,"y":65,"category":"A"},{"x":180,"y":80,"category":"B"}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizScatterData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_bubble_chart",
            description: """
            Render a bubble chart to PNG. Scatter plot with an extra `size` \
            dimension — useful for showing three quantitative variables at \
            once.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Countries by GDP","xLabel":"Pop (M)","yLabel":"GDP/capita","points":[{"x":300,"y":65000,"size":21000,"category":"NA"}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizScatterData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_histogram",
            description: """
            Render a histogram from a flat list of numeric values. The tool \
            handles the binning — caller just provides raw values.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Response Times","xLabel":"ms","values":[23,45,67,12,34,56,78,90,23,45],"bins":10}
            """,
            schema: Self.dataSchema(exampleHint: "VizHistogramData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_heatmap",
            description: """
            Render a 2D heatmap to PNG. Each cell has a row, column, and \
            value. Color gradient runs pale yellow → deep red by intensity.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Daily Activity","xLabel":"Hour","yLabel":"Day","cells":[{"row":"Mon","column":"09","value":5}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizHeatmapData"),
            format: format
        ))

        // Diagrams
        defs.append(MCPToolHelper.tool(
            name: "viz_mindmap",
            description: """
            Render a radial mind map to PNG with a central root and concentric \
            rings of descendants. Great for brainstorming layouts and \
            knowledge maps.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Roadmap","root":{"label":"2026","children":[{"label":"Q1","children":[{"label":"Auth"},{"label":"Billing"}]},{"label":"Q2"}]}}
            """,
            schema: Self.dataSchema(exampleHint: "{title, root: VizTreeNode}"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_flowchart",
            description: """
            Render a left-to-right flowchart of boxes and arrows from a \
            directed graph. Each node is a step; edges are transitions. Good \
            for process / state-machine diagrams.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Checkout","nodes":[{"id":"a","label":"Cart"},{"id":"b","label":"Pay"},{"id":"c","label":"Done"}],"edges":[{"from":"a","to":"b"},{"from":"b","to":"c"}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizGraphData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_orgchart",
            description: """
            Render a top-down hierarchy (Reingold-Tilford layout). Classic org \
            chart — boxes for each node, straight lines between parent and \
            child. Use for organization structures, taxonomy trees.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Company","root":{"label":"CEO","children":[{"label":"CTO","children":[{"label":"VP Eng"}]},{"label":"CFO"}]}}
            """,
            schema: Self.dataSchema(exampleHint: "{title, root: VizTreeNode}"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_tree",
            description: """
            Render a left-to-right nested tree — like a file explorer \
            sidebar. Uses icons for folder vs leaf nodes. Use for \
            hierarchical lists where depth matters more than width.
            PAYLOAD (JSON-encoded in `data`): same shape as viz_mindmap/viz_orgchart.
            """,
            schema: Self.dataSchema(exampleHint: "{title, root: VizTreeNode}"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_timeline",
            description: """
            Render a horizontal timeline with event markers alternating above \
            and below the line. Use for project milestones, historical events.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Releases","events":[{"date":"2025-01-15","title":"v1.0","description":"Launch"},{"date":"2025-06-01","title":"v1.5"}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizTimelineData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_venn",
            description: """
            Render 2 or 3 overlapping circles with labels. Items listed under \
            each set appear in the non-overlapping region; items in the \
            `intersection` array go in the center.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Skills","sets":[{"label":"Frontend","items":["React"]},{"label":"Backend","items":["Go"]}],"intersection":["TypeScript"]}
            """,
            schema: Self.dataSchema(exampleHint: "VizVennData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_sankey",
            description: """
            Render a Sankey flow diagram. Nodes are grouped into left-to-right \
            stages by longest path; edge thickness is proportional to weight. \
            Use for showing how quantities flow between categories.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Budget","nodes":[{"id":"rev","label":"Revenue"},{"id":"ops","label":"Ops"},{"id":"rnd","label":"R&D"}],"edges":[{"from":"rev","to":"ops","weight":400},{"from":"rev","to":"rnd","weight":300}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizGraphData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_network",
            description: """
            Render a force-directed network graph. Good for knowledge graphs, \
            relationship maps, and any graph where position isn't hierarchical. \
            Uses Fruchterman-Reingold layout (50 iterations).
            PAYLOAD (JSON-encoded in `data`): same shape as viz_flowchart/viz_sankey.
            """,
            schema: Self.dataSchema(exampleHint: "VizGraphData"),
            format: format
        ))
        defs.append(MCPToolHelper.tool(
            name: "viz_gantt",
            description: """
            Render a Gantt chart from dated tasks. Each task has a name, \
            start date, end date, and optional dependencies.
            PAYLOAD (JSON-encoded in `data`):
            {"title":"Sprint","tasks":[{"name":"Design","start":"2026-04-01","end":"2026-04-08"},{"name":"Build","start":"2026-04-08","end":"2026-04-22","dependencies":["Design"]}]}
            """,
            schema: Self.dataSchema(exampleHint: "VizGanttData"),
            format: format
        ))

        // Meta
        defs.append(MCPToolHelper.tool(
            name: "viz_auto",
            description: """
            Auto-dispatch visualization. Takes a JSON payload and an optional \
            `type` hint, picks the most appropriate renderer, and produces a \
            PNG. If `type` is omitted, the tool inspects the payload and \
            chooses among bar / line / pie / scatter / histogram / tree / \
            timeline / graph. Use this when you have data but don't know which \
            chart best fits — saves the LLM from having to decide.
            PAYLOAD (JSON-encoded in `data`): any of the shapes listed in the \
            other viz_* tools. Optional top-level `type` key forces a specific \
            renderer.
            """,
            schema: Self.dataSchema(exampleHint: "any viz payload + optional `type` field"),
            format: format
        ))

        return defs
    }

    /// Every viz tool shares the same single-parameter schema: a `data`
    /// string containing a JSON-encoded payload. See the class header for why
    /// we don't expose the nested shape directly in the schema.
    private static func dataSchema(exampleHint: String) -> [String: Any] {
        MCPToolHelper.schema(
            properties: [
                "data": [
                    "type": "string",
                    "description": "JSON-encoded payload matching the \(exampleHint) shape documented in the tool description."
                ]
            ],
            required: ["data"]
        )
    }

    // MARK: - Execution

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        guard let raw = call.arguments["data"]?.stringValue,
              let payload = raw.data(using: .utf8) else {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Missing or invalid 'data' argument — expected a JSON-encoded string.",
                isError: true
            )
        }

        do {
            switch call.name {
            // Charts
            case "viz_bar_chart":    return try await renderChart(.bar, payload: payload, callID: call.id)
            case "viz_line_chart":   return try await renderChart(.line, payload: payload, callID: call.id)
            case "viz_area_chart":   return try await renderChart(.area, payload: payload, callID: call.id)
            case "viz_pie_chart":    return try await renderChart(.pie, payload: payload, callID: call.id)
            case "viz_donut_chart":  return try await renderChart(.donut, payload: payload, callID: call.id)
            case "viz_scatter_plot": return try await renderScatter(isBubble: false, payload: payload, callID: call.id)
            case "viz_bubble_chart": return try await renderScatter(isBubble: true, payload: payload, callID: call.id)
            case "viz_histogram":    return try await renderHistogram(payload: payload, callID: call.id)
            case "viz_heatmap":      return try await renderHeatmap(payload: payload, callID: call.id)

            // Diagrams
            case "viz_mindmap":      return try await renderTreeDiagram(.mindmap, payload: payload, callID: call.id)
            case "viz_orgchart":     return try await renderTreeDiagram(.org, payload: payload, callID: call.id)
            case "viz_tree":         return try await renderTreeDiagram(.fileTree, payload: payload, callID: call.id)
            case "viz_flowchart":    return try await renderGraphDiagram(.flowchart, payload: payload, callID: call.id)
            case "viz_sankey":       return try await renderGraphDiagram(.sankey, payload: payload, callID: call.id)
            case "viz_network":      return try await renderGraphDiagram(.network, payload: payload, callID: call.id)
            case "viz_timeline":     return try await renderTimeline(payload: payload, callID: call.id)
            case "viz_venn":         return try await renderVenn(payload: payload, callID: call.id)
            case "viz_gantt":        return try await renderGantt(payload: payload, callID: call.id)

            // Meta
            case "viz_auto":         return try await renderAuto(payload: payload, raw: raw, callID: call.id)

            default:
                return ToolResultPayload(
                    toolCallID: call.id,
                    content: "Unknown visualization tool: \(call.name)",
                    isError: true
                )
            }
        } catch let DecodingError.dataCorrupted(ctx) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Invalid JSON payload: \(ctx.debugDescription)",
                isError: true
            )
        } catch let DecodingError.keyNotFound(key, ctx) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Missing required field '\(key.stringValue)' in payload. Context: \(ctx.debugDescription)",
                isError: true
            )
        } catch let DecodingError.typeMismatch(_, ctx) {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Type mismatch in payload: \(ctx.debugDescription) at \(ctx.codingPath.map(\.stringValue).joined(separator: "."))",
                isError: true
            )
        } catch {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "Visualization failed: \(error.localizedDescription)",
                isError: true
            )
        }
    }

    // MARK: - Chart renderers

    private enum ChartKind { case bar, line, area, pie, donut }

    private func renderChart(_ kind: ChartKind, payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizChartData.self, from: payload)
        let size = defaultChartSize
        let png: VisualizationRenderer.RenderedPNG?
        switch kind {
        case .bar:
            png = VisualizationRenderer.render(VizBarChartView(data: data), size: size)
        case .line:
            png = VisualizationRenderer.render(VizLineChartView(data: data), size: size)
        case .area:
            png = VisualizationRenderer.render(VizAreaChartView(data: data), size: size)
        case .pie:
            // SectorMark (used by VizPieChartView) needs macOS 14. On older systems
            // fall back to a bar chart so the tool still produces something useful.
            if #available(macOS 14, *) {
                png = VisualizationRenderer.render(VizPieChartView(data: data, isDonut: false), size: size)
            } else {
                png = VisualizationRenderer.render(VizBarChartView(data: data), size: size)
            }
        case .donut:
            if #available(macOS 14, *) {
                png = VisualizationRenderer.render(VizPieChartView(data: data, isDonut: true), size: size)
            } else {
                png = VisualizationRenderer.render(VizBarChartView(data: data), size: size)
            }
        }
        guard let png else { return renderFailure(callID: callID) }
        let slug = filenameSlug(for: data.title, fallback: label(for: kind))
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    private func renderScatter(isBubble: Bool, payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizScatterData.self, from: payload)
        let size = defaultChartSize
        let png = isBubble
            ? VisualizationRenderer.render(VizBubbleChartView(data: data), size: size)
            : VisualizationRenderer.render(VizScatterChartView(data: data), size: size)
        guard let png else { return renderFailure(callID: callID) }
        let slug = filenameSlug(for: data.title, fallback: isBubble ? "bubble" : "scatter")
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    private func renderHistogram(payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizHistogramData.self, from: payload)
        guard let png = VisualizationRenderer.render(VizHistogramView(data: data), size: defaultChartSize) else {
            return renderFailure(callID: callID)
        }
        let slug = filenameSlug(for: data.title, fallback: "histogram")
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    private func renderHeatmap(payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizHeatmapData.self, from: payload)
        guard let png = VisualizationRenderer.render(VizHeatmapView(data: data), size: defaultChartSize) else {
            return renderFailure(callID: callID)
        }
        let slug = filenameSlug(for: data.title, fallback: "heatmap")
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    // MARK: - Tree diagram renderers

    private enum TreeDiagramKind { case mindmap, org, fileTree }

    /// Wrapper payload for tree-style diagrams — a title and the root node.
    /// Matches the example in the tool descriptions.
    private struct TreePayload: Codable {
        let title: String?
        let root: VizTreeNode
    }

    private func renderTreeDiagram(_ kind: TreeDiagramKind, payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(TreePayload.self, from: payload)
        let title = data.title ?? ""
        let size = defaultDiagramSize
        let png: VisualizationRenderer.RenderedPNG?
        switch kind {
        case .mindmap:
            png = VisualizationRenderer.render(
                VizMindMapView(title: title, root: data.root, canvas: size),
                size: size
            )
        case .org:
            png = VisualizationRenderer.render(
                VizOrgChartView(title: title, root: data.root, canvas: size),
                size: size
            )
        case .fileTree:
            png = VisualizationRenderer.render(
                VizTreeView(title: title, root: data.root, canvas: size),
                size: size
            )
        }
        guard let png else { return renderFailure(callID: callID) }
        let fallback: String
        switch kind {
        case .mindmap: fallback = "mindmap"
        case .org: fallback = "orgchart"
        case .fileTree: fallback = "tree"
        }
        let slug = filenameSlug(for: title, fallback: fallback)
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    // MARK: - Graph diagram renderers

    private enum GraphDiagramKind { case flowchart, sankey, network }

    private func renderGraphDiagram(_ kind: GraphDiagramKind, payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizGraphData.self, from: payload)
        let size = defaultDiagramSize
        let png: VisualizationRenderer.RenderedPNG?
        switch kind {
        case .flowchart:
            png = VisualizationRenderer.render(
                VizFlowchartView(title: data.title, graph: data, canvas: size),
                size: size
            )
        case .sankey:
            png = VisualizationRenderer.render(
                VizSankeyView(title: data.title, graph: data, canvas: size),
                size: size
            )
        case .network:
            png = VisualizationRenderer.render(
                VizNetworkView(title: data.title, graph: data, canvas: size),
                size: size
            )
        }
        guard let png else { return renderFailure(callID: callID) }
        let fallback: String
        switch kind {
        case .flowchart: fallback = "flowchart"
        case .sankey: fallback = "sankey"
        case .network: fallback = "network"
        }
        let slug = filenameSlug(for: data.title, fallback: fallback)
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    // MARK: - Timeline / Venn / Gantt

    private func renderTimeline(payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizTimelineData.self, from: payload)
        guard let png = VisualizationRenderer.render(
            VizTimelineView(title: data.title, events: data.events, canvas: defaultDiagramSize),
            size: defaultDiagramSize
        ) else { return renderFailure(callID: callID) }
        let slug = filenameSlug(for: data.title, fallback: "timeline")
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    private func renderVenn(payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizVennData.self, from: payload)
        guard let png = VisualizationRenderer.render(
            VizVennView(title: data.title, data: data, canvas: defaultDiagramSize),
            size: defaultDiagramSize
        ) else { return renderFailure(callID: callID) }
        let slug = filenameSlug(for: data.title, fallback: "venn")
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    private func renderGantt(payload: Data, callID: String) async throws -> ToolResultPayload {
        let data = try JSONDecoder().decode(VizGanttData.self, from: payload)
        guard let png = VisualizationRenderer.render(
            VizGanttView(title: data.title, data: data, canvas: defaultDiagramSize),
            size: defaultDiagramSize
        ) else { return renderFailure(callID: callID) }
        let slug = filenameSlug(for: data.title, fallback: "gantt")
        return try await saveAndFormat(png: png, slug: slug, callID: callID)
    }

    // MARK: - Auto dispatch

    /// Inspect the payload and pick the most appropriate renderer. Preference
    /// order: explicit `type` hint → chart data (has "series") → graph data
    /// (has "nodes"/"edges") → tree (has "root") → timeline (has "events") →
    /// Venn (has "sets") → Gantt (has "tasks") → histogram (has "values") →
    /// heatmap (has "cells") → error.
    private func renderAuto(payload: Data, raw: String, callID: String) async throws -> ToolResultPayload {
        let json = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]

        // 1. Honor an explicit hint if the agent set one.
        if let hint = (json["type"] as? String)?.lowercased() {
            if let mapped = Self.mapAutoHint(hint) {
                return await dispatchAuto(toolName: mapped, raw: raw, payload: payload, callID: callID)
            }
        }

        // 2. Shape sniffing
        if json["series"] != nil {
            return try await renderChart(.bar, payload: payload, callID: callID)
        }
        if json["nodes"] != nil || json["edges"] != nil {
            return try await renderGraphDiagram(.flowchart, payload: payload, callID: callID)
        }
        if json["root"] != nil {
            return try await renderTreeDiagram(.mindmap, payload: payload, callID: callID)
        }
        if json["events"] != nil {
            return try await renderTimeline(payload: payload, callID: callID)
        }
        if json["sets"] != nil {
            return try await renderVenn(payload: payload, callID: callID)
        }
        if json["tasks"] != nil {
            return try await renderGantt(payload: payload, callID: callID)
        }
        if json["values"] != nil {
            return try await renderHistogram(payload: payload, callID: callID)
        }
        if json["cells"] != nil {
            return try await renderHeatmap(payload: payload, callID: callID)
        }

        return ToolResultPayload(
            toolCallID: callID,
            content: """
            viz_auto could not detect a payload shape. Set a top-level \
            `type` field (one of: bar, line, area, pie, donut, scatter, \
            bubble, histogram, heatmap, mindmap, flowchart, orgchart, tree, \
            timeline, venn, sankey, network, gantt) or call the specific \
            viz_* tool directly.
            """,
            isError: true
        )
    }

    private static func mapAutoHint(_ hint: String) -> String? {
        switch hint {
        case "bar":       return "viz_bar_chart"
        case "line":      return "viz_line_chart"
        case "area":      return "viz_area_chart"
        case "pie":       return "viz_pie_chart"
        case "donut":     return "viz_donut_chart"
        case "scatter":   return "viz_scatter_plot"
        case "bubble":    return "viz_bubble_chart"
        case "histogram": return "viz_histogram"
        case "heatmap":   return "viz_heatmap"
        case "mindmap", "mind_map", "mind-map": return "viz_mindmap"
        case "flowchart", "flow": return "viz_flowchart"
        case "orgchart", "org":   return "viz_orgchart"
        case "tree":      return "viz_tree"
        case "timeline":  return "viz_timeline"
        case "venn":      return "viz_venn"
        case "sankey":    return "viz_sankey"
        case "network":   return "viz_network"
        case "gantt":     return "viz_gantt"
        default:          return nil
        }
    }

    /// Re-invoke execute() with a synthesized call to the resolved tool.
    /// Lets `viz_auto` reuse the existing decode/render pipeline without
    /// duplicating a big switch.
    private func dispatchAuto(toolName: String, raw: String, payload _: Data, callID: String) async -> ToolResultPayload {
        let synthetic = ToolCall(
            id: callID,
            name: toolName,
            arguments: ["data": .string(raw)]
        )
        return await execute(synthetic)
    }

    // MARK: - Save helpers

    private func saveAndFormat(
        png: VisualizationRenderer.RenderedPNG,
        slug: String,
        callID: String
    ) async throws -> ToolResultPayload {
        let timestamp = Int(Date().timeIntervalSince1970)
        let filename = "\(slug)_\(timestamp).png"
        let vmPath: String
        do {
            vmPath = try await organizer.save(
                kind: .chart,
                filename: filename,
                data: png.data
            )
        } catch {
            return ToolResultPayload(
                toolCallID: callID,
                content: "Failed to save visualization: \(error.localizedDescription)",
                isError: true
            )
        }
        // Format: first line is the path (so RichToolResultView can parse
        // it), second line is the size hint for the human reader.
        let content = """
        \(vmPath)
        Visualization saved (\(png.pixelWidth)×\(png.pixelHeight) PNG, \(png.data.count / 1024) KB).
        """
        return ToolResultPayload(toolCallID: callID, content: content)
    }

    private func renderFailure(callID: String) -> ToolResultPayload {
        ToolResultPayload(
            toolCallID: callID,
            content: "VisualizationRenderer returned nil — the SwiftUI view could not be rasterized to PNG.",
            isError: true
        )
    }

    /// Convert a chart title into a filesystem-friendly slug. Keeps letters,
    /// digits, underscores, and dashes; collapses anything else to a single
    /// underscore. Matches the heuristic in ChatAutoSaver so the workspace
    /// has a consistent filename style.
    private func filenameSlug(for title: String, fallback: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        var out = ""
        var lastSep = false
        for scalar in trimmed.unicodeScalars {
            let ch = Character(scalar)
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastSep = false
            } else {
                if !lastSep { out.append("_") }
                lastSep = true
            }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if out.isEmpty { return fallback }
        if out.count > 40 { out = String(out.prefix(40)) }
        return out.lowercased()
    }

    private func label(for kind: ChartKind) -> String {
        switch kind {
        case .bar: return "bar"
        case .line: return "line"
        case .area: return "area"
        case .pie: return "pie"
        case .donut: return "donut"
        }
    }
}
