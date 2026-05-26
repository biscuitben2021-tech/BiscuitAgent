#!/usr/bin/env node
// data-cleaner-mcp — tabular data cleaning server
// Tools: schema inference, type coercion, fuzzy dedup, outlier detection,
// missing-value imputation, string normalization, validation DSL, profiling,
// format auto-repair for CSV / JSONL / XLSX.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  ListToolsRequestSchema,
  CallToolRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { parse as csvParse } from "csv-parse/sync";
import { stringify as csvStringify } from "csv-stringify/sync";
import ExcelJS from "exceljs";
import levenshtein from "fast-levenshtein";
import fs from "node:fs";
import path from "node:path";

// ───────────────────────────────────── helpers

const argText = (a, k, d) => (a && typeof a[k] === "string" ? a[k] : d);
const argNum = (a, k, d) => {
  if (!a || a[k] === undefined || a[k] === null) return d;
  const n = Number(a[k]);
  return Number.isFinite(n) ? n : d;
};
const argBool = (a, k, d) => (a && typeof a[k] === "boolean" ? a[k] : d);
const argAny = (a, k, d) => (a && a[k] !== undefined ? a[k] : d);

const jsonOK = (obj) => ({
  content: [{ type: "text", text: JSON.stringify(obj, null, 2) }],
});
const jsonErr = (msg) => ({
  isError: true,
  content: [{ type: "text", text: String(msg) }],
});

function readFileText(p) {
  return fs.readFileSync(p, "utf8");
}
function writeFileText(p, text) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, text, "utf8");
}

// ───────────────────────────────────── format loaders

function autodetectCSVDelim(sample) {
  const cand = [",", ";", "\t", "|"];
  const lines = sample.split(/\r?\n/).filter((l) => l.length).slice(0, 50);
  if (!lines.length) return ",";
  let best = ",";
  let bestScore = Infinity;
  for (const d of cand) {
    const counts = lines.map((l) => (l.match(new RegExp(`\\${d}`, "g")) || []).length);
    const mean = counts.reduce((a, b) => a + b, 0) / counts.length;
    if (mean < 0.5) continue;
    const variance = counts.reduce((a, b) => a + (b - mean) ** 2, 0) / counts.length;
    if (variance < bestScore) {
      bestScore = variance;
      best = d;
    }
  }
  return best;
}

async function loadTable(filePath, opts = {}) {
  const ext = path.extname(filePath).toLowerCase();
  if (ext === ".csv" || ext === ".tsv" || ext === ".txt") {
    const raw = readFileText(filePath);
    const delim = opts.delimiter || autodetectCSVDelim(raw.slice(0, 4096));
    const rows = csvParse(raw, {
      columns: true,
      skip_empty_lines: true,
      relax_column_count: true,
      delimiter: delim,
      trim: false,
    });
    return { rows, columns: rows.length ? Object.keys(rows[0]) : [], format: "csv", delimiter: delim };
  }
  if (ext === ".jsonl" || ext === ".ndjson") {
    const raw = readFileText(filePath);
    const rows = [];
    const colSet = new Set();
    for (const line of raw.split(/\r?\n/)) {
      const s = line.trim();
      if (!s) continue;
      try {
        const obj = JSON.parse(s);
        rows.push(obj);
        for (const k of Object.keys(obj)) colSet.add(k);
      } catch {
        // skip malformed
      }
    }
    return { rows, columns: [...colSet], format: "jsonl" };
  }
  if (ext === ".json") {
    const raw = readFileText(filePath);
    const parsed = JSON.parse(raw);
    const rows = Array.isArray(parsed) ? parsed : [parsed];
    const colSet = new Set();
    for (const r of rows) for (const k of Object.keys(r || {})) colSet.add(k);
    return { rows, columns: [...colSet], format: "json" };
  }
  if (ext === ".xlsx" || ext === ".xlsm") {
    const wb = new ExcelJS.Workbook();
    await wb.xlsx.readFile(filePath);
    const ws = opts.sheet ? wb.getWorksheet(opts.sheet) : wb.worksheets[0];
    if (!ws) throw new Error(`Sheet not found: ${opts.sheet || "first"}`);
    const rows = [];
    let header = [];
    ws.eachRow({ includeEmpty: false }, (r, rowNumber) => {
      const vals = r.values.slice(1).map((v) =>
        v && typeof v === "object" && "result" in v ? v.result : v
      );
      if (rowNumber === 1) header = vals.map((v) => (v == null ? "" : String(v)));
      else {
        const obj = {};
        header.forEach((h, i) => {
          obj[h || `col_${i + 1}`] = vals[i] == null ? "" : vals[i];
        });
        rows.push(obj);
      }
    });
    return { rows, columns: header, format: "xlsx", sheet: ws.name };
  }
  throw new Error(`Unsupported format: ${ext}`);
}

async function saveTable(filePath, rows, columns, opts = {}) {
  const ext = path.extname(filePath).toLowerCase();
  const cols = columns && columns.length ? columns : rows.length ? Object.keys(rows[0]) : [];
  if (ext === ".csv" || ext === ".tsv" || ext === ".txt") {
    const delim = opts.delimiter || (ext === ".tsv" ? "\t" : ",");
    const out = csvStringify(rows, { header: true, columns: cols, delimiter: delim });
    writeFileText(filePath, out);
    return;
  }
  if (ext === ".jsonl" || ext === ".ndjson") {
    const out = rows.map((r) => JSON.stringify(r)).join("\n") + "\n";
    writeFileText(filePath, out);
    return;
  }
  if (ext === ".json") {
    writeFileText(filePath, JSON.stringify(rows, null, 2));
    return;
  }
  if (ext === ".xlsx" || ext === ".xlsm") {
    const wb = new ExcelJS.Workbook();
    const ws = wb.addWorksheet(opts.sheet || "Sheet1");
    ws.addRow(cols);
    for (const r of rows) ws.addRow(cols.map((c) => r[c] ?? ""));
    fs.mkdirSync(path.dirname(filePath), { recursive: true });
    await wb.xlsx.writeFile(filePath);
    return;
  }
  throw new Error(`Unsupported output format: ${ext}`);
}

// ───────────────────────────────────── type inference + coercion

const INT_RE = /^-?\d+$/;
const FLOAT_RE = /^-?(\d+\.\d*|\.\d+|\d+)([eE][+-]?\d+)?$/;
const BOOL_RE = /^(true|false|yes|no|y|n|1|0|t|f)$/i;
const ISO_DATE_RE = /^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?)?$/;
const US_DATE_RE = /^\d{1,2}\/\d{1,2}\/\d{2,4}$/;
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const URL_RE = /^https?:\/\/\S+$/i;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PHONE_RE = /^[+\s]?[\d\s().-]{7,}$/;

function inferCellType(v) {
  if (v === null || v === undefined) return "null";
  if (v === "") return "empty";
  if (typeof v === "boolean") return "bool";
  if (typeof v === "number") return Number.isInteger(v) ? "int" : "float";
  if (v instanceof Date) return "date";
  const s = String(v).trim();
  if (s === "") return "empty";
  if (BOOL_RE.test(s)) return "bool";
  if (INT_RE.test(s)) return "int";
  if (FLOAT_RE.test(s)) return "float";
  if (ISO_DATE_RE.test(s) || US_DATE_RE.test(s)) return "date";
  if (UUID_RE.test(s)) return "uuid";
  if (EMAIL_RE.test(s)) return "email";
  if (URL_RE.test(s)) return "url";
  if (PHONE_RE.test(s) && s.replace(/\D/g, "").length >= 7) return "phone";
  return "string";
}

function inferColumnType(values) {
  const counts = {};
  let nonEmpty = 0;
  for (const v of values) {
    const t = inferCellType(v);
    counts[t] = (counts[t] || 0) + 1;
    if (t !== "null" && t !== "empty") nonEmpty++;
  }
  if (!nonEmpty) return { type: "string", confidence: 0, counts };
  // Promote int → float if any float seen
  const candidates = ["bool", "int", "float", "date", "uuid", "email", "url", "phone", "string"];
  // Coalesce: if int+float both present, pick float; otherwise majority non-string wins.
  const hits = candidates.filter((c) => counts[c]);
  let pick = "string";
  if (hits.length === 1) pick = hits[0];
  else if (hits.includes("int") && hits.includes("float")) pick = "float";
  else {
    const ranked = hits.filter((h) => h !== "string").sort((a, b) => counts[b] - counts[a]);
    if (ranked.length && counts[ranked[0]] / nonEmpty >= 0.8) pick = ranked[0];
  }
  return { type: pick, confidence: (counts[pick] || 0) / nonEmpty, counts };
}

function coerce(v, type) {
  if (v === null || v === undefined || v === "") return null;
  const s = typeof v === "string" ? v.trim() : v;
  switch (type) {
    case "int": {
      const n = Number(s);
      return Number.isFinite(n) ? Math.trunc(n) : null;
    }
    case "float": {
      const n = Number(s);
      return Number.isFinite(n) ? n : null;
    }
    case "bool": {
      if (typeof s === "boolean") return s;
      const t = String(s).toLowerCase();
      if (["true", "yes", "y", "1", "t"].includes(t)) return true;
      if (["false", "no", "n", "0", "f"].includes(t)) return false;
      return null;
    }
    case "date": {
      if (s instanceof Date) return s.toISOString();
      const d = new Date(s);
      return isNaN(d.getTime()) ? null : d.toISOString();
    }
    case "string":
      return String(s);
    default:
      return s;
  }
}

// ───────────────────────────────────── string normalization

function normalizeString(s, opts = {}) {
  if (s === null || s === undefined) return s;
  let out = String(s);
  if (opts.unicode !== false) out = out.normalize(opts.form || "NFC");
  if (opts.trim !== false) out = out.trim();
  if (opts.collapseWhitespace) out = out.replace(/\s+/g, " ");
  if (opts.stripControl) out = out.replace(/[\x00-\x1F\x7F]/g, "");
  if (opts.stripPunct) out = out.replace(/[.,;:!?()[\]{}'"`~]/g, "");
  if (opts.stripDiacritics) out = out.normalize("NFD").replace(/[\u0300-\u036f]/g, "");
  if (opts.case === "lower") out = out.toLowerCase();
  else if (opts.case === "upper") out = out.toUpperCase();
  else if (opts.case === "title")
    out = out.replace(/\w\S*/g, (w) => w[0].toUpperCase() + w.slice(1).toLowerCase());
  return out;
}

// ───────────────────────────────────── imputation + outliers

function mean(arr) {
  return arr.length ? arr.reduce((a, b) => a + b, 0) / arr.length : null;
}
function median(arr) {
  if (!arr.length) return null;
  const s = [...arr].sort((a, b) => a - b);
  const mid = Math.floor(s.length / 2);
  return s.length % 2 ? s[mid] : (s[mid - 1] + s[mid]) / 2;
}
function mode(arr) {
  if (!arr.length) return null;
  const c = new Map();
  for (const v of arr) c.set(v, (c.get(v) || 0) + 1);
  let best = null;
  let bestN = -1;
  for (const [k, n] of c) if (n > bestN) { best = k; bestN = n; }
  return best;
}
function stddev(arr, mu) {
  if (arr.length < 2) return 0;
  return Math.sqrt(arr.reduce((a, b) => a + (b - mu) ** 2, 0) / (arr.length - 1));
}
function quantile(arr, q) {
  if (!arr.length) return null;
  const s = [...arr].sort((a, b) => a - b);
  const pos = (s.length - 1) * q;
  const lo = Math.floor(pos);
  const hi = Math.ceil(pos);
  if (lo === hi) return s[lo];
  return s[lo] + (s[hi] - s[lo]) * (pos - lo);
}

// ───────────────────────────────────── validation DSL

function validateRow(row, rules) {
  const errors = [];
  for (const [col, rule] of Object.entries(rules)) {
    const v = row[col];
    const isEmpty = v === null || v === undefined || v === "";
    if (rule.required && isEmpty) { errors.push(`${col}: required`); continue; }
    if (isEmpty) continue;
    if (rule.type) {
      const coerced = coerce(v, rule.type);
      if (coerced === null) errors.push(`${col}: cannot coerce "${v}" to ${rule.type}`);
    }
    if (rule.regex) {
      const re = rule.regex instanceof RegExp ? rule.regex : new RegExp(rule.regex);
      if (!re.test(String(v))) errors.push(`${col}: regex mismatch`);
    }
    if (rule.enum && !rule.enum.includes(v)) errors.push(`${col}: not in enum`);
    if (rule.min !== undefined && Number(v) < rule.min) errors.push(`${col}: below min ${rule.min}`);
    if (rule.max !== undefined && Number(v) > rule.max) errors.push(`${col}: above max ${rule.max}`);
    if (rule.minLength !== undefined && String(v).length < rule.minLength)
      errors.push(`${col}: shorter than ${rule.minLength}`);
    if (rule.maxLength !== undefined && String(v).length > rule.maxLength)
      errors.push(`${col}: longer than ${rule.maxLength}`);
  }
  return errors;
}

// ───────────────────────────────────── tool catalog

const TOOLS = [
  {
    name: "table_profile",
    description:
      "Profile a CSV / JSONL / JSON / XLSX file: row count, column types with confidence, null rate, distinct count, top values, numeric stats.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string", description: "XLSX sheet name (optional)" },
        sample_rows: { type: "number", default: 10000 },
      },
      required: ["file_path"],
    },
  },
  {
    name: "table_infer_schema",
    description: "Infer a JSON-schema-like column spec from a table.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
      },
      required: ["file_path"],
    },
  },
  {
    name: "table_coerce_types",
    description:
      "Apply a per-column type map and write the result. types: int | float | bool | date | string.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        types: { type: "object", description: "Map column name → target type" },
        null_on_fail: { type: "boolean", default: true },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "types"],
    },
  },
  {
    name: "table_dedup_exact",
    description: "Remove exact-duplicate rows. Optional subset column list.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        columns: { type: "array", items: { type: "string" } },
        keep: { type: "string", enum: ["first", "last"], default: "first" },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path"],
    },
  },
  {
    name: "table_dedup_fuzzy",
    description:
      "Fuzzy deduplicate rows by one or more string columns using Levenshtein similarity. Groups merged into a canonical representative (longest non-empty).",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        columns: { type: "array", items: { type: "string" } },
        threshold: { type: "number", default: 0.85, description: "0.0–1.0; 1.0 = exact" },
        case_insensitive: { type: "boolean", default: true },
        strip_diacritics: { type: "boolean", default: true },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "columns"],
    },
  },
  {
    name: "table_detect_outliers",
    description:
      "Detect numeric outliers per column. Methods: iqr (Tukey 1.5×IQR), zscore (|z| ≥ threshold), modified-zscore (MAD-based).",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        columns: { type: "array", items: { type: "string" } },
        method: { type: "string", enum: ["iqr", "zscore", "modified-zscore"], default: "iqr" },
        threshold: { type: "number", default: 1.5 },
        sheet: { type: "string" },
      },
      required: ["file_path"],
    },
  },
  {
    name: "table_impute_missing",
    description:
      "Fill missing values. Strategies: mean, median, mode, constant, forward-fill, backward-fill.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        strategies: {
          type: "object",
          description:
            "Map column → { strategy: mean|median|mode|constant|ffill|bfill, value?: any }",
        },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "strategies"],
    },
  },
  {
    name: "table_normalize_strings",
    description:
      "Apply string normalization (unicode form, trim, case, punct/diacritic/control-char strip, whitespace collapse) per column.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        columns: { type: "array", items: { type: "string" } },
        options: {
          type: "object",
          description:
            "{ unicode?:bool, form?:'NFC'|'NFD'|'NFKC'|'NFKD', trim?:bool, collapseWhitespace?:bool, stripControl?:bool, stripPunct?:bool, stripDiacritics?:bool, case?:'lower'|'upper'|'title' }",
        },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "columns"],
    },
  },
  {
    name: "table_validate",
    description:
      "Validate rows against a rule DSL. Rules: required, type, regex, enum, min, max, minLength, maxLength. Returns per-row errors.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        rules: { type: "object", description: "Map column → rule object" },
        max_errors: { type: "number", default: 500 },
        sheet: { type: "string" },
      },
      required: ["file_path", "rules"],
    },
  },
  {
    name: "table_find_duplicates_key",
    description:
      "Find rows that violate a uniqueness constraint on one or more key columns. Returns the offending groups.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        key_columns: { type: "array", items: { type: "string" } },
        case_insensitive: { type: "boolean", default: false },
        sheet: { type: "string" },
      },
      required: ["file_path", "key_columns"],
    },
  },
  {
    name: "table_repair_format",
    description:
      "Auto-repair a malformed file: try multiple CSV delimiters, fix BOM, recover partial JSONL lines, rewrite to target format.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path"],
    },
  },
  {
    name: "table_filter",
    description:
      "Filter rows by a JSON predicate: { column, op, value } where op ∈ eq, ne, lt, le, gt, ge, in, nin, contains, regex, is_null, not_null.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        predicates: {
          type: "array",
          items: { type: "object" },
          description:
            "All predicates AND-ed. Use {op:'or', predicates:[...]} for OR groups.",
        },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "predicates"],
    },
  },
  {
    name: "table_rename_columns",
    description: "Rename columns via a { oldName: newName } map.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        rename: { type: "object" },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "rename"],
    },
  },
  {
    name: "table_select_columns",
    description: "Keep or drop named columns.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        columns: { type: "array", items: { type: "string" } },
        mode: { type: "string", enum: ["keep", "drop"], default: "keep" },
        sheet: { type: "string" },
      },
      required: ["input_path", "output_path", "columns"],
    },
  },
  {
    name: "table_convert_format",
    description:
      "Convert between CSV / TSV / JSONL / JSON / XLSX. Preserves rows, applies autodetected delimiter on input.",
    inputSchema: {
      type: "object",
      properties: {
        input_path: { type: "string" },
        output_path: { type: "string" },
        sheet: { type: "string" },
        output_delimiter: { type: "string" },
      },
      required: ["input_path", "output_path"],
    },
  },
];

// ───────────────────────────────────── filter helper

function rowMatches(row, pred) {
  if (pred.op === "or") return (pred.predicates || []).some((p) => rowMatches(row, p));
  if (pred.op === "and") return (pred.predicates || []).every((p) => rowMatches(row, p));
  const v = row[pred.column];
  switch (pred.op) {
    case "eq": return v == pred.value;
    case "ne": return v != pred.value;
    case "lt": return Number(v) < Number(pred.value);
    case "le": return Number(v) <= Number(pred.value);
    case "gt": return Number(v) > Number(pred.value);
    case "ge": return Number(v) >= Number(pred.value);
    case "in": return Array.isArray(pred.value) && pred.value.includes(v);
    case "nin": return Array.isArray(pred.value) && !pred.value.includes(v);
    case "contains": return String(v ?? "").includes(String(pred.value));
    case "regex": return new RegExp(pred.value).test(String(v ?? ""));
    case "is_null": return v === null || v === undefined || v === "";
    case "not_null": return !(v === null || v === undefined || v === "");
    default: return false;
  }
}

// ───────────────────────────────────── tool dispatcher

async function runTool(name, args) {
  args = args || {};
  switch (name) {
    case "table_profile": {
      const fp = argText(args, "file_path");
      if (!fp) throw new Error("file_path required");
      const tbl = await loadTable(fp, { sheet: argText(args, "sheet") });
      const limit = Math.min(tbl.rows.length, argNum(args, "sample_rows", 10000));
      const sample = tbl.rows.slice(0, limit);
      const cols = tbl.columns;
      const colStats = {};
      for (const c of cols) {
        const vals = sample.map((r) => r[c]);
        const nonEmpty = vals.filter((v) => v !== null && v !== undefined && v !== "");
        const info = inferColumnType(vals);
        const distinct = new Set(nonEmpty.map((v) => String(v)));
        const entry = {
          type: info.type,
          type_confidence: Number(info.confidence.toFixed(3)),
          type_breakdown: info.counts,
          null_rate: Number(((vals.length - nonEmpty.length) / Math.max(vals.length, 1)).toFixed(4)),
          distinct_count: distinct.size,
        };
        if (info.type === "int" || info.type === "float") {
          const nums = nonEmpty.map(Number).filter(Number.isFinite);
          if (nums.length) {
            const mu = mean(nums);
            entry.numeric = {
              min: Math.min(...nums),
              max: Math.max(...nums),
              mean: Number(mu.toFixed(6)),
              median: median(nums),
              stddev: Number(stddev(nums, mu).toFixed(6)),
              q1: quantile(nums, 0.25),
              q3: quantile(nums, 0.75),
            };
          }
        } else {
          const counts = new Map();
          for (const v of nonEmpty) counts.set(String(v), (counts.get(String(v)) || 0) + 1);
          entry.top_values = [...counts.entries()]
            .sort((a, b) => b[1] - a[1])
            .slice(0, 5)
            .map(([value, count]) => ({ value, count }));
        }
        colStats[c] = entry;
      }
      return jsonOK({
        file_path: fp,
        format: tbl.format,
        total_rows: tbl.rows.length,
        sampled_rows: sample.length,
        columns: cols,
        column_stats: colStats,
      });
    }

    case "table_infer_schema": {
      const fp = argText(args, "file_path");
      const tbl = await loadTable(fp, { sheet: argText(args, "sheet") });
      const schema = { type: "object", properties: {}, required: [] };
      for (const c of tbl.columns) {
        const vals = tbl.rows.map((r) => r[c]);
        const info = inferColumnType(vals);
        const nonEmpty = vals.filter((v) => v !== null && v !== undefined && v !== "").length;
        const schemaType =
          info.type === "int" ? "integer" :
          info.type === "float" ? "number" :
          info.type === "bool" ? "boolean" :
          "string";
        schema.properties[c] = {
          type: schemaType,
          format:
            info.type === "date" ? "date-time" :
            info.type === "email" ? "email" :
            info.type === "url" ? "uri" :
            info.type === "uuid" ? "uuid" :
            undefined,
        };
        if (nonEmpty === vals.length && vals.length > 0) schema.required.push(c);
      }
      return jsonOK({ schema });
    }

    case "table_coerce_types": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const types = argAny(args, "types", {});
      const nullOnFail = argBool(args, "null_on_fail", true);
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      let coerced = 0;
      let failed = 0;
      const newRows = tbl.rows.map((r) => {
        const nr = { ...r };
        for (const [col, t] of Object.entries(types)) {
          if (!(col in nr)) continue;
          const v = nr[col];
          const out = coerce(v, t);
          if (out === null && v !== null && v !== undefined && v !== "") {
            failed++;
            if (nullOnFail) nr[col] = null;
          } else {
            coerced++;
            nr[col] = out;
          }
        }
        return nr;
      });
      await saveTable(output, newRows, tbl.columns, { sheet: argText(args, "sheet") });
      return jsonOK({ output_path: output, rows: newRows.length, coerced, failed });
    }

    case "table_dedup_exact": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const subset = argAny(args, "columns", null);
      const keep = argText(args, "keep", "first");
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      const cols = subset || tbl.columns;
      const seen = new Map();
      const order = [];
      tbl.rows.forEach((r, i) => {
        const key = cols.map((c) => String(r[c] ?? "")).join("\u241F");
        if (!seen.has(key)) { seen.set(key, i); order.push(key); }
        else if (keep === "last") seen.set(key, i);
      });
      const kept = order.map((k) => tbl.rows[seen.get(k)]);
      await saveTable(output, kept, tbl.columns, { sheet: argText(args, "sheet") });
      return jsonOK({
        output_path: output,
        input_rows: tbl.rows.length,
        output_rows: kept.length,
        duplicates_removed: tbl.rows.length - kept.length,
      });
    }

    case "table_dedup_fuzzy": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const cols = argAny(args, "columns", []);
      const threshold = argNum(args, "threshold", 0.85);
      const ci = argBool(args, "case_insensitive", true);
      const stripDia = argBool(args, "strip_diacritics", true);
      if (!cols.length) return jsonErr("columns array required");
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      const norm = (v) => {
        let s = String(v ?? "");
        if (stripDia) s = s.normalize("NFD").replace(/[\u0300-\u036f]/g, "");
        if (ci) s = s.toLowerCase();
        return s.trim().replace(/\s+/g, " ");
      };
      const keys = tbl.rows.map((r) => cols.map((c) => norm(r[c])).join(" "));
      const parent = keys.map((_, i) => i);
      const find = (i) => (parent[i] === i ? i : (parent[i] = find(parent[i])));
      const union = (a, b) => { const ra = find(a); const rb = find(b); if (ra !== rb) parent[ra] = rb; };
      for (let i = 0; i < keys.length; i++) {
        for (let j = i + 1; j < keys.length; j++) {
          const a = keys[i], b = keys[j];
          if (!a.length || !b.length) continue;
          const maxLen = Math.max(a.length, b.length);
          if (Math.abs(a.length - b.length) / maxLen > 1 - threshold) continue; // prune
          const d = levenshtein.get(a, b);
          const sim = 1 - d / maxLen;
          if (sim >= threshold) union(i, j);
        }
      }
      const groups = new Map();
      for (let i = 0; i < keys.length; i++) {
        const root = find(i);
        if (!groups.has(root)) groups.set(root, []);
        groups.get(root).push(i);
      }
      const kept = [];
      for (const members of groups.values()) {
        // canonical = row with longest non-empty representation in the target columns
        let best = members[0];
        let bestScore = -1;
        for (const m of members) {
          const score = cols.reduce((a, c) => a + String(tbl.rows[m][c] ?? "").length, 0);
          if (score > bestScore) { bestScore = score; best = m; }
        }
        kept.push(tbl.rows[best]);
      }
      await saveTable(output, kept, tbl.columns, { sheet: argText(args, "sheet") });
      return jsonOK({
        output_path: output,
        input_rows: tbl.rows.length,
        output_rows: kept.length,
        groups_merged: tbl.rows.length - kept.length,
        threshold,
      });
    }

    case "table_detect_outliers": {
      const fp = argText(args, "file_path");
      const method = argText(args, "method", "iqr");
      const threshold = argNum(args, "threshold", method === "iqr" ? 1.5 : 3.0);
      const tbl = await loadTable(fp, { sheet: argText(args, "sheet") });
      const columns = argAny(args, "columns", null) || tbl.columns;
      const result = {};
      for (const c of columns) {
        const nums = tbl.rows
          .map((r) => Number(r[c]))
          .filter((n) => Number.isFinite(n));
        if (!nums.length) { result[c] = { method, outliers: [], bounds: null }; continue; }
        let outliers = [];
        let bounds = null;
        if (method === "iqr") {
          const q1 = quantile(nums, 0.25);
          const q3 = quantile(nums, 0.75);
          const iqr = q3 - q1;
          const lo = q1 - threshold * iqr;
          const hi = q3 + threshold * iqr;
          bounds = { lo, hi, q1, q3, iqr };
          outliers = tbl.rows
            .map((r, i) => ({ row: i, value: Number(r[c]) }))
            .filter((x) => Number.isFinite(x.value) && (x.value < lo || x.value > hi));
        } else if (method === "zscore") {
          const mu = mean(nums);
          const sd = stddev(nums, mu);
          bounds = { mean: mu, stddev: sd, threshold };
          if (sd > 0) {
            outliers = tbl.rows
              .map((r, i) => ({ row: i, value: Number(r[c]) }))
              .filter((x) => Number.isFinite(x.value) && Math.abs((x.value - mu) / sd) >= threshold);
          }
        } else if (method === "modified-zscore") {
          const med = median(nums);
          const mad = median(nums.map((n) => Math.abs(n - med)));
          bounds = { median: med, mad, threshold };
          if (mad > 0) {
            outliers = tbl.rows
              .map((r, i) => ({ row: i, value: Number(r[c]) }))
              .filter((x) => Number.isFinite(x.value) && Math.abs((0.6745 * (x.value - med)) / mad) >= threshold);
          }
        }
        result[c] = { method, bounds, outlier_count: outliers.length, outliers: outliers.slice(0, 500) };
      }
      return jsonOK({ file_path: fp, outliers_by_column: result });
    }

    case "table_impute_missing": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const strategies = argAny(args, "strategies", {});
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      const fills = {};
      for (const [col, spec] of Object.entries(strategies)) {
        const vals = tbl.rows.map((r) => r[col]);
        const nonEmpty = vals.filter((v) => v !== null && v !== undefined && v !== "");
        let fill = null;
        switch (spec.strategy) {
          case "mean": {
            const n = nonEmpty.map(Number).filter(Number.isFinite);
            fill = n.length ? mean(n) : null;
            break;
          }
          case "median": {
            const n = nonEmpty.map(Number).filter(Number.isFinite);
            fill = n.length ? median(n) : null;
            break;
          }
          case "mode": fill = mode(nonEmpty); break;
          case "constant": fill = spec.value; break;
          case "ffill": fill = "__FFILL__"; break;
          case "bfill": fill = "__BFILL__"; break;
          default: throw new Error(`Unknown strategy for ${col}: ${spec.strategy}`);
        }
        fills[col] = fill;
      }
      let imputed = 0;
      const rows = tbl.rows.map((r) => ({ ...r }));
      for (const [col, fill] of Object.entries(fills)) {
        if (fill === "__FFILL__") {
          let last = null;
          for (const r of rows) {
            if (r[col] === null || r[col] === undefined || r[col] === "") {
              if (last !== null) { r[col] = last; imputed++; }
            } else last = r[col];
          }
        } else if (fill === "__BFILL__") {
          let next = null;
          for (let i = rows.length - 1; i >= 0; i--) {
            const r = rows[i];
            if (r[col] === null || r[col] === undefined || r[col] === "") {
              if (next !== null) { r[col] = next; imputed++; }
            } else next = r[col];
          }
        } else {
          for (const r of rows) {
            if (r[col] === null || r[col] === undefined || r[col] === "") {
              r[col] = fill;
              imputed++;
            }
          }
        }
      }
      await saveTable(output, rows, tbl.columns, { sheet: argText(args, "sheet") });
      return jsonOK({ output_path: output, rows: rows.length, imputed, fills });
    }

    case "table_normalize_strings": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const columns = argAny(args, "columns", []);
      const options = argAny(args, "options", {});
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      let changed = 0;
      const rows = tbl.rows.map((r) => {
        const nr = { ...r };
        for (const c of columns) {
          if (nr[c] === null || nr[c] === undefined) continue;
          const before = nr[c];
          const after = normalizeString(nr[c], options);
          if (after !== before) changed++;
          nr[c] = after;
        }
        return nr;
      });
      await saveTable(output, rows, tbl.columns, { sheet: argText(args, "sheet") });
      return jsonOK({ output_path: output, rows: rows.length, changed });
    }

    case "table_validate": {
      const fp = argText(args, "file_path");
      const rules = argAny(args, "rules", {});
      const maxErrors = argNum(args, "max_errors", 500);
      const tbl = await loadTable(fp, { sheet: argText(args, "sheet") });
      const issues = [];
      let invalidRows = 0;
      for (let i = 0; i < tbl.rows.length; i++) {
        const errs = validateRow(tbl.rows[i], rules);
        if (errs.length) {
          invalidRows++;
          if (issues.length < maxErrors) issues.push({ row: i, errors: errs });
        }
      }
      return jsonOK({
        file_path: fp,
        total_rows: tbl.rows.length,
        valid_rows: tbl.rows.length - invalidRows,
        invalid_rows: invalidRows,
        issues,
      });
    }

    case "table_find_duplicates_key": {
      const fp = argText(args, "file_path");
      const keys = argAny(args, "key_columns", []);
      const ci = argBool(args, "case_insensitive", false);
      const tbl = await loadTable(fp, { sheet: argText(args, "sheet") });
      const groups = new Map();
      tbl.rows.forEach((r, i) => {
        const k = keys
          .map((c) => {
            let v = String(r[c] ?? "");
            if (ci) v = v.toLowerCase();
            return v;
          })
          .join("\u241F");
        if (!groups.has(k)) groups.set(k, []);
        groups.get(k).push(i);
      });
      const dupes = [];
      for (const [k, rows] of groups) {
        if (rows.length > 1) dupes.push({ key: k, rows });
      }
      return jsonOK({
        file_path: fp,
        duplicate_groups: dupes.length,
        offending_rows: dupes.reduce((a, g) => a + g.rows.length, 0),
        groups: dupes.slice(0, 1000),
      });
    }

    case "table_repair_format": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const ext = path.extname(input).toLowerCase();
      // Strip BOM, try the most tolerant parse path
      if (ext === ".csv" || ext === ".tsv" || ext === ".txt") {
        let raw = readFileText(input);
        if (raw.charCodeAt(0) === 0xfeff) raw = raw.slice(1);
        const delim = autodetectCSVDelim(raw.slice(0, 4096));
        const rows = csvParse(raw, {
          columns: true,
          skip_empty_lines: true,
          relax_column_count: true,
          relax_quotes: true,
          delimiter: delim,
          trim: false,
        });
        const cols = rows.length ? Object.keys(rows[0]) : [];
        await saveTable(output, rows, cols);
        return jsonOK({ output_path: output, detected_delimiter: delim, rows: rows.length });
      }
      if (ext === ".jsonl" || ext === ".ndjson") {
        const raw = readFileText(input);
        const rows = [];
        let skipped = 0;
        for (const line of raw.split(/\r?\n/)) {
          const s = line.trim();
          if (!s) continue;
          try { rows.push(JSON.parse(s)); } catch { skipped++; }
        }
        const colSet = new Set();
        for (const r of rows) for (const k of Object.keys(r || {})) colSet.add(k);
        await saveTable(output, rows, [...colSet]);
        return jsonOK({ output_path: output, rows: rows.length, skipped });
      }
      // fall through to standard loader
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      await saveTable(output, tbl.rows, tbl.columns);
      return jsonOK({ output_path: output, rows: tbl.rows.length });
    }

    case "table_filter": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const preds = argAny(args, "predicates", []);
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      const kept = tbl.rows.filter((r) => preds.every((p) => rowMatches(r, p)));
      await saveTable(output, kept, tbl.columns, { sheet: argText(args, "sheet") });
      return jsonOK({
        output_path: output,
        input_rows: tbl.rows.length,
        output_rows: kept.length,
      });
    }

    case "table_rename_columns": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const rename = argAny(args, "rename", {});
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      const newCols = tbl.columns.map((c) => rename[c] || c);
      const rows = tbl.rows.map((r) => {
        const nr = {};
        for (const c of tbl.columns) nr[rename[c] || c] = r[c];
        return nr;
      });
      await saveTable(output, rows, newCols, { sheet: argText(args, "sheet") });
      return jsonOK({ output_path: output, rows: rows.length, columns: newCols });
    }

    case "table_select_columns": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const columns = argAny(args, "columns", []);
      const mode_ = argText(args, "mode", "keep");
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      const newCols = mode_ === "keep" ? tbl.columns.filter((c) => columns.includes(c))
                                       : tbl.columns.filter((c) => !columns.includes(c));
      const rows = tbl.rows.map((r) => {
        const nr = {};
        for (const c of newCols) nr[c] = r[c];
        return nr;
      });
      await saveTable(output, rows, newCols, { sheet: argText(args, "sheet") });
      return jsonOK({ output_path: output, rows: rows.length, columns: newCols });
    }

    case "table_convert_format": {
      const input = argText(args, "input_path");
      const output = argText(args, "output_path");
      const tbl = await loadTable(input, { sheet: argText(args, "sheet") });
      await saveTable(output, tbl.rows, tbl.columns, {
        sheet: argText(args, "sheet"),
        delimiter: argText(args, "output_delimiter"),
      });
      return jsonOK({
        output_path: output,
        rows: tbl.rows.length,
        columns: tbl.columns.length,
        input_format: tbl.format,
      });
    }

    default:
      throw new Error(`Unknown tool: ${name}`);
  }
}

// ───────────────────────────────────── MCP wiring

const server = new Server(
  { name: "data-cleaner-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    return await runTool(name, args);
  } catch (err) {
    return jsonErr(err?.stack || err?.message || String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
