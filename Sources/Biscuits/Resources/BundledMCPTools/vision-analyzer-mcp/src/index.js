#!/usr/bin/env node
// vision-analyzer-mcp: Higher-level vision analysis for agent UI automation,
// visual regression, and document understanding. Pairs with media-processor-mcp
// (which handles resize/convert/crop/metadata/basic-OCR). This server is
// strictly higher-level: layout-aware OCR, heuristic UI-element detection,
// pixel diffs with bbox, WCAG contrast checks, tiling, and before/after
// UI-state comparisons.
//
// Design notes:
// - All tools are file-in / file-out. Bytes never stream through MCP.
// - Images larger than MAX_FILE_BYTES (50 MB) or with any dimension > MAX_DIM
//   (20000 px) are rejected defensively — sharp will happily allocate
//   gigabytes on a crafted input and OOM the host.
// - UI-element detection is a HEURISTIC (variance + edge signals), not a
//   trained model. Documented on the tool. Good enough for triage and QA,
//   not for replacing a vision LLM for semantic understanding.
// - Tesseract workers are pooled per language. Creation is ~2s, reuse is free.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import sharp from "sharp";
import { createWorker } from "tesseract.js";
import pixelmatch from "pixelmatch";
import { PNG } from "pngjs";
import { promises as fs } from "node:fs";
import path from "node:path";

// ---------- constants ----------

const MAX_FILE_BYTES = 50 * 1024 * 1024;
const MAX_DIM = 20000;
const DEFAULT_MIN_CONFIDENCE = 40;

// ---------- helpers ----------

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

async function validateImage(imagePath) {
  let stat;
  try { stat = await fs.stat(imagePath); } catch {
    throw new Error(`Image not found: ${imagePath}`);
  }
  if (!stat.isFile()) throw new Error(`Not a file: ${imagePath}`);
  if (stat.size > MAX_FILE_BYTES) {
    throw new Error(`Image exceeds ${MAX_FILE_BYTES} bytes (${stat.size})`);
  }
  const meta = await sharp(imagePath).metadata();
  if (!meta.width || !meta.height) throw new Error(`Unreadable image: ${imagePath}`);
  if (meta.width > MAX_DIM || meta.height > MAX_DIM) {
    throw new Error(`Image dimensions exceed ${MAX_DIM}px (${meta.width}x${meta.height})`);
  }
  return { stat, meta };
}

async function ensureDir(p) {
  await fs.mkdir(path.dirname(p), { recursive: true });
}

function clampBbox(bbox, width, height) {
  const [x, y, w, h] = bbox;
  const cx = Math.max(0, Math.min(Math.round(x), width - 1));
  const cy = Math.max(0, Math.min(Math.round(y), height - 1));
  const cw = Math.max(1, Math.min(Math.round(w), width - cx));
  const ch = Math.max(1, Math.min(Math.round(h), height - cy));
  return [cx, cy, cw, ch];
}

function rgbToHex(r, g, b) {
  const h = (n) => n.toString(16).padStart(2, "0");
  return `#${h(r)}${h(g)}${h(b)}`.toUpperCase();
}

function hexToRgb(hex) {
  const m = /^#?([0-9a-f]{6}|[0-9a-f]{3})$/i.exec(hex.trim());
  if (!m) throw new Error(`Invalid hex color: ${hex}`);
  let s = m[1];
  if (s.length === 3) s = s.split("").map(c => c + c).join("");
  return { r: parseInt(s.slice(0, 2), 16), g: parseInt(s.slice(2, 4), 16), b: parseInt(s.slice(4, 6), 16) };
}

// WCAG relative luminance per https://www.w3.org/TR/WCAG21/#dfn-relative-luminance
function relativeLuminance({ r, g, b }) {
  const toLin = (c) => {
    const cs = c / 255;
    return cs <= 0.03928 ? cs / 12.92 : Math.pow((cs + 0.055) / 1.055, 2.4);
  };
  return 0.2126 * toLin(r) + 0.7152 * toLin(g) + 0.0722 * toLin(b);
}

function contrastRatio(c1, c2) {
  const L1 = relativeLuminance(c1);
  const L2 = relativeLuminance(c2);
  const lighter = Math.max(L1, L2);
  const darker = Math.min(L1, L2);
  return (lighter + 0.05) / (darker + 0.05);
}

// Palette extraction: 5-bit-per-channel quantization.
function quantizePalette(pixels, channels, topN = 5) {
  const buckets = new Map();
  const stride = channels;
  const total = pixels.length / stride;
  for (let i = 0; i < pixels.length; i += stride) {
    // Alpha-skip transparent pixels when available.
    if (channels === 4 && pixels[i + 3] < 16) continue;
    const r = pixels[i] >> 3;
    const g = pixels[i + 1] >> 3;
    const b = pixels[i + 2] >> 3;
    const key = (r << 10) | (g << 5) | b;
    const prev = buckets.get(key);
    if (prev) {
      prev.count += 1;
      prev.rSum += pixels[i];
      prev.gSum += pixels[i + 1];
      prev.bSum += pixels[i + 2];
    } else {
      buckets.set(key, {
        count: 1,
        rSum: pixels[i], gSum: pixels[i + 1], bSum: pixels[i + 2],
      });
    }
  }
  if (buckets.size === 0) return [];
  const totalCounted = [...buckets.values()].reduce((a, b) => a + b.count, 0) || 1;
  return [...buckets.values()]
    .sort((a, b) => b.count - a.count)
    .slice(0, topN)
    .map(b => {
      const r = Math.round(b.rSum / b.count);
      const g = Math.round(b.gSum / b.count);
      const bl = Math.round(b.bSum / b.count);
      return {
        hex: rgbToHex(r, g, bl),
        rgb: [r, g, bl],
        ratio: +(b.count / totalCounted).toFixed(4),
        pixelCount: b.count,
      };
    });
}

async function loadPng(imagePath) {
  // Normalize to raw RGBA PNG buffer for pixelmatch + quantize.
  const { data, info } = await sharp(imagePath)
    .ensureAlpha()
    .raw()
    .toBuffer({ resolveWithObject: true });
  return { data, width: info.width, height: info.height, channels: info.channels };
}

async function writePng({ data, width, height }, outputPath) {
  await ensureDir(outputPath);
  await sharp(data, { raw: { width, height, channels: 4 } }).png().toFile(outputPath);
}

// ---------- tesseract worker pool ----------

const workerPool = new Map();
async function getWorker(lang = "eng") {
  if (workerPool.has(lang)) return workerPool.get(lang);
  const w = await createWorker(lang);
  workerPool.set(lang, w);
  return w;
}
async function shutdownWorkers() {
  for (const w of workerPool.values()) {
    try { await w.terminate(); } catch { /* ignore */ }
  }
  workerPool.clear();
}

// ---------- screenshot heuristic ----------

// Returns a 0..1 "screenshot-likeness" score. The heuristic fires on:
//   - a low global saturation (UI chrome is often flat)
//   - presence of horizontal solid-color bars at the top or bottom (menus/toolbars)
//   - high edge density (straight rectangles dominate)
async function screenshotLikelihood(imagePath) {
  const { data, info } = await sharp(imagePath)
    .removeAlpha()
    .raw()
    .toBuffer({ resolveWithObject: true });
  const { width, height, channels } = info;
  const stats = await sharp(imagePath).stats();
  const rMean = stats.channels[0]?.mean ?? 0;
  const gMean = stats.channels[1]?.mean ?? 0;
  const bMean = stats.channels[2]?.mean ?? 0;
  const channelSpread = Math.max(
    Math.abs(rMean - gMean), Math.abs(gMean - bMean), Math.abs(rMean - bMean),
  );
  // Scan the top 4% and bottom 4% for uniform horizontal bars.
  function rowUniformityBand(yStart, yEnd) {
    let uniformRows = 0;
    for (let y = yStart; y < yEnd; y++) {
      let minR = 255, maxR = 0, minG = 255, maxG = 0, minB = 255, maxB = 0;
      const rowStart = y * width * channels;
      for (let x = 0; x < width; x++) {
        const i = rowStart + x * channels;
        const r = data[i], g = data[i + 1], b = data[i + 2];
        if (r < minR) minR = r; if (r > maxR) maxR = r;
        if (g < minG) minG = g; if (g > maxG) maxG = g;
        if (b < minB) minB = b; if (b > maxB) maxB = b;
      }
      if ((maxR - minR) < 12 && (maxG - minG) < 12 && (maxB - minB) < 12) uniformRows += 1;
    }
    return uniformRows / Math.max(1, yEnd - yStart);
  }
  const topBandH = Math.max(1, Math.floor(height * 0.04));
  const bottomBandStart = Math.max(0, height - topBandH);
  const topRatio = rowUniformityBand(0, topBandH);
  const bottomRatio = rowUniformityBand(bottomBandStart, height);
  // Edge density via sharp's laplacian-ish sharpen + threshold count.
  const { data: edges } = await sharp(imagePath)
    .greyscale()
    .normalise()
    .convolve({
      width: 3, height: 3, kernel: [-1, -1, -1, -1, 8, -1, -1, -1, -1], scale: 1, offset: 128,
    })
    .raw()
    .toBuffer({ resolveWithObject: true });
  let edgePixels = 0;
  for (let i = 0; i < edges.length; i++) if (edges[i] > 180 || edges[i] < 60) edgePixels += 1;
  const edgeDensity = edgePixels / edges.length;
  // Weighted score, clamped to [0,1].
  const lowSaturation = channelSpread < 20 ? 0.3 : 0;
  const bandSignal = Math.min(1, (topRatio + bottomRatio) * 2) * 0.4;
  const edgeSignal = Math.min(1, edgeDensity * 3) * 0.3;
  const score = Math.max(0, Math.min(1, lowSaturation + bandSignal + edgeSignal));
  return { score: +score.toFixed(3), topBarRatio: +topRatio.toFixed(3), bottomBarRatio: +bottomRatio.toFixed(3), edgeDensity: +edgeDensity.toFixed(3) };
}

// ---------- heuristic UI-element detector ----------

// Tile the image into a low-res grid, compute per-tile mean + variance on
// greyscale. Flat tiles are candidates for button / input interiors; high-
// variance tiles that border flat regions are candidates for text. Adjacent
// candidates of the same kind are merged into bboxes.
async function detectUIElements(imagePath) {
  const GRID = 32;
  const { data: grey, info } = await sharp(imagePath)
    .greyscale()
    .raw()
    .toBuffer({ resolveWithObject: true });
  const { width, height } = info;
  const cellW = Math.max(1, Math.floor(width / GRID));
  const cellH = Math.max(1, Math.floor(height / GRID));
  const cols = Math.ceil(width / cellW);
  const rows = Math.ceil(height / cellH);
  const cells = new Array(rows);
  for (let ry = 0; ry < rows; ry++) {
    cells[ry] = new Array(cols);
    for (let rx = 0; rx < cols; rx++) {
      let sum = 0, sumSq = 0, n = 0;
      const xStart = rx * cellW, yStart = ry * cellH;
      const xEnd = Math.min(width, xStart + cellW);
      const yEnd = Math.min(height, yStart + cellH);
      for (let y = yStart; y < yEnd; y++) {
        const rowStart = y * width;
        for (let x = xStart; x < xEnd; x++) {
          const v = grey[rowStart + x];
          sum += v; sumSq += v * v; n += 1;
        }
      }
      const mean = sum / Math.max(1, n);
      const variance = sumSq / Math.max(1, n) - mean * mean;
      cells[ry][rx] = { mean, variance, kind: null };
    }
  }
  // Classify each cell.
  for (let ry = 0; ry < rows; ry++) {
    for (let rx = 0; rx < cols; rx++) {
      const c = cells[ry][rx];
      if (c.variance < 50 && c.mean > 220) c.kind = "input";      // bright flat
      else if (c.variance < 80 && c.mean > 40 && c.mean < 220) c.kind = "button"; // mid-tone flat
      else if (c.variance > 500) c.kind = "text";                 // busy
      else if (c.variance > 150) c.kind = "image";                // moderate
      else c.kind = null;
    }
  }
  // Flood-fill same-kind adjacent cells into regions.
  const visited = new Array(rows).fill(null).map(() => new Array(cols).fill(false));
  const elements = [];
  for (let ry = 0; ry < rows; ry++) {
    for (let rx = 0; rx < cols; rx++) {
      if (visited[ry][rx]) continue;
      const kind = cells[ry][rx].kind;
      if (!kind) { visited[ry][rx] = true; continue; }
      let minR = ry, maxR = ry, minC = rx, maxC = rx, count = 0;
      const stack = [[ry, rx]];
      while (stack.length) {
        const [y, x] = stack.pop();
        if (y < 0 || x < 0 || y >= rows || x >= cols) continue;
        if (visited[y][x]) continue;
        if (cells[y][x].kind !== kind) continue;
        visited[y][x] = true;
        count += 1;
        if (y < minR) minR = y; if (y > maxR) maxR = y;
        if (x < minC) minC = x; if (x > maxC) maxC = x;
        stack.push([y + 1, x], [y - 1, x], [y, x + 1], [y, x - 1]);
      }
      if (count < 2) continue; // skip noise
      const bbox = clampBbox(
        [minC * cellW, minR * cellH, (maxC - minC + 1) * cellW, (maxR - minR + 1) * cellH],
        width, height,
      );
      // Aspect-based refinement: "button" must be wider than tall and reasonably sized.
      const aspect = bbox[2] / Math.max(1, bbox[3]);
      let finalKind = kind;
      if (kind === "button" && (aspect < 1.2 || bbox[3] > height * 0.4)) finalKind = "image";
      if (kind === "input" && aspect < 1.5) finalKind = "image";
      elements.push({ kind: finalKind, bbox, cellCount: count });
    }
  }
  // Sort top-to-bottom, left-to-right.
  elements.sort((a, b) => (a.bbox[1] - b.bbox[1]) || (a.bbox[0] - b.bbox[0]));
  return { elements, gridCols: cols, gridRows: rows, cellW, cellH };
}

// ---------- tool list ----------

const TOOLS = [
  {
    name: "vision_describe",
    description: "Summarize an image: dimensions, aspect ratio, file bytes, orientation, top-5 dominant colors (hex + %), and a heuristic screenshot-likelihood score (0..1). Use as the first call when an image's provenance is unknown.",
    inputSchema: {
      type: "object",
      required: ["imagePath"],
      properties: {
        imagePath: { type: "string", description: "Absolute path to a local image file." },
      },
    },
  },
  {
    name: "vision_ocr_layout",
    description: "OCR with per-line bounding boxes and confidence. Returns lines sorted top-to-bottom. Unlike media-processor-mcp's image_ocr (which returns plain text), this preserves spatial layout so the agent can click the right region.",
    inputSchema: {
      type: "object",
      required: ["imagePath"],
      properties: {
        imagePath: { type: "string" },
        lang: { type: "string", default: "eng", description: "Tesseract language code (e.g. 'eng', 'eng+fra')." },
        minConfidence: { type: "number", default: DEFAULT_MIN_CONFIDENCE, description: "Drop lines below this confidence (0-100). Default 40." },
      },
    },
  },
  {
    name: "vision_extract_ui_elements",
    description: "Heuristic detection of UI elements in a screenshot: button, input, text, image regions. Returns bboxes grouped by kind. This is a grid-variance heuristic, NOT a trained model — treat results as candidates for further verification with vision_ocr_layout or a vision LLM.",
    inputSchema: {
      type: "object",
      required: ["imagePath"],
      properties: {
        imagePath: { type: "string" },
        includeText: { type: "boolean", default: true, description: "Also run OCR and attach recognised text to each element whose bbox contains a line." },
        lang: { type: "string", default: "eng" },
      },
    },
  },
  {
    name: "vision_find_text",
    description: "Locate every occurrence of a text string in an image. Case-insensitive by default. Returns list of bboxes with confidence. Useful for asserting a label exists or finding something to click.",
    inputSchema: {
      type: "object",
      required: ["imagePath", "query"],
      properties: {
        imagePath: { type: "string" },
        query: { type: "string" },
        lang: { type: "string", default: "eng" },
        caseSensitive: { type: "boolean", default: false },
        minConfidence: { type: "number", default: DEFAULT_MIN_CONFIDENCE },
      },
    },
  },
  {
    name: "vision_diff",
    description: "Pixel-level diff between two images using pixelmatch. Returns changed-pixel count, % changed, bounding box enclosing all differences, and optionally writes a highlighted diff PNG. Images must match dimensions (a mismatch returns an explicit error).",
    inputSchema: {
      type: "object",
      required: ["beforePath", "afterPath"],
      properties: {
        beforePath: { type: "string" },
        afterPath: { type: "string" },
        outputPath: { type: "string", description: "Optional. If set, writes a red-highlighted diff PNG here." },
        threshold: { type: "number", default: 0.1, description: "Pixelmatch threshold (0..1). Lower = more sensitive." },
        includeAA: { type: "boolean", default: false, description: "Include anti-aliased pixel differences (noisier)." },
      },
    },
  },
  {
    name: "vision_crop_region",
    description: "Crop a rectangular region from an image and save it. Clamps bbox to image bounds. Returns saved path + bytes.",
    inputSchema: {
      type: "object",
      required: ["imagePath", "bbox", "outputPath"],
      properties: {
        imagePath: { type: "string" },
        bbox: { type: "array", items: { type: "number" }, minItems: 4, maxItems: 4, description: "[x, y, w, h] in pixels." },
        outputPath: { type: "string" },
      },
    },
  },
  {
    name: "vision_tile",
    description: "Split an image into an NxM grid of tiles. Writes each tile to disk using the pattern `<outputDir>/<basename>_r<row>_c<col>.png`. Useful for chunked vision-LLM ingestion when an image is too large to embed whole.",
    inputSchema: {
      type: "object",
      required: ["imagePath", "rows", "cols", "outputDir"],
      properties: {
        imagePath: { type: "string" },
        rows: { type: "number" },
        cols: { type: "number" },
        outputDir: { type: "string" },
        basename: { type: "string", description: "Prefix for tile filenames. Defaults to source filename without extension." },
      },
    },
  },
  {
    name: "vision_mask_region",
    description: "Paint a solid-color rectangle over a bbox (privacy redaction / before-upload sanitisation). Writes a NEW file; the source is never modified. Returns new path.",
    inputSchema: {
      type: "object",
      required: ["imagePath", "bbox", "outputPath"],
      properties: {
        imagePath: { type: "string" },
        bbox: { type: "array", items: { type: "number" }, minItems: 4, maxItems: 4 },
        color: { type: "string", default: "#000000", description: "Hex color, e.g. '#000000'." },
        outputPath: { type: "string" },
      },
    },
  },
  {
    name: "vision_contrast_check",
    description: "WCAG contrast-ratio check. Given a region (bbox) and a reference color (e.g. a text color), computes the contrast ratio against the region's dominant color. Reports AA/AAA pass/fail for normal and large text per WCAG 2.1.",
    inputSchema: {
      type: "object",
      required: ["imagePath", "bbox", "referenceColor"],
      properties: {
        imagePath: { type: "string" },
        bbox: { type: "array", items: { type: "number" }, minItems: 4, maxItems: 4, description: "Region sampled for background color." },
        referenceColor: { type: "string", description: "Hex color of foreground (e.g. text color)." },
      },
    },
  },
  {
    name: "vision_extract_colors",
    description: "Return the top-N dominant colors from an image or a specified bbox region. Uses 5-bit-per-channel quantisation.",
    inputSchema: {
      type: "object",
      required: ["imagePath"],
      properties: {
        imagePath: { type: "string" },
        bbox: { type: "array", items: { type: "number" }, minItems: 4, maxItems: 4, description: "Optional — restrict to a region." },
        topN: { type: "number", default: 5 },
      },
    },
  },
  {
    name: "vision_compare_ui_states",
    description: "Per-element visual regression: given before + after screenshots AND a list of element bboxes of interest, return per-element changed/unchanged + pixel-diff count. Supports assertions like 'this button's label must remain identical across locales / after a deploy'. The two images must match dimensions.",
    inputSchema: {
      type: "object",
      required: ["beforePath", "afterPath", "elements"],
      properties: {
        beforePath: { type: "string" },
        afterPath: { type: "string" },
        elements: {
          type: "array",
          items: {
            type: "object",
            required: ["id", "bbox"],
            properties: {
              id: { type: "string", description: "Stable identifier the caller uses to look up the element." },
              bbox: { type: "array", items: { type: "number" }, minItems: 4, maxItems: 4 },
            },
          },
        },
        threshold: { type: "number", default: 0.1 },
        pixelTolerance: { type: "number", default: 0, description: "Number of changed pixels a region may contain before being marked changed. Absorbs anti-aliasing noise." },
      },
    },
  },
];

// ---------- dispatcher ----------

const server = new Server(
  { name: "vision-analyzer-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "vision_describe": {
        const { stat, meta } = await validateImage(args.imagePath);
        const { data, info } = await sharp(args.imagePath)
          .ensureAlpha()
          .raw()
          .toBuffer({ resolveWithObject: true });
        const palette = quantizePalette(data, info.channels, 5);
        const screenshot = await screenshotLikelihood(args.imagePath);
        let orientation = "square";
        if (meta.width > meta.height) orientation = "landscape";
        else if (meta.width < meta.height) orientation = "portrait";
        return {
          content: [argText({
            path: args.imagePath,
            format: meta.format,
            width: meta.width,
            height: meta.height,
            bytes: stat.size,
            aspectRatio: +(meta.width / meta.height).toFixed(4),
            orientation,
            hasAlpha: !!meta.hasAlpha,
            dominantColors: palette,
            screenshotHeuristic: screenshot,
            likelyScreenshot: screenshot.score >= 0.5,
          })],
        };
      }

      case "vision_ocr_layout": {
        await validateImage(args.imagePath);
        const worker = await getWorker(args.lang ?? "eng");
        const { data } = await worker.recognize(args.imagePath);
        const minConf = args.minConfidence ?? DEFAULT_MIN_CONFIDENCE;
        const lines = (data.lines ?? [])
          .filter(l => (l.confidence ?? 0) >= minConf && (l.text ?? "").trim().length > 0)
          .map(l => ({
            text: l.text.trim(),
            bbox: [l.bbox.x0, l.bbox.y0, l.bbox.x1 - l.bbox.x0, l.bbox.y1 - l.bbox.y0],
            confidence: +l.confidence.toFixed(1),
          }))
          .sort((a, b) => a.bbox[1] - b.bbox[1] || a.bbox[0] - b.bbox[0]);
        return {
          content: [argText({
            path: args.imagePath,
            lang: args.lang ?? "eng",
            lineCount: lines.length,
            lines,
          })],
        };
      }

      case "vision_extract_ui_elements": {
        await validateImage(args.imagePath);
        const detected = await detectUIElements(args.imagePath);
        let elements = detected.elements;
        if (args.includeText !== false) {
          const worker = await getWorker(args.lang ?? "eng");
          const { data } = await worker.recognize(args.imagePath);
          const lines = (data.lines ?? []).filter(l => (l.text ?? "").trim().length > 0);
          elements = elements.map(el => {
            const [ex, ey, ew, eh] = el.bbox;
            const x2 = ex + ew, y2 = ey + eh;
            const overlappingLines = lines.filter(l => {
              const cx = (l.bbox.x0 + l.bbox.x1) / 2;
              const cy = (l.bbox.y0 + l.bbox.y1) / 2;
              return cx >= ex && cx <= x2 && cy >= ey && cy <= y2;
            });
            const text = overlappingLines.map(l => l.text.trim()).join(" ").trim();
            return text ? { ...el, text } : el;
          });
        }
        return {
          content: [argText({
            path: args.imagePath,
            gridCols: detected.gridCols,
            gridRows: detected.gridRows,
            cellWidth: detected.cellW,
            cellHeight: detected.cellH,
            elementCount: elements.length,
            elements,
            note: "Heuristic detector. Verify with vision_ocr_layout or a vision LLM before acting.",
          })],
        };
      }

      case "vision_find_text": {
        await validateImage(args.imagePath);
        const worker = await getWorker(args.lang ?? "eng");
        const { data } = await worker.recognize(args.imagePath);
        const minConf = args.minConfidence ?? DEFAULT_MIN_CONFIDENCE;
        const needle = args.caseSensitive ? args.query : args.query.toLowerCase();
        const matches = [];
        for (const line of data.lines ?? []) {
          if ((line.confidence ?? 0) < minConf) continue;
          const hay = args.caseSensitive ? line.text : (line.text ?? "").toLowerCase();
          if (hay.includes(needle)) {
            matches.push({
              text: line.text.trim(),
              bbox: [line.bbox.x0, line.bbox.y0, line.bbox.x1 - line.bbox.x0, line.bbox.y1 - line.bbox.y0],
              confidence: +line.confidence.toFixed(1),
            });
          }
          // Also scan words for sub-line matches (tighter bbox).
          for (const word of line.words ?? []) {
            const hayW = args.caseSensitive ? word.text : (word.text ?? "").toLowerCase();
            if (hayW && hayW.includes(needle) && needle.length <= hayW.length) {
              matches.push({
                text: word.text.trim(),
                bbox: [word.bbox.x0, word.bbox.y0, word.bbox.x1 - word.bbox.x0, word.bbox.y1 - word.bbox.y0],
                confidence: +(word.confidence ?? line.confidence).toFixed(1),
                scope: "word",
              });
            }
          }
        }
        return {
          content: [argText({
            path: args.imagePath,
            query: args.query,
            matchCount: matches.length,
            matches,
          })],
        };
      }

      case "vision_diff": {
        const { meta: metaA } = await validateImage(args.beforePath);
        const { meta: metaB } = await validateImage(args.afterPath);
        if (metaA.width !== metaB.width || metaA.height !== metaB.height) {
          return errText(`Dimension mismatch: before=${metaA.width}x${metaA.height}, after=${metaB.width}x${metaB.height}`);
        }
        const a = await loadPng(args.beforePath);
        const b = await loadPng(args.afterPath);
        const diffBuf = Buffer.alloc(a.data.length);
        const opts = { threshold: args.threshold ?? 0.1, includeAA: args.includeAA ?? false };
        const changed = pixelmatch(a.data, b.data, diffBuf, a.width, a.height, opts);
        const total = a.width * a.height;
        // Compute bbox of differences by walking the diff buffer.
        let minX = a.width, minY = a.height, maxX = -1, maxY = -1;
        for (let y = 0; y < a.height; y++) {
          for (let x = 0; x < a.width; x++) {
            const idx = (y * a.width + x) * 4;
            // pixelmatch paints diffs in red on a faded background; a true diff pixel
            // has non-zero R plus low B. Simpler: any pixel where the diff differs
            // from the faded-source grey.
            const r = diffBuf[idx], g = diffBuf[idx + 1], bl = diffBuf[idx + 2];
            if (r > 200 && g < 100 && bl < 100) {
              if (x < minX) minX = x;
              if (y < minY) minY = y;
              if (x > maxX) maxX = x;
              if (y > maxY) maxY = y;
            }
          }
        }
        const bbox = (maxX < 0) ? null : [minX, minY, maxX - minX + 1, maxY - minY + 1];
        let diffWritten = null;
        if (args.outputPath) {
          await writePng({ data: diffBuf, width: a.width, height: a.height }, args.outputPath);
          diffWritten = args.outputPath;
        }
        return {
          content: [argText({
            width: a.width,
            height: a.height,
            totalPixels: total,
            changedPixels: changed,
            percentChanged: +(changed / total * 100).toFixed(4),
            diffBbox: bbox,
            diffImagePath: diffWritten,
            threshold: opts.threshold,
            includeAA: opts.includeAA,
          })],
        };
      }

      case "vision_crop_region": {
        const { meta } = await validateImage(args.imagePath);
        const [x, y, w, h] = clampBbox(args.bbox, meta.width, meta.height);
        await ensureDir(args.outputPath);
        await sharp(args.imagePath)
          .extract({ left: x, top: y, width: w, height: h })
          .toFile(args.outputPath);
        const stat = await fs.stat(args.outputPath);
        return {
          content: [argText({
            outputPath: args.outputPath,
            bbox: [x, y, w, h],
            bytes: stat.size,
          })],
        };
      }

      case "vision_tile": {
        const { meta } = await validateImage(args.imagePath);
        const rows = Math.max(1, Math.floor(args.rows));
        const cols = Math.max(1, Math.floor(args.cols));
        if (rows > 64 || cols > 64) return errText(`Tile grid too large (max 64x64): ${rows}x${cols}`);
        const tileW = Math.floor(meta.width / cols);
        const tileH = Math.floor(meta.height / rows);
        if (tileW < 1 || tileH < 1) return errText(`Tile size collapses to 0: ${tileW}x${tileH}`);
        await fs.mkdir(args.outputDir, { recursive: true });
        const base = args.basename ?? path.basename(args.imagePath, path.extname(args.imagePath));
        const tiles = [];
        for (let r = 0; r < rows; r++) {
          for (let c = 0; c < cols; c++) {
            const x = c * tileW;
            const y = r * tileH;
            // Last column/row absorbs remainder so no pixels are dropped.
            const w = (c === cols - 1) ? meta.width - x : tileW;
            const h = (r === rows - 1) ? meta.height - y : tileH;
            const outPath = path.join(args.outputDir, `${base}_r${r}_c${c}.png`);
            await sharp(args.imagePath)
              .extract({ left: x, top: y, width: w, height: h })
              .png()
              .toFile(outPath);
            tiles.push({ row: r, col: c, bbox: [x, y, w, h], path: outPath });
          }
        }
        return {
          content: [argText({
            source: args.imagePath,
            rows, cols,
            tileCount: tiles.length,
            tiles,
          })],
        };
      }

      case "vision_mask_region": {
        const { meta } = await validateImage(args.imagePath);
        const [x, y, w, h] = clampBbox(args.bbox, meta.width, meta.height);
        const { r, g, b } = hexToRgb(args.color ?? "#000000");
        const overlay = await sharp({
          create: { width: w, height: h, channels: 4, background: { r, g, b, alpha: 1 } },
        }).png().toBuffer();
        await ensureDir(args.outputPath);
        await sharp(args.imagePath)
          .composite([{ input: overlay, left: x, top: y }])
          .toFile(args.outputPath);
        return {
          content: [argText({
            outputPath: args.outputPath,
            maskedBbox: [x, y, w, h],
            color: args.color ?? "#000000",
          })],
        };
      }

      case "vision_contrast_check": {
        const { meta } = await validateImage(args.imagePath);
        const [x, y, w, h] = clampBbox(args.bbox, meta.width, meta.height);
        const { data, info } = await sharp(args.imagePath)
          .extract({ left: x, top: y, width: w, height: h })
          .ensureAlpha()
          .raw()
          .toBuffer({ resolveWithObject: true });
        const palette = quantizePalette(data, info.channels, 1);
        if (palette.length === 0) return errText("Region contained no opaque pixels");
        const bg = { r: palette[0].rgb[0], g: palette[0].rgb[1], b: palette[0].rgb[2] };
        const fg = hexToRgb(args.referenceColor);
        const ratio = contrastRatio(bg, fg);
        return {
          content: [argText({
            bbox: [x, y, w, h],
            backgroundColor: palette[0].hex,
            referenceColor: args.referenceColor.startsWith("#") ? args.referenceColor.toUpperCase() : `#${args.referenceColor.toUpperCase()}`,
            contrastRatio: +ratio.toFixed(3),
            wcag: {
              AANormal: ratio >= 4.5,       // normal text, WCAG AA
              AALarge: ratio >= 3.0,        // large text (>= 18pt or 14pt bold), WCAG AA
              AAANormal: ratio >= 7.0,      // normal text, WCAG AAA
              AAALarge: ratio >= 4.5,       // large text, WCAG AAA
            },
          })],
        };
      }

      case "vision_extract_colors": {
        const { meta } = await validateImage(args.imagePath);
        let pipeline = sharp(args.imagePath).ensureAlpha();
        if (args.bbox) {
          const [x, y, w, h] = clampBbox(args.bbox, meta.width, meta.height);
          pipeline = pipeline.extract({ left: x, top: y, width: w, height: h });
        }
        const { data, info } = await pipeline.raw().toBuffer({ resolveWithObject: true });
        const palette = quantizePalette(data, info.channels, args.topN ?? 5);
        return {
          content: [argText({
            path: args.imagePath,
            bbox: args.bbox ?? null,
            colors: palette,
          })],
        };
      }

      case "vision_compare_ui_states": {
        const { meta: metaA } = await validateImage(args.beforePath);
        const { meta: metaB } = await validateImage(args.afterPath);
        if (metaA.width !== metaB.width || metaA.height !== metaB.height) {
          return errText(`Dimension mismatch: before=${metaA.width}x${metaA.height}, after=${metaB.width}x${metaB.height}`);
        }
        const tolerance = Math.max(0, args.pixelTolerance ?? 0);
        const threshold = args.threshold ?? 0.1;
        const results = [];
        for (const el of args.elements ?? []) {
          const [x, y, w, h] = clampBbox(el.bbox, metaA.width, metaA.height);
          const beforeRegion = await sharp(args.beforePath)
            .extract({ left: x, top: y, width: w, height: h })
            .ensureAlpha().raw().toBuffer({ resolveWithObject: true });
          const afterRegion = await sharp(args.afterPath)
            .extract({ left: x, top: y, width: w, height: h })
            .ensureAlpha().raw().toBuffer({ resolveWithObject: true });
          const diffBuf = Buffer.alloc(beforeRegion.data.length);
          const changed = pixelmatch(
            beforeRegion.data, afterRegion.data, diffBuf,
            beforeRegion.info.width, beforeRegion.info.height,
            { threshold, includeAA: false },
          );
          const total = w * h;
          results.push({
            id: el.id,
            bbox: [x, y, w, h],
            changedPixels: changed,
            totalPixels: total,
            percentChanged: +(changed / total * 100).toFixed(4),
            changed: changed > tolerance,
          });
        }
        return {
          content: [argText({
            elementCount: results.length,
            changedCount: results.filter(r => r.changed).length,
            results,
            threshold,
            pixelTolerance: tolerance,
          })],
        };
      }

      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

// Terminate tesseract workers cleanly when the MCP transport closes.
for (const sig of ["SIGINT", "SIGTERM"]) {
  process.on(sig, async () => {
    await shutdownWorkers();
    process.exit(0);
  });
}

const transport = new StdioServerTransport();
await server.connect(transport);
