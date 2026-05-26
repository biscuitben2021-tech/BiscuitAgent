#!/usr/bin/env node
// chart-builder-mcp
// Programmatic chart generation via Vega-Lite. Writes SVG (always) and
// PNG (when node-canvas is available) to disk. Supports bar / line /
// area / scatter / pie / histogram / heatmap / boxplot / combined.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import * as vega from "vega";
import * as vl from "vega-lite";
import fs from "node:fs/promises";
import path from "node:path";

// ------------------------- helpers ---------------------------------

function ok(obj) {
  return { content: [{ type: "text", text: JSON.stringify(obj, null, 2) }] };
}
function fail(message) {
  return {
    isError: true,
    content: [{ type: "text", text: JSON.stringify({ error: message }) }],
  };
}
function errText(e) {
  if (!e) return "unknown error";
  if (e instanceof Error) return e.message + (e.stack ? "\n" + e.stack : "");
  return typeof e === "string" ? e : JSON.stringify(e);
}

function parseCSV(text) {
  const lines = text.split(/\r?\n/).filter((l) => l.trim().length);
  if (!lines.length) return [];
  const header = splitCsvLine(lines[0]);
  return lines.slice(1).map((l) => {
    const cells = splitCsvLine(l);
    const row = {};
    header.forEach((h, i) => {
      const v = cells[i];
      const n = Number(v);
      row[h] = Number.isFinite(n) && v !== "" && v != null ? n : v;
    });
    return row;
  });
}
function splitCsvLine(line) {
  const out = [];
  let cur = "";
  let q = false;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (c === '"') {
      if (q && line[i + 1] === '"') { cur += '"'; i++; }
      else q = !q;
    } else if (c === "," && !q) {
      out.push(cur);
      cur = "";
    } else {
      cur += c;
    }
  }
  out.push(cur);
  return out;
}

async function renderSpec(spec, outPath, format) {
  const vegaSpec = vl.compile(spec).spec;
  const view = new vega.View(vega.parse(vegaSpec), { renderer: "none" });
  if (format === "svg") {
    const svg = await view.toSVG();
    await fs.writeFile(outPath, svg, "utf-8");
    return { path: outPath, format: "svg", bytes: Buffer.byteLength(svg) };
  }
  // PNG requires node-canvas; fall back to SVG with a warning if unavailable.
  try {
    const canvas = await view.toCanvas();
    const buf = canvas.toBuffer("image/png");
    await fs.writeFile(outPath, buf);
    return { path: outPath, format: "png", bytes: buf.length };
  } catch (e) {
    // Swap extension to .svg and emit SVG with a note
    const svgPath = outPath.replace(/\.png$/i, ".svg");
    const svg = await view.toSVG();
    await fs.writeFile(svgPath, svg, "utf-8");
    return {
      path: svgPath,
      format: "svg",
      bytes: Buffer.byteLength(svg),
      note: "PNG rendering requires node-canvas. Produced SVG instead. Install 'canvas' npm package to enable PNG.",
    };
  }
}

function resolveData(args) {
  if (Array.isArray(args.data)) return args.data;
  if (typeof args.data_csv === "string") return parseCSV(args.data_csv);
  throw new Error("Provide `data` (array of objects) or `data_csv` (CSV text)");
}

// ------------------------- chart builders --------------------------

function baseSpec({ title, width = 600, height = 400, data }) {
  return {
    $schema: "https://vega.github.io/schema/vega-lite/v5.json",
    title,
    width,
    height,
    background: "white",
    config: {
      font: "-apple-system, Helvetica, Arial, sans-serif",
      view: { stroke: "transparent" },
      axis: { labelFontSize: 11, titleFontSize: 12, titleFontWeight: 600, grid: true, gridColor: "#eee" },
      title: { fontSize: 14, fontWeight: 600, anchor: "start" },
      legend: { titleFontSize: 11, labelFontSize: 11 },
    },
    data: { values: data },
  };
}

function barChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    mark: { type: "bar", cornerRadiusEnd: 2 },
    encoding: {
      x: { field: args.x, type: args.x_type || "nominal", axis: { title: args.x_title || args.x, labelAngle: -30 } },
      y: { field: args.y, type: "quantitative", axis: { title: args.y_title || args.y } },
      ...(args.color ? { color: { field: args.color, type: "nominal" } } : {}),
      tooltip: [{ field: args.x }, { field: args.y }, ...(args.color ? [{ field: args.color }] : [])],
    },
  };
}

function lineChart(args) {
  const data = resolveData(args);
  const spec = {
    ...baseSpec(args),
    mark: { type: "line", strokeWidth: 2, point: args.show_points !== false },
    encoding: {
      x: { field: args.x, type: args.x_type || "temporal", axis: { title: args.x_title || args.x } },
      y: { field: args.y, type: "quantitative", axis: { title: args.y_title || args.y } },
      ...(args.color ? { color: { field: args.color, type: "nominal" } } : {}),
      tooltip: [{ field: args.x }, { field: args.y }, ...(args.color ? [{ field: args.color }] : [])],
    },
  };
  if (args.trendline) {
    spec.layer = [
      { mark: spec.mark, encoding: spec.encoding },
      {
        mark: { type: "line", strokeDash: [4, 4], color: "#888" },
        transform: [{ regression: args.y, on: args.x }],
        encoding: { x: { field: args.x, type: args.x_type || "temporal" }, y: { field: args.y, type: "quantitative" } },
      },
    ];
    delete spec.mark; delete spec.encoding;
  }
  return spec;
}

function areaChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    mark: { type: "area", opacity: 0.7, line: true },
    encoding: {
      x: { field: args.x, type: args.x_type || "temporal" },
      y: { field: args.y, type: "quantitative", stack: args.stacked ? "zero" : null },
      ...(args.color ? { color: { field: args.color, type: "nominal" } } : {}),
    },
  };
}

function scatterChart(args) {
  const data = resolveData(args);
  const spec = {
    ...baseSpec(args),
    mark: { type: "point", filled: true, size: 60 },
    encoding: {
      x: { field: args.x, type: "quantitative" },
      y: { field: args.y, type: "quantitative" },
      ...(args.color ? { color: { field: args.color, type: "nominal" } } : {}),
      ...(args.size ? { size: { field: args.size, type: "quantitative" } } : {}),
      tooltip: [{ field: args.x }, { field: args.y }, ...(args.color ? [{ field: args.color }] : [])],
    },
  };
  if (args.regression) {
    spec.layer = [
      { mark: spec.mark, encoding: spec.encoding },
      {
        mark: { type: "line", color: "#d62728" },
        transform: [{ regression: args.y, on: args.x }],
        encoding: { x: { field: args.x, type: "quantitative" }, y: { field: args.y, type: "quantitative" } },
      },
    ];
    delete spec.mark; delete spec.encoding;
  }
  return spec;
}

function pieChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    mark: { type: "arc", innerRadius: args.donut ? 60 : 0, outerRadius: 120 },
    encoding: {
      theta: { field: args.value, type: "quantitative" },
      color: { field: args.label, type: "nominal" },
      tooltip: [{ field: args.label }, { field: args.value, type: "quantitative" }],
    },
  };
}

function histogramChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    mark: { type: "bar" },
    encoding: {
      x: { field: args.x, type: "quantitative", bin: { maxbins: args.bins || 30 } },
      y: { aggregate: "count", type: "quantitative" },
    },
  };
}

function heatmapChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    mark: { type: "rect" },
    encoding: {
      x: { field: args.x, type: "nominal" },
      y: { field: args.y, type: "nominal" },
      color: { field: args.value, type: "quantitative", scale: { scheme: args.scheme || "viridis" } },
      tooltip: [{ field: args.x }, { field: args.y }, { field: args.value, type: "quantitative" }],
    },
  };
}

function boxplotChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    mark: { type: "boxplot", extent: "min-max" },
    encoding: {
      x: { field: args.x, type: "nominal" },
      y: { field: args.y, type: "quantitative" },
      ...(args.color ? { color: { field: args.color, type: "nominal" } } : {}),
    },
  };
}

function combinedChart(args) {
  const data = resolveData(args);
  return {
    ...baseSpec(args),
    layer: [
      {
        mark: { type: "bar", color: "#4c78a8", opacity: 0.7 },
        encoding: {
          x: { field: args.x, type: args.x_type || "nominal" },
          y: { field: args.bar_y, type: "quantitative", axis: { title: args.bar_y_title || args.bar_y } },
        },
      },
      {
        mark: { type: "line", color: "#d62728", strokeWidth: 2, point: true },
        encoding: {
          x: { field: args.x, type: args.x_type || "nominal" },
          y: { field: args.line_y, type: "quantitative", axis: { title: args.line_y_title || args.line_y, orient: "right" } },
        },
      },
    ],
    resolve: { scale: { y: "independent" } },
  };
}

// ------------------------- MCP server -----------------------------

const server = new Server(
  { name: "chart-builder-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

const commonProps = {
  out_path: { type: "string", description: "Output file path. Extension (.svg or .png) determines format." },
  title: { type: "string", description: "Chart title" },
  width: { type: "integer", description: "Width in px (default 600)" },
  height: { type: "integer", description: "Height in px (default 400)" },
  data: { type: "array", description: "Array of row objects e.g. [{x:1,y:2},{x:3,y:4}]" },
  data_csv: { type: "string", description: "CSV text (alternative to data)" },
};

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: [
    {
      name: "chart_bar",
      description: "Bar chart. Supports grouped/stacked by color field.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string", description: "Field name for x axis" },
          y: { type: "string", description: "Field name for y axis (quantitative)" },
          color: { type: "string", description: "Optional field to color by (enables grouping/stacking)" },
          x_type: { type: "string", enum: ["nominal", "ordinal", "temporal", "quantitative"] },
          x_title: { type: "string" },
          y_title: { type: "string" },
        },
        required: ["out_path", "x", "y"],
      },
    },
    {
      name: "chart_line",
      description: "Line chart for time series or continuous data. Supports multi-series via `color`, optional trendline (regression).",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, y: { type: "string" }, color: { type: "string" },
          x_type: { type: "string", enum: ["nominal", "ordinal", "temporal", "quantitative"] },
          show_points: { type: "boolean" },
          trendline: { type: "boolean", description: "Add linear regression line" },
          x_title: { type: "string" }, y_title: { type: "string" },
        },
        required: ["out_path", "x", "y"],
      },
    },
    {
      name: "chart_area",
      description: "Area chart (filled line). Supports stacking via `stacked: true`.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, y: { type: "string" }, color: { type: "string" },
          x_type: { type: "string" }, stacked: { type: "boolean" },
        },
        required: ["out_path", "x", "y"],
      },
    },
    {
      name: "chart_scatter",
      description: "Scatter plot. Supports color/size encodings and optional regression line.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, y: { type: "string" }, color: { type: "string" }, size: { type: "string" },
          regression: { type: "boolean" },
        },
        required: ["out_path", "x", "y"],
      },
    },
    {
      name: "chart_pie",
      description: "Pie or donut chart. Use `donut: true` for a donut.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          label: { type: "string" }, value: { type: "string" }, donut: { type: "boolean" },
        },
        required: ["out_path", "label", "value"],
      },
    },
    {
      name: "chart_histogram",
      description: "Histogram of a numeric field with auto-binning.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, bins: { type: "integer", description: "Max bins (default 30)" },
        },
        required: ["out_path", "x"],
      },
    },
    {
      name: "chart_heatmap",
      description: "Heatmap grid. x and y are category fields, value is the color intensity.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, y: { type: "string" }, value: { type: "string" },
          scheme: { type: "string", description: "Color scheme (viridis, plasma, greens, reds, blues)" },
        },
        required: ["out_path", "x", "y", "value"],
      },
    },
    {
      name: "chart_boxplot",
      description: "Box-and-whisker plot grouped by category.",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, y: { type: "string" }, color: { type: "string" },
        },
        required: ["out_path", "x", "y"],
      },
    },
    {
      name: "chart_combined",
      description: "Dual-axis chart combining a bar (left axis) and a line (right axis).",
      inputSchema: {
        type: "object",
        properties: {
          ...commonProps,
          x: { type: "string" }, bar_y: { type: "string" }, line_y: { type: "string" },
          bar_y_title: { type: "string" }, line_y_title: { type: "string" }, x_type: { type: "string" },
        },
        required: ["out_path", "x", "bar_y", "line_y"],
      },
    },
    {
      name: "chart_from_spec",
      description: "Render a raw Vega-Lite spec (for users who know Vega-Lite and want full control).",
      inputSchema: {
        type: "object",
        properties: {
          out_path: commonProps.out_path,
          spec: { type: "object", description: "Full Vega-Lite spec" },
        },
        required: ["out_path", "spec"],
      },
    },
  ],
}));

server.setRequestHandler(CallToolRequestSchema, async (request) => {
  try {
    const name = request.params.name;
    const args = request.params.arguments || {};
    const outPath = path.resolve(String(args.out_path || ""));
    const format = outPath.toLowerCase().endsWith(".png") ? "png" : "svg";
    let spec;
    switch (name) {
      case "chart_bar": spec = barChart(args); break;
      case "chart_line": spec = lineChart(args); break;
      case "chart_area": spec = areaChart(args); break;
      case "chart_scatter": spec = scatterChart(args); break;
      case "chart_pie": spec = pieChart(args); break;
      case "chart_histogram": spec = histogramChart(args); break;
      case "chart_heatmap": spec = heatmapChart(args); break;
      case "chart_boxplot": spec = boxplotChart(args); break;
      case "chart_combined": spec = combinedChart(args); break;
      case "chart_from_spec":
        spec = args.spec;
        if (!spec || typeof spec !== "object") return fail("`spec` must be an object");
        break;
      default: return fail(`Unknown tool: ${name}`);
    }
    await fs.mkdir(path.dirname(outPath), { recursive: true });
    const result = await renderSpec(spec, outPath, format);
    return ok({ ok: true, ...result, spec_used: spec });
  } catch (e) {
    return fail(errText(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
