import SwiftUI
import Charts

// BUG FIX: cap agent-supplied label/title strings to keep TextKit from
// measuring 1 MB inputs inside small SwiftUI Text frames (chat-anti-pattern
// #5 in the project guardrails). `.lineLimit(1)` truncates the rendered glyphs but does
// NOT bound the measurement; we have to truncate the input.
private func clampChartLabel(_ s: String) -> String {
    // BUG FIX (off-by-one): the previous form produced a string of length
    // `maxLabelChars + 1` (the prefix plus the appended ellipsis). The cap
    // is supposed to be `maxLabelChars` total; reserve one slot for the
    // ellipsis when we truncate.
    if s.count <= VizLimits.maxLabelChars { return s }
    let keep = max(0, VizLimits.maxLabelChars - 1)
    return String(s.prefix(keep)) + "…"
}

// MARK: - Title / Legend helpers

/// Common wrapper applied to every chart: white card background, title at
/// the top, chart in the middle, optional legend below. Keeps padding and
/// typography consistent across all 9 chart types.
struct VizChartCard<Content: View>: View {
    let title: String
    let subtitle: String?
    let content: Content

    init(title: String, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty {
                Text(clampChartLabel(title))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.black)
            }
            if let subtitle, !subtitle.isEmpty {
                Text(clampChartLabel(subtitle))
                    .font(.system(size: 12))
                    .foregroundColor(.gray)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(24)
        .background(Color.white)
    }
}

// MARK: - Bar

struct VizBarChartView: View {
    let data: VizChartData

    var body: some View {
        VizChartCard(title: data.title) {
            Chart {
                ForEach(data.series) { series in
                    ForEach(series.points, id: \.x) { point in
                        barMark(series: series, point: point)
                    }
                }
            }
            .chartForegroundStyleScale(range: Array(VizPalette.colors.prefix(max(1, data.series.count))))
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "")
            .chartLegend(position: .bottom, alignment: .center)
        }
    }

    /// For "stacked" style we let Swift Charts default to stacking (each
    /// series of the same x is stacked automatically). For anything else
    /// ("grouped" / default) we add `.position(by:)` so bars of different
    /// series appear side-by-side per x value.
    @ChartContentBuilder
    private func barMark(series: VizChartSeries, point: VizChartPoint) -> some ChartContent {
        if data.style == "stacked" {
            BarMark(
                x: .value(data.xLabel ?? "Category", point.x),
                y: .value(data.yLabel ?? "Value", point.y)
            )
            .foregroundStyle(by: .value("Series", series.name))
        } else {
            BarMark(
                x: .value(data.xLabel ?? "Category", point.x),
                y: .value(data.yLabel ?? "Value", point.y)
            )
            .foregroundStyle(by: .value("Series", series.name))
            .position(by: .value("Series", series.name))
        }
    }
}

// MARK: - Line

struct VizLineChartView: View {
    let data: VizChartData

    var body: some View {
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(data.series.enumerated()), id: \.offset) { _, series in
                    ForEach(series.points, id: \.x) { point in
                        LineMark(
                            x: .value(data.xLabel ?? "X", point.x),
                            y: .value(data.yLabel ?? "Y", point.y)
                        )
                        .foregroundStyle(by: .value("Series", series.name))
                        .symbol(by: .value("Series", series.name))
                    }
                }
            }
            .chartForegroundStyleScale(range: Array(VizPalette.colors.prefix(max(1, data.series.count))))
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "")
            .chartLegend(position: .bottom)
        }
    }
}

// MARK: - Area

struct VizAreaChartView: View {
    let data: VizChartData

    var body: some View {
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(data.series.enumerated()), id: \.offset) { _, series in
                    ForEach(series.points, id: \.x) { point in
                        AreaMark(
                            x: .value(data.xLabel ?? "X", point.x),
                            y: .value(data.yLabel ?? "Y", point.y)
                        )
                        .foregroundStyle(by: .value("Series", series.name))
                        .opacity(0.6)
                    }
                }
            }
            .chartForegroundStyleScale(range: Array(VizPalette.colors.prefix(max(1, data.series.count))))
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "")
            .chartLegend(position: .bottom)
        }
    }
}

// MARK: - Pie

// SectorMark requires macOS 14, but Package.swift targets macOS 13 so the whole
// type is gated behind an availability attribute. Callers either gate themselves
// or fall back to one of the other chart types on macOS 13.
@available(macOS 14, *)
struct VizPieChartView: View {
    let data: VizChartData
    /// Whether to render as a donut (empty centre).
    let isDonut: Bool

    var body: some View {
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(data.flatPoints.enumerated()), id: \.offset) { idx, point in
                    SectorMark(
                        angle: .value("Value", point.y),
                        innerRadius: .ratio(isDonut ? 0.55 : 0),
                        angularInset: 1.5
                    )
                    .foregroundStyle(by: .value("Label", point.x))
                    .cornerRadius(3)
                    .annotation(position: .overlay) {
                        Text(clampChartLabel(point.x))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    .opacity(opacityFor(index: idx))
                }
            }
            .chartForegroundStyleScale(range: Array(VizPalette.colors.prefix(max(1, data.flatPoints.count))))
            .chartLegend(position: .bottom)
        }
    }

    private func opacityFor(index: Int) -> Double {
        // Fade older slices slightly so the eye still reads the whole pie
        // when there are many tiny slices near 0 degrees.
        1.0
    }
}

// MARK: - Scatter

struct VizScatterChartView: View {
    let data: VizScatterData

    var body: some View {
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(data.points.enumerated()), id: \.offset) { _, p in
                    PointMark(
                        x: .value(data.xLabel ?? "X", p.x),
                        y: .value(data.yLabel ?? "Y", p.y)
                    )
                    .foregroundStyle(by: .value("Category", p.category ?? "default"))
                    .symbolSize(70)
                }
            }
            .chartForegroundStyleScale(range: VizPalette.colors)
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "")
            .chartLegend(position: .bottom)
        }
    }
}

// MARK: - Bubble

struct VizBubbleChartView: View {
    let data: VizScatterData

    var body: some View {
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(data.points.enumerated()), id: \.offset) { _, p in
                    PointMark(
                        x: .value(data.xLabel ?? "X", p.x),
                        y: .value(data.yLabel ?? "Y", p.y)
                    )
                    .foregroundStyle(by: .value("Category", p.category ?? "default"))
                    .symbolSize(by: .value("Size", max(p.size ?? 50, 10)))
                    .opacity(0.7)
                }
            }
            .chartForegroundStyleScale(range: VizPalette.colors)
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "")
            .chartLegend(position: .bottom)
        }
    }
}

// MARK: - Histogram

struct VizHistogramView: View {
    let data: VizHistogramData

    var body: some View {
        let bins = makeBins()
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(bins.enumerated()), id: \.offset) { _, bin in
                    BarMark(
                        x: .value(data.xLabel ?? "Range", bin.label),
                        y: .value(data.yLabel ?? "Count", bin.count)
                    )
                    .foregroundStyle(VizPalette.color(at: 1))
                }
            }
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "Count")
        }
    }

    private struct Bin {
        let label: String
        let count: Int
    }

    private func makeBins() -> [Bin] {
        guard !data.values.isEmpty else { return [] }
        // BUG FIX: clamp agent-supplied bin count (1...maxHistogramBins) so a
        // pathological `bins: 1_000_000` doesn't allocate a 1M-element array
        // and produce 1M chart bars (SwiftUI Charts stalls). Clamp also
        // protects against zero/negative bin counts.
        let binCount = min(VizLimits.maxHistogramBins, max(1, data.bins ?? 10))
        // BUG FIX: cap input value count so a multi-megabyte values array
        // doesn't pin the main actor sorting / binning.
        let valuesCapped = data.values.count <= VizLimits.maxHistogramValues
            ? data.values
            : Array(data.values.prefix(VizLimits.maxHistogramValues))
        // BUG FIX: drop NaN / non-finite inputs before sorting / binning —
        // NaN comparisons are undefined and would corrupt the sort order
        // and the (v - minV) / step idx math. Also handle empty-after-filter.
        let finiteValues = valuesCapped.filter { $0.isFinite }
        guard !finiteValues.isEmpty else { return [] }
        let sorted = finiteValues.sorted()
        // sorted is non-empty above so first/last are safe.
        let minV = sorted.first ?? 0
        let maxV = sorted.last ?? 0
        // Guard against degenerate input (all values identical) so we don't
        // divide by zero below.
        guard maxV > minV else {
            return [Bin(label: "\(formatNum(minV))", count: finiteValues.count)]
        }
        let step = (maxV - minV) / Double(binCount)
        // BUG FIX: guard against zero step (paranoid — maxV > minV is already
        // checked, but if both are huge and binCount=1 this still divides cleanly).
        guard step > 0 else {
            return [Bin(label: "\(formatNum(minV))-\(formatNum(maxV))", count: finiteValues.count)]
        }
        var counts = Array(repeating: 0, count: binCount)
        for v in finiteValues {
            var idx = Int((v - minV) / step)
            // BUG FIX: clamp BOTH sides — for v < minV (can't happen after
            // sort but defensive against later inputs) idx could go negative
            // and crash with negative array index.
            if idx < 0 { idx = 0 }
            if idx >= binCount { idx = binCount - 1 }
            counts[idx] += 1
        }
        return (0..<binCount).map { i in
            let lo = minV + Double(i) * step
            let hi = lo + step
            return Bin(label: "\(formatNum(lo))-\(formatNum(hi))", count: counts[i])
        }
    }

    private func formatNum(_ n: Double) -> String {
        if n == n.rounded() { return String(Int(n)) }
        return String(format: "%.1f", n)
    }
}

// MARK: - Heatmap

struct VizHeatmapView: View {
    let data: VizHeatmapData

    var body: some View {
        // BUG FIX: clamp agent-supplied cell count so a 1M-cell heatmap can't
        // stall the SwiftUI Charts layout pipeline.
        let cells = data.cells.count <= VizLimits.maxHeatmapCells
            ? data.cells
            : Array(data.cells.prefix(VizLimits.maxHeatmapCells))
        VizChartCard(title: data.title) {
            Chart {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                    RectangleMark(
                        x: .value(data.xLabel ?? "Column", cell.column),
                        y: .value(data.yLabel ?? "Row", cell.row)
                    )
                    .foregroundStyle(by: .value("Intensity", cell.value))
                }
            }
            .chartForegroundStyleScale(range: Gradient(colors: VizPalette.heatmapGradient))
            .chartXAxisLabel(data.xLabel ?? "")
            .chartYAxisLabel(data.yLabel ?? "")
        }
    }
}
