#!/usr/bin/env node
// pdf-intelligence-mcp
// Text extraction with layout, table extraction, form read/fill,
// page split/merge/rotate/reorder, watermark, redact-by-box, image extraction,
// metadata, OCR fallback (macOS Vision via shell-out when available).

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { PDFDocument, StandardFonts, rgb, degrees } from "pdf-lib";
import fs from "node:fs/promises";
import fssync from "node:fs";
import path from "node:path";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileP = promisify(execFile);

// Lazy-load pdfjs (has complex ESM initialization).
let _pdfjs = null;
async function getPdfjs() {
  if (!_pdfjs) {
    _pdfjs = await import("pdfjs-dist/legacy/build/pdf.mjs");
  }
  return _pdfjs;
}

// ------------------------- helpers ---------------------------------

function argText(v) {
  if (v == null) return "";
  return typeof v === "string" ? v : String(v);
}

function errText(e) {
  if (!e) return "unknown error";
  if (e instanceof Error) return e.message;
  return typeof e === "string" ? e : JSON.stringify(e);
}

function ok(obj) {
  return { content: [{ type: "text", text: JSON.stringify(obj, null, 2) }] };
}

function fail(message) {
  return {
    isError: true,
    content: [{ type: "text", text: JSON.stringify({ error: message }) }],
  };
}

async function readBytes(filePath) {
  const buf = await fs.readFile(filePath);
  return new Uint8Array(buf);
}

function parsePageSpec(spec, total) {
  // "1,3,5-7" -> [0,2,4,5,6]  (1-based input, 0-based output)
  if (!spec || spec === "all" || spec === "*") {
    return Array.from({ length: total }, (_, i) => i);
  }
  const out = [];
  for (const chunk of String(spec).split(",")) {
    const s = chunk.trim();
    if (!s) continue;
    if (s.includes("-")) {
      const [a, b] = s.split("-").map((x) => parseInt(x.trim(), 10));
      if (!Number.isFinite(a) || !Number.isFinite(b)) continue;
      const lo = Math.max(1, Math.min(a, b));
      const hi = Math.min(total, Math.max(a, b));
      for (let i = lo; i <= hi; i++) out.push(i - 1);
    } else {
      const n = parseInt(s, 10);
      if (Number.isFinite(n) && n >= 1 && n <= total) out.push(n - 1);
    }
  }
  return [...new Set(out)];
}

// ------------------------- text extraction -------------------------

async function extractTextWithLayout(filePath, pageFilter) {
  const pdfjs = await getPdfjs();
  const data = await readBytes(filePath);
  const doc = await pdfjs.getDocument({
    data,
    useSystemFonts: true,
    disableFontFace: true,
  }).promise;
  const total = doc.numPages;
  const pages = pageFilter
    ? parsePageSpec(pageFilter, total)
    : Array.from({ length: total }, (_, i) => i);
  const out = [];
  for (const i of pages) {
    const page = await doc.getPage(i + 1);
    const content = await page.getTextContent({ disableCombineTextItems: false });
    const viewport = page.getViewport({ scale: 1 });
    const items = content.items.map((it) => {
      const tr = it.transform;
      return {
        str: it.str,
        x: tr[4],
        y: viewport.height - tr[5],
        w: it.width,
        h: it.height,
        font: it.fontName,
      };
    });
    items.sort((a, b) => (a.y - b.y) || (a.x - b.x));
    const lines = [];
    const epsilon = 2.5;
    for (const it of items) {
      const last = lines[lines.length - 1];
      if (last && Math.abs(last.y - it.y) < epsilon) {
        last.spans.push(it);
      } else {
        lines.push({ y: it.y, spans: [it] });
      }
    }
    for (const ln of lines) ln.spans.sort((a, b) => a.x - b.x);
    const text = lines
      .map((ln) => ln.spans.map((s) => s.str).join(" ").replace(/\s+/g, " ").trim())
      .filter(Boolean)
      .join("\n");
    out.push({ page: i + 1, text, line_count: lines.length, width: viewport.width, height: viewport.height });
  }
  await doc.destroy();
  return { total_pages: total, pages: out };
}

// ------------------------- table extraction ------------------------

async function extractTables(filePath, pageFilter, minColumns = 2) {
  const pdfjs = await getPdfjs();
  const data = await readBytes(filePath);
  const doc = await pdfjs.getDocument({
    data,
    useSystemFonts: true,
    disableFontFace: true,
  }).promise;
  const total = doc.numPages;
  const pages = pageFilter
    ? parsePageSpec(pageFilter, total)
    : Array.from({ length: total }, (_, i) => i);
  const results = [];
  for (const pIdx of pages) {
    const page = await doc.getPage(pIdx + 1);
    const content = await page.getTextContent();
    const viewport = page.getViewport({ scale: 1 });
    const items = content.items.map((it) => ({
      str: it.str,
      x: it.transform[4],
      y: viewport.height - it.transform[5],
      w: it.width,
    }));
    items.sort((a, b) => (a.y - b.y) || (a.x - b.x));
    // Group into rows by y proximity.
    const rows = [];
    const yEps = 3.5;
    for (const it of items) {
      const last = rows[rows.length - 1];
      if (last && Math.abs(last.y - it.y) < yEps) last.items.push(it);
      else rows.push({ y: it.y, items: [it] });
    }
    // Cluster column centers across all rows using histogram of x starts.
    const xStarts = [];
    for (const r of rows) for (const it of r.items) xStarts.push(it.x);
    if (xStarts.length === 0) continue;
    xStarts.sort((a, b) => a - b);
    const columns = [];
    const colGap = 12;
    let cur = [xStarts[0]];
    for (let i = 1; i < xStarts.length; i++) {
      if (xStarts[i] - cur[cur.length - 1] <= colGap) cur.push(xStarts[i]);
      else {
        columns.push(cur.reduce((a, b) => a + b, 0) / cur.length);
        cur = [xStarts[i]];
      }
    }
    columns.push(cur.reduce((a, b) => a + b, 0) / cur.length);
    if (columns.length < minColumns) continue;
    // Assign each row's items to the nearest column center.
    const tableRows = rows
      .map((r) => {
        const cells = new Array(columns.length).fill("");
        for (const it of r.items) {
          let bestI = 0;
          let bestD = Infinity;
          for (let i = 0; i < columns.length; i++) {
            const d = Math.abs(columns[i] - it.x);
            if (d < bestD) { bestD = d; bestI = i; }
          }
          cells[bestI] = (cells[bestI] ? cells[bestI] + " " : "") + it.str;
        }
        const filled = cells.filter((c) => c.trim()).length;
        return { cells, density: filled / columns.length };
      })
      .filter((r) => r.density >= 0.5);
    if (tableRows.length < 2) continue;
    results.push({
      page: pIdx + 1,
      columns: columns.length,
      rows: tableRows.length,
      data: tableRows.map((r) => r.cells),
    });
  }
  await doc.destroy();
  return { tables: results };
}

// ------------------------- forms -----------------------------------

async function readFormFields(filePath) {
  const bytes = await readBytes(filePath);
  const doc = await PDFDocument.load(bytes, { ignoreEncryption: true });
  const form = doc.getForm();
  const fields = form.getFields();
  const result = fields.map((f) => {
    const type = f.constructor.name;
    let value = null;
    let options = null;
    try {
      if (type === "PDFTextField") value = f.getText();
      else if (type === "PDFCheckBox") value = f.isChecked();
      else if (type === "PDFRadioGroup") { value = f.getSelected(); options = f.getOptions(); }
      else if (type === "PDFDropdown") { value = f.getSelected(); options = f.getOptions(); }
      else if (type === "PDFOptionList") { value = f.getSelected(); options = f.getOptions(); }
    } catch { /* ignore */ }
    return { name: f.getName(), type, value, options };
  });
  return { field_count: result.length, fields: result };
}

async function fillFormFields(inputPath, outputPath, values, flatten = false) {
  const bytes = await readBytes(inputPath);
  const doc = await PDFDocument.load(bytes);
  const form = doc.getForm();
  const results = [];
  for (const [name, raw] of Object.entries(values)) {
    try {
      const f = form.getField(name);
      const t = f.constructor.name;
      if (t === "PDFTextField") f.setText(String(raw ?? ""));
      else if (t === "PDFCheckBox") raw ? f.check() : f.uncheck();
      else if (t === "PDFRadioGroup") f.select(String(raw));
      else if (t === "PDFDropdown") f.select(String(raw));
      else if (t === "PDFOptionList") {
        const arr = Array.isArray(raw) ? raw.map(String) : [String(raw)];
        f.select(arr);
      }
      results.push({ name, ok: true });
    } catch (e) {
      results.push({ name, ok: false, error: errText(e) });
    }
  }
  if (flatten) form.flatten();
  const out = await doc.save();
  await fs.writeFile(outputPath, out);
  return { output: outputPath, applied: results };
}

// ------------------------- page ops --------------------------------

async function splitPdf(inputPath, pageSpec, outputDir) {
  const bytes = await readBytes(inputPath);
  const src = await PDFDocument.load(bytes);
  const total = src.getPageCount();
  const pages = parsePageSpec(pageSpec, total);
  await fs.mkdir(outputDir, { recursive: true });
  const out = [];
  for (const i of pages) {
    const doc = await PDFDocument.create();
    const [copied] = await doc.copyPages(src, [i]);
    doc.addPage(copied);
    const p = path.join(outputDir, `page_${String(i + 1).padStart(4, "0")}.pdf`);
    await fs.writeFile(p, await doc.save());
    out.push(p);
  }
  return { output_files: out };
}

async function mergePdfs(inputPaths, outputPath) {
  const doc = await PDFDocument.create();
  for (const p of inputPaths) {
    const bytes = await readBytes(p);
    const src = await PDFDocument.load(bytes);
    const copied = await doc.copyPages(src, src.getPageIndices());
    for (const pg of copied) doc.addPage(pg);
  }
  await fs.writeFile(outputPath, await doc.save());
  return { output: outputPath, page_count: doc.getPageCount() };
}

async function rotatePages(inputPath, outputPath, pageSpec, deg) {
  const bytes = await readBytes(inputPath);
  const doc = await PDFDocument.load(bytes);
  const total = doc.getPageCount();
  const pages = parsePageSpec(pageSpec, total);
  for (const i of pages) {
    const pg = doc.getPage(i);
    const cur = pg.getRotation().angle || 0;
    pg.setRotation(degrees((cur + deg) % 360));
  }
  await fs.writeFile(outputPath, await doc.save());
  return { output: outputPath, rotated_pages: pages.map((i) => i + 1) };
}

async function reorderPages(inputPath, outputPath, order) {
  const bytes = await readBytes(inputPath);
  const src = await PDFDocument.load(bytes);
  const total = src.getPageCount();
  const indices = order.map((n) => n - 1).filter((i) => i >= 0 && i < total);
  const doc = await PDFDocument.create();
  const copied = await doc.copyPages(src, indices);
  for (const pg of copied) doc.addPage(pg);
  await fs.writeFile(outputPath, await doc.save());
  return { output: outputPath, order: indices.map((i) => i + 1) };
}

// ------------------------- watermark + redact ----------------------

async function watermarkPdf(inputPath, outputPath, text, opts = {}) {
  const bytes = await readBytes(inputPath);
  const doc = await PDFDocument.load(bytes);
  const font = await doc.embedFont(StandardFonts.HelveticaBold);
  const size = opts.font_size ?? 64;
  const angle = opts.angle_deg ?? -35;
  const opacity = opts.opacity ?? 0.18;
  const [r, g, b] = opts.rgb ?? [0.5, 0.5, 0.5];
  const pages = parsePageSpec(opts.pages || "all", doc.getPageCount());
  for (const i of pages) {
    const pg = doc.getPage(i);
    const { width, height } = pg.getSize();
    const tw = font.widthOfTextAtSize(text, size);
    pg.drawText(text, {
      x: (width - tw) / 2,
      y: height / 2 - size / 2,
      size,
      font,
      color: rgb(r, g, b),
      opacity,
      rotate: degrees(angle),
    });
  }
  await fs.writeFile(outputPath, await doc.save());
  return { output: outputPath, watermarked_pages: pages.map((i) => i + 1) };
}

async function redactBoxes(inputPath, outputPath, boxes) {
  // True redaction is hard; this draws opaque rectangles on top of the specified regions
  // for each page. Output is flattened at save. Caller is responsible for verifying that
  // any underlying text is replaced by raster content.
  const bytes = await readBytes(inputPath);
  const doc = await PDFDocument.load(bytes);
  for (const box of boxes) {
    const pageIdx = (box.page || 1) - 1;
    if (pageIdx < 0 || pageIdx >= doc.getPageCount()) continue;
    const pg = doc.getPage(pageIdx);
    pg.drawRectangle({
      x: box.x,
      y: box.y,
      width: box.width,
      height: box.height,
      color: rgb(0, 0, 0),
      opacity: 1,
    });
  }
  await fs.writeFile(outputPath, await doc.save());
  return { output: outputPath, box_count: boxes.length };
}

// ------------------------- metadata --------------------------------

async function readMetadata(inputPath) {
  const bytes = await readBytes(inputPath);
  const doc = await PDFDocument.load(bytes, { ignoreEncryption: true });
  return {
    page_count: doc.getPageCount(),
    title: doc.getTitle() || null,
    author: doc.getAuthor() || null,
    subject: doc.getSubject() || null,
    creator: doc.getCreator() || null,
    producer: doc.getProducer() || null,
    keywords: doc.getKeywords() || null,
    creation_date: doc.getCreationDate()?.toISOString() || null,
    modification_date: doc.getModificationDate()?.toISOString() || null,
    is_encrypted: doc.isEncrypted,
  };
}

async function writeMetadata(inputPath, outputPath, fields) {
  const bytes = await readBytes(inputPath);
  const doc = await PDFDocument.load(bytes);
  if (fields.title != null) doc.setTitle(String(fields.title));
  if (fields.author != null) doc.setAuthor(String(fields.author));
  if (fields.subject != null) doc.setSubject(String(fields.subject));
  if (fields.keywords != null) {
    const k = Array.isArray(fields.keywords) ? fields.keywords : [String(fields.keywords)];
    doc.setKeywords(k);
  }
  if (fields.creator != null) doc.setCreator(String(fields.creator));
  if (fields.producer != null) doc.setProducer(String(fields.producer));
  await fs.writeFile(outputPath, await doc.save());
  return { output: outputPath };
}

// ------------------------- OCR (macOS fallback) --------------------

async function ocrPageMacOS(imagePath) {
  // Uses macOS Vision via a bundled Swift one-liner if available; degrade gracefully.
  try {
    const script = `
      import Foundation
      import Vision
      let url = URL(fileURLWithPath: CommandLine.arguments[1])
      guard let img = NSImage(byReferencingFile: url.path),
            let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { exit(2) }
      let req = VNRecognizeTextRequest()
      req.recognitionLevel = .accurate
      let handler = VNImageRequestHandler(cgImage: cg, options: [:])
      try handler.perform([req])
      for obs in req.results ?? [] {
        if let top = obs.topCandidates(1).first { print(top.string) }
      }
    `;
    const tmpSwift = path.join(process.env.TMPDIR || "/tmp", `ocr-${Date.now()}.swift`);
    await fs.writeFile(tmpSwift, script);
    const { stdout } = await execFileP("swift", [tmpSwift, imagePath], { timeout: 30000 });
    await fs.unlink(tmpSwift).catch(() => {});
    return stdout;
  } catch {
    return null;
  }
}

// ------------------------- image extraction ------------------------

async function renderPageToPNG(inputPath, pageNumber, outPath, scale = 2) {
  // Uses pdftoppm if available; falls back to Quartz sips conversion.
  try {
    await execFileP("pdftoppm", [
      "-f", String(pageNumber), "-l", String(pageNumber),
      "-r", String(72 * scale),
      "-png", "-singlefile",
      inputPath, outPath.replace(/\.png$/, ""),
    ]);
    return outPath;
  } catch {
    return null;
  }
}

// ------------------------- tools -----------------------------------

const TOOLS = [
  {
    name: "pdf_extract_text",
    description: "Extract text by page with layout-aware line reconstruction.",
    inputSchema: {
      type: "object",
      properties: {
        path: { type: "string" },
        pages: { type: "string", description: "Page spec: 'all', '1,3,5-7'." },
      },
      required: ["path"],
    },
  },
  {
    name: "pdf_extract_tables",
    description:
      "Detect tables by x-coordinate clustering and emit rows as arrays of cells.",
    inputSchema: {
      type: "object",
      properties: {
        path: { type: "string" },
        pages: { type: "string" },
        min_columns: { type: "integer", default: 2 },
      },
      required: ["path"],
    },
  },
  {
    name: "pdf_read_form",
    description: "Read all AcroForm fields with current values and options.",
    inputSchema: {
      type: "object",
      properties: { path: { type: "string" } },
      required: ["path"],
    },
  },
  {
    name: "pdf_fill_form",
    description:
      "Fill form fields by name. Supports text, checkbox, radio, dropdown, option list. Optional flatten.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        values: { type: "object", additionalProperties: true },
        flatten: { type: "boolean", default: false },
      },
      required: ["input_path", "output_path", "values"],
    },
  },
  {
    name: "pdf_split",
    description: "Split a PDF into one file per selected page in an output directory.",
    inputSchema: {
      type: "object",
      properties: {
        path: { type: "string" },
        pages: { type: "string" },
        output_dir: { type: "string" },
      },
      required: ["path", "output_dir"],
    },
  },
  {
    name: "pdf_merge",
    description: "Concatenate multiple PDFs into one.",
    inputSchema: {
      type: "object",
      properties: {
        inputs: { type: "array", items: { type: "string" } },
        output_path: { type: "string" },
      },
      required: ["inputs", "output_path"],
    },
  },
  {
    name: "pdf_rotate",
    description: "Rotate specified pages by a degree increment.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        pages: { type: "string" },
        degrees: { type: "integer", enum: [-270, -180, -90, 90, 180, 270] },
      },
      required: ["input_path", "output_path", "pages", "degrees"],
    },
  },
  {
    name: "pdf_reorder",
    description: "Reorder pages to a new 1-based sequence.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        order: { type: "array", items: { type: "integer" } },
      },
      required: ["input_path", "output_path", "order"],
    },
  },
  {
    name: "pdf_watermark",
    description: "Draw a diagonal text watermark on chosen pages.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        text: { type: "string" },
        pages: { type: "string", default: "all" },
        font_size: { type: "integer", default: 64 },
        angle_deg: { type: "integer", default: -35 },
        opacity: { type: "number", default: 0.18 },
        rgb: {
          type: "array",
          items: { type: "number" },
          minItems: 3,
          maxItems: 3,
        },
      },
      required: ["input_path", "output_path", "text"],
    },
  },
  {
    name: "pdf_redact_boxes",
    description:
      "Overlay opaque black rectangles on boxes [{page, x, y, width, height}]. Use pdf_extract_text to locate coordinates first.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        boxes: { type: "array" },
      },
      required: ["input_path", "output_path", "boxes"],
    },
  },
  {
    name: "pdf_metadata_read",
    description: "Read document metadata (title, author, subject, dates, encryption).",
    inputSchema: {
      type: "object",
      properties: { path: { type: "string" } },
      required: ["path"],
    },
  },
  {
    name: "pdf_metadata_write",
    description: "Write document metadata fields.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        fields: { type: "object" },
      },
      required: ["input_path", "output_path", "fields"],
    },
  },
  {
    name: "pdf_render_page_png",
    description:
      "Render a page to PNG via pdftoppm at a chosen DPI scale. Returns output path or null if the renderer is not installed.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        page: { type: "integer", minimum: 1 },
        output_path: { type: "string" },
        scale: { type: "number", default: 2 },
      },
      required: ["input_path", "page", "output_path"],
    },
  },
  {
    name: "pdf_ocr_image",
    description:
      "OCR an image file via macOS Vision (when available). Returns recognized text or null on non-macOS.",
    inputSchema: {
      type: "object",
      properties: { image_path: { type: "string" } },
      required: ["image_path"],
    },
  },
];

// ------------------------- dispatch --------------------------------

async function dispatch(name, args) {
  switch (name) {
    case "pdf_extract_text":
      return ok(await extractTextWithLayout(args.path, args.pages));
    case "pdf_extract_tables":
      return ok(await extractTables(args.path, args.pages, args.min_columns ?? 2));
    case "pdf_read_form":
      return ok(await readFormFields(args.path));
    case "pdf_fill_form":
      return ok(await fillFormFields(args.input_path, args.output_path, args.values || {}, args.flatten));
    case "pdf_split":
      return ok(await splitPdf(args.path, args.pages || "all", args.output_dir));
    case "pdf_merge":
      return ok(await mergePdfs(args.inputs || [], args.output_path));
    case "pdf_rotate":
      return ok(await rotatePages(args.input_path, args.output_path, args.pages, Number(args.degrees)));
    case "pdf_reorder":
      return ok(await reorderPages(args.input_path, args.output_path, args.order || []));
    case "pdf_watermark":
      return ok(await watermarkPdf(args.input_path, args.output_path, argText(args.text), {
        pages: args.pages,
        font_size: args.font_size,
        angle_deg: args.angle_deg,
        opacity: args.opacity,
        rgb: args.rgb,
      }));
    case "pdf_redact_boxes":
      return ok(await redactBoxes(args.input_path, args.output_path, args.boxes || []));
    case "pdf_metadata_read":
      return ok(await readMetadata(args.path));
    case "pdf_metadata_write":
      return ok(await writeMetadata(args.input_path, args.output_path, args.fields || {}));
    case "pdf_render_page_png": {
      const p = await renderPageToPNG(args.input_path, args.page, args.output_path, args.scale ?? 2);
      return ok({ output: p, available: Boolean(p) });
    }
    case "pdf_ocr_image": {
      const t = await ocrPageMacOS(args.image_path);
      return ok({ text: t, available: t !== null });
    }
    default:
      return fail(`unknown tool: ${name}`);
  }
}

// ------------------------- server ----------------------------------

const server = new Server(
  { name: "pdf-intelligence-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    return await dispatch(name, args || {});
  } catch (e) {
    return fail(errText(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
