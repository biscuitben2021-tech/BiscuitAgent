# chart-builder-mcp

MCP server for programmatic, publication-quality chart generation via Vega-Lite. Renders to SVG (always) or PNG (when `canvas` is installed).

## Tools

| Tool | What it does |
|------|--------------|
| `chart_bar` | Vertical / horizontal bar chart, optional grouping + stacking |
| `chart_line` | Line chart, multi-series, optional smoothed trendline |
| `chart_area` | Area chart, stackable, overlap-safe |
| `chart_scatter` | Scatter plot with optional linear regression overlay |
| `chart_pie` | Pie / donut with slice labels |
| `chart_histogram` | Auto-binned distribution with optional mean/median rule |
| `chart_heatmap` | 2-axis density / correlation grid with color scale |
| `chart_boxplot` | Quartile + outlier visualization for grouped data |
| `chart_combined` | Dual-axis chart (bars + line) for metric + volume views |
| `chart_from_spec` | Raw Vega-Lite spec passthrough for power users |

## Install

```bash
cd "MCP tool/chart-builder-mcp"
npm install
# Optional — enables PNG output:
npm install canvas
```

If `canvas` is not installed, PNG requests automatically fall back to SVG (written with a `.svg` extension logged in the response).

## Run

```bash
npm start
```

Or add to an MCP client's config as a stdio server.

## Data input

Every chart tool accepts either:

- `data`: array of row objects — `[{ "month": "Jan", "revenue": 12000 }, ...]`
- `data_csv`: CSV text (header row required) — parsed with a quote-aware splitter

This lets you pipe output from other tools (SQL, scrapers, spreadsheets) without a conversion step.

## Styling

Every chart uses a shared publication-style theme: white background, system font stack, subtle gridlines, 12/14/11pt type ramp for title/axis/label. No default color mapping is encoded, so accessibility-conscious callers can pass their own color scales through `chart_from_spec`.

## Why this matters

Agents that can't produce visuals waste tokens describing data. A single chart call replaces 500 words of "revenue grew 14% in Q3" narration with a PNG the user can screenshot into a deck. The dual-axis and regression-overlay variants cover the two highest-value analyst chart types that are annoyingly hard to produce by hand in most BI tools.
