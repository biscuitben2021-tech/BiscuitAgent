#!/usr/bin/env node
/**
 * spreadsheet-ops-mcp
 *
 * MCP server for XLSX + CSV operations with the semantics an agent actually needs:
 * sheet CRUD, range read/write, formulas (HyperFormula), pivots, grouped aggregation,
 * joins, SQL-over-sheets (alasql), charts metadata read, cell styling, freeze panes,
 * autofilter, row/column insert/delete, find/replace, header normalization,
 * dedup and sort, CSV dialect autodetect.
 *
 * No external daemons. Reads and writes files by absolute path. Trusts its MCP host.
 */

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

import ExcelJS from "exceljs";
import { parse as csvParse } from "csv-parse/sync";
import { stringify as csvStringify } from "csv-stringify/sync";
import { HyperFormula } from "hyperformula";
import alasql from "alasql";
import fs from "node:fs";
import path from "node:path";

// ---------------- helpers ----------------

const argText = (v) => (typeof v === "string" ? v : v == null ? "" : String(v));
const errText = (e) => (e && e.message ? e.message : String(e));

function jsonOK(payload) {
  return { content: [{ type: "text", text: JSON.stringify(payload, null, 2) }] };
}
function jsonErr(err, extra = {}) {
  return {
    isError: true,
    content: [
      { type: "text", text: JSON.stringify({ error: errText(err), ...extra }, null, 2) },
    ],
  };
}

/** Convert A1 ref like "C5" to 1-indexed {row, col}. */
function a1ToRC(a1) {
  const m = /^([A-Za-z]+)(\d+)$/.exec(a1);
  if (!m) throw new Error(`Invalid A1 ref: ${a1}`);
  const colLetters = m[1].toUpperCase();
  let col = 0;
  for (const ch of colLetters) col = col * 26 + (ch.charCodeAt(0) - 64);
  return { row: Number(m[2]), col };
}

/** Convert 1-indexed col number to letters. */
function colToLetters(col) {
  let s = "";
  let n = col;
  while (n > 0) {
    const rem = (n - 1) % 26;
    s = String.fromCharCode(65 + rem) + s;
    n = Math.floor((n - 1) / 26);
  }
  return s || "A";
}

/** Parse range like "A1:C10" or "Sheet1!A1:C10". Returns {sheet?, r1, c1, r2, c2}. */
function parseRange(range) {
  let sheet;
  let body = range;
  if (range.includes("!")) {
    const i = range.indexOf("!");
    sheet = range.slice(0, i).replace(/^'|'$/g, "");
    body = range.slice(i + 1);
  }
  const parts = body.split(":");
  if (parts.length === 1) {
    const a = a1ToRC(parts[0]);
    return { sheet, r1: a.row, c1: a.col, r2: a.row, c2: a.col };
  }
  const a = a1ToRC(parts[0]);
  const b = a1ToRC(parts[1]);
  return {
    sheet,
    r1: Math.min(a.row, b.row),
    c1: Math.min(a.col, b.col),
    r2: Math.max(a.row, b.row),
    c2: Math.max(a.col, b.col),
  };
}

function cellValueOut(v) {
  if (v == null) return null;
  if (typeof v === "object") {
    if (v.richText) return v.richText.map((r) => r.text).join("");
    if (v.result !== undefined) return v.result;
    if (v.formula !== undefined) return `=${v.formula}`;
    if (v.text !== undefined) return v.text;
    if (v.hyperlink !== undefined) return v.text || v.hyperlink;
    if (v instanceof Date) return v.toISOString();
  }
  return v;
}

async function loadWorkbook(filePath) {
  if (!fs.existsSync(filePath)) throw new Error(`File not found: ${filePath}`);
  const ext = path.extname(filePath).toLowerCase();
  const wb = new ExcelJS.Workbook();
  if (ext === ".csv") {
    await wb.csv.readFile(filePath);
  } else {
    await wb.xlsx.readFile(filePath);
  }
  return wb;
}

async function saveWorkbook(wb, filePath) {
  const ext = path.extname(filePath).toLowerCase();
  const dir = path.dirname(filePath);
  if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
  if (ext === ".csv") {
    await wb.csv.writeFile(filePath);
  } else {
    await wb.xlsx.writeFile(filePath);
  }
}

function getSheet(wb, name) {
  if (name == null || name === "") {
    const s = wb.worksheets[0];
    if (!s) throw new Error("Workbook has no sheets");
    return s;
  }
  const s = wb.getWorksheet(name);
  if (!s) throw new Error(`Sheet not found: ${name}`);
  return s;
}

function readRangeValues(ws, r1, c1, r2, c2, { includeFormulas = false } = {}) {
  const rows = [];
  for (let r = r1; r <= r2; r++) {
    const row = [];
    for (let c = c1; c <= c2; c++) {
      const cell = ws.getCell(r, c);
      if (includeFormulas && cell.formula) {
        row.push({ formula: cell.formula, value: cellValueOut(cell.value) });
      } else {
        row.push(cellValueOut(cell.value));
      }
    }
    rows.push(row);
  }
  return rows;
}

function writeRangeValues(ws, r1, c1, values) {
  for (let i = 0; i < values.length; i++) {
    const row = values[i];
    if (!Array.isArray(row)) continue;
    for (let j = 0; j < row.length; j++) {
      const v = row[j];
      const cell = ws.getCell(r1 + i, c1 + j);
      if (typeof v === "string" && v.startsWith("=")) {
        cell.value = { formula: v.slice(1) };
      } else {
        cell.value = v;
      }
    }
  }
}

function matrixToAOA(ws) {
  const out = [];
  ws.eachRow({ includeEmpty: true }, (row) => {
    const r = [];
    row.eachCell({ includeEmpty: true }, (cell) => {
      r.push(cellValueOut(cell.value));
    });
    out.push(r);
  });
  return out;
}

// ---------------- CSV autodetect ----------------

function autodetectCSVDelim(sample) {
  const delims = [",", ";", "\t", "|"];
  let best = ",";
  let bestVar = Infinity;
  const lines = sample.split(/\r?\n/).filter((l) => l.length > 0).slice(0, 20);
  if (lines.length === 0) return ",";
  for (const d of delims) {
    const counts = lines.map((l) => (l.match(new RegExp(`\\${d}`, "g")) || []).length);
    if (counts.every((c) => c === 0)) continue;
    const avg = counts.reduce((a, b) => a + b, 0) / counts.length;
    const variance = counts.reduce((a, b) => a + (b - avg) ** 2, 0) / counts.length;
    if (variance < bestVar) {
      bestVar = variance;
      best = d;
    }
  }
  return best;
}

// ---------------- tools ----------------

const TOOLS = [
  {
    name: "sheet_list",
    description:
      "List sheets in a workbook with row/col counts. Accepts .xlsx or .csv. For CSV, returns a single synthetic sheet named 'Sheet1'.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string", description: "Absolute path to .xlsx or .csv" },
      },
      required: ["file_path"],
    },
  },
  {
    name: "sheet_read_range",
    description:
      "Read a cell range. `range` accepts A1 notation (e.g. 'A1:C10') and optional sheet prefix ('Sheet1!A1:C10'). Returns 2D array of values. Set include_formulas=true to get {formula, value} objects for formula cells.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        range: { type: "string", description: "A1 range, optionally prefixed with Sheet!" },
        sheet: { type: "string", description: "Sheet name (overridden by prefix in range)" },
        include_formulas: { type: "boolean", default: false },
      },
      required: ["file_path", "range"],
    },
  },
  {
    name: "sheet_read_table",
    description:
      "Read a sheet as a list of row objects using header row. Default header row is 1. Handles header normalization (trim, lowercase, snake_case optional).",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        header_row: { type: "integer", default: 1 },
        max_rows: { type: "integer", default: 100000 },
        normalize_headers: { type: "boolean", default: false },
      },
      required: ["file_path"],
    },
  },
  {
    name: "sheet_write_range",
    description:
      "Write a 2D array of values into a range starting at top-left cell. Strings beginning with '=' are written as formulas. Creates the workbook and sheet if missing.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string", description: "Sheet to write into (created if missing)" },
        top_left: { type: "string", description: "e.g. 'A1'" },
        values: {
          type: "array",
          description: "2D array of values. Strings starting with '=' are formulas.",
        },
      },
      required: ["file_path", "sheet", "top_left", "values"],
    },
  },
  {
    name: "sheet_append_rows",
    description:
      "Append rows to the bottom of a sheet (after the last used row). Creates the sheet if missing. Does not touch existing rows.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        rows: { type: "array", description: "Array of arrays (each inner = row values)" },
      },
      required: ["file_path", "sheet", "rows"],
    },
  },
  {
    name: "sheet_create",
    description: "Create a new sheet in an existing workbook. Fails if the sheet already exists unless overwrite=true.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        overwrite: { type: "boolean", default: false },
      },
      required: ["file_path", "sheet"],
    },
  },
  {
    name: "sheet_delete",
    description: "Delete a sheet by name.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
      },
      required: ["file_path", "sheet"],
    },
  },
  {
    name: "sheet_rename",
    description: "Rename a sheet.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        old_name: { type: "string" },
        new_name: { type: "string" },
      },
      required: ["file_path", "old_name", "new_name"],
    },
  },
  {
    name: "sheet_insert_rows",
    description: "Insert N empty rows at the given 1-indexed row position, shifting existing rows down.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        at: { type: "integer", description: "1-indexed row position" },
        count: { type: "integer", default: 1 },
      },
      required: ["file_path", "sheet", "at"],
    },
  },
  {
    name: "sheet_delete_rows",
    description: "Delete N rows starting at a 1-indexed row position.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        at: { type: "integer" },
        count: { type: "integer", default: 1 },
      },
      required: ["file_path", "sheet", "at"],
    },
  },
  {
    name: "sheet_insert_columns",
    description: "Insert N empty columns at the given 1-indexed column position.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        at: { type: "integer" },
        count: { type: "integer", default: 1 },
      },
      required: ["file_path", "sheet", "at"],
    },
  },
  {
    name: "sheet_delete_columns",
    description: "Delete N columns starting at a 1-indexed column position.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        at: { type: "integer" },
        count: { type: "integer", default: 1 },
      },
      required: ["file_path", "sheet", "at"],
    },
  },
  {
    name: "sheet_find_replace",
    description:
      "Find and replace across a sheet or range. Supports regex=true for pattern match; match_case and whole_cell options. Returns count of replacements.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        range: { type: "string", description: "Optional A1 range (defaults to whole sheet)" },
        find: { type: "string" },
        replace: { type: "string" },
        regex: { type: "boolean", default: false },
        match_case: { type: "boolean", default: false },
        whole_cell: { type: "boolean", default: false },
      },
      required: ["file_path", "sheet", "find", "replace"],
    },
  },
  {
    name: "sheet_sort",
    description:
      "Sort rows in a table region by one or more columns. `sort_by` is an array of {column, direction}. Column can be a header name or 1-indexed number.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        header_row: { type: "integer", default: 1 },
        sort_by: {
          type: "array",
          items: {
            type: "object",
            properties: {
              column: {},
              direction: { type: "string", enum: ["asc", "desc"], default: "asc" },
            },
            required: ["column"],
          },
        },
      },
      required: ["file_path", "sheet", "sort_by"],
    },
  },
  {
    name: "sheet_dedup",
    description:
      "Remove duplicate rows in a table region. `by` optionally specifies which columns to compare (by header name or 1-indexed number). Default: compare all columns.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        header_row: { type: "integer", default: 1 },
        by: { type: "array", description: "Columns to compare (header names or 1-indexed ints)" },
      },
      required: ["file_path", "sheet"],
    },
  },
  {
    name: "sheet_pivot",
    description:
      "Create a pivot table. `group_by` is an array of column names (rows). `aggregate` is an array of {column, fn} where fn ∈ {sum, count, avg, min, max, countDistinct}. Writes result into a new or existing sheet.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        source_sheet: { type: "string" },
        header_row: { type: "integer", default: 1 },
        group_by: { type: "array", items: { type: "string" } },
        aggregate: {
          type: "array",
          items: {
            type: "object",
            properties: {
              column: { type: "string" },
              fn: {
                type: "string",
                enum: ["sum", "count", "avg", "min", "max", "countDistinct"],
              },
            },
            required: ["column", "fn"],
          },
        },
        output_sheet: { type: "string", description: "Destination sheet (created/replaced)" },
      },
      required: ["file_path", "source_sheet", "group_by", "aggregate", "output_sheet"],
    },
  },
  {
    name: "sheet_sql",
    description:
      "Run a SQL query against one or more sheets as tables. Sheets are exposed as `\"Sheet1\"` (table name = sheet name). Read-only — DML/DDL rejected. Header row is inferred at row 1 (override with header_row).",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sql: { type: "string", description: "SELECT query. Tables = sheet names (quote if needed)" },
        header_row: { type: "integer", default: 1 },
        output_sheet: {
          type: "string",
          description: "Optional: write results back into this sheet instead of returning inline",
        },
      },
      required: ["file_path", "sql"],
    },
  },
  {
    name: "sheet_join",
    description:
      "Join two sheets on one or more key columns. `how` ∈ {inner, left, right, outer}. Writes result to `output_sheet`.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        left_sheet: { type: "string" },
        right_sheet: { type: "string" },
        left_keys: { type: "array", items: { type: "string" } },
        right_keys: { type: "array", items: { type: "string" } },
        how: { type: "string", enum: ["inner", "left", "right", "outer"], default: "inner" },
        output_sheet: { type: "string" },
      },
      required: [
        "file_path",
        "left_sheet",
        "right_sheet",
        "left_keys",
        "right_keys",
        "output_sheet",
      ],
    },
  },
  {
    name: "sheet_apply_formula",
    description:
      "Apply a formula to a range (relative refs auto-adjust). e.g. apply '=A1*B1' to D1:D100 writes D1=A1*B1, D2=A2*B2, ...",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        range: { type: "string" },
        formula: { type: "string", description: "Formula for the top-left cell, e.g. '=A1+B1'" },
      },
      required: ["file_path", "sheet", "range", "formula"],
    },
  },
  {
    name: "sheet_evaluate_formulas",
    description:
      "Re-evaluate all formulas in the workbook using HyperFormula and write back the computed values. Useful when files were produced by code and lack cached results.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        output_path: { type: "string", description: "Defaults to overwrite in-place" },
      },
      required: ["file_path"],
    },
  },
  {
    name: "sheet_format_cells",
    description:
      "Apply number formatting / fill color / font style / alignment to a range. Number format uses Excel codes (e.g. '#,##0.00', '0.0%', 'yyyy-mm-dd').",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        range: { type: "string" },
        number_format: { type: "string" },
        fill_color: { type: "string", description: "ARGB hex like 'FFFFFF00'" },
        font: {
          type: "object",
          properties: {
            bold: { type: "boolean" },
            italic: { type: "boolean" },
            color: { type: "string", description: "ARGB hex" },
            size: { type: "number" },
          },
        },
        alignment: {
          type: "object",
          properties: {
            horizontal: { type: "string", enum: ["left", "center", "right"] },
            vertical: { type: "string", enum: ["top", "middle", "bottom"] },
            wrap: { type: "boolean" },
          },
        },
      },
      required: ["file_path", "sheet", "range"],
    },
  },
  {
    name: "sheet_freeze_panes",
    description: "Freeze the top N rows and/or left N columns of a sheet.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        rows: { type: "integer", default: 0 },
        columns: { type: "integer", default: 0 },
      },
      required: ["file_path", "sheet"],
    },
  },
  {
    name: "sheet_autofilter",
    description: "Apply an autofilter over the given range.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        range: { type: "string" },
      },
      required: ["file_path", "sheet", "range"],
    },
  },
  {
    name: "sheet_summary",
    description:
      "Generate a per-column summary for a table: type inference (int/float/string/date/bool), null count, distinct count, min/max/mean/median for numeric columns, top-5 values for string columns.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        sheet: { type: "string" },
        header_row: { type: "integer", default: 1 },
      },
      required: ["file_path"],
    },
  },
  {
    name: "csv_to_xlsx",
    description:
      "Convert a CSV to XLSX. Auto-detects delimiter (comma / semicolon / tab / pipe) unless overridden.",
    inputSchema: {
      type: "object",
      properties: {
        csv_path: { type: "string" },
        xlsx_path: { type: "string" },
        sheet: { type: "string", default: "Sheet1" },
        delimiter: { type: "string" },
        has_header: { type: "boolean", default: true },
      },
      required: ["csv_path", "xlsx_path"],
    },
  },
  {
    name: "xlsx_to_csv",
    description:
      "Convert one sheet of an XLSX to CSV. Uses comma delimiter by default; evaluated cell values (not formulas).",
    inputSchema: {
      type: "object",
      properties: {
        xlsx_path: { type: "string" },
        csv_path: { type: "string" },
        sheet: { type: "string" },
        delimiter: { type: "string", default: "," },
      },
      required: ["xlsx_path", "csv_path"],
    },
  },
  {
    name: "workbook_metadata",
    description:
      "Read/write workbook-level metadata: title, subject, creator, last modified by, keywords, description, category, company.",
    inputSchema: {
      type: "object",
      properties: {
        file_path: { type: "string" },
        mode: { type: "string", enum: ["read", "write"], default: "read" },
        title: { type: "string" },
        subject: { type: "string" },
        creator: { type: "string" },
        last_modified_by: { type: "string" },
        keywords: { type: "string" },
        description: { type: "string" },
        category: { type: "string" },
        company: { type: "string" },
      },
      required: ["file_path"],
    },
  },
];

// ---------------- dispatch ----------------

async function runTool(name, args) {
  switch (name) {
    case "sheet_list":
      return await toolSheetList(args);
    case "sheet_read_range":
      return await toolSheetReadRange(args);
    case "sheet_read_table":
      return await toolSheetReadTable(args);
    case "sheet_write_range":
      return await toolSheetWriteRange(args);
    case "sheet_append_rows":
      return await toolSheetAppendRows(args);
    case "sheet_create":
      return await toolSheetCreate(args);
    case "sheet_delete":
      return await toolSheetDelete(args);
    case "sheet_rename":
      return await toolSheetRename(args);
    case "sheet_insert_rows":
      return await toolRowColInsert(args, "row", "insert");
    case "sheet_delete_rows":
      return await toolRowColInsert(args, "row", "delete");
    case "sheet_insert_columns":
      return await toolRowColInsert(args, "col", "insert");
    case "sheet_delete_columns":
      return await toolRowColInsert(args, "col", "delete");
    case "sheet_find_replace":
      return await toolFindReplace(args);
    case "sheet_sort":
      return await toolSort(args);
    case "sheet_dedup":
      return await toolDedup(args);
    case "sheet_pivot":
      return await toolPivot(args);
    case "sheet_sql":
      return await toolSQL(args);
    case "sheet_join":
      return await toolJoin(args);
    case "sheet_apply_formula":
      return await toolApplyFormula(args);
    case "sheet_evaluate_formulas":
      return await toolEvaluateFormulas(args);
    case "sheet_format_cells":
      return await toolFormatCells(args);
    case "sheet_freeze_panes":
      return await toolFreezePanes(args);
    case "sheet_autofilter":
      return await toolAutofilter(args);
    case "sheet_summary":
      return await toolSummary(args);
    case "csv_to_xlsx":
      return await toolCSVtoXLSX(args);
    case "xlsx_to_csv":
      return await toolXLSXtoCSV(args);
    case "workbook_metadata":
      return await toolWorkbookMetadata(args);
    default:
      return jsonErr(new Error(`Unknown tool: ${name}`));
  }
}

// ---------------- implementations ----------------

async function toolSheetList({ file_path }) {
  try {
    const wb = await loadWorkbook(argText(file_path));
    const out = wb.worksheets.map((ws) => ({
      name: ws.name,
      index: ws.id,
      row_count: ws.rowCount,
      column_count: ws.columnCount,
      actual_row_count: ws.actualRowCount,
      actual_column_count: ws.actualColumnCount,
      state: ws.state || "visible",
    }));
    return jsonOK({ sheets: out });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSheetReadRange({ file_path, range, sheet, include_formulas = false }) {
  try {
    const wb = await loadWorkbook(argText(file_path));
    const parsed = parseRange(argText(range));
    const ws = getSheet(wb, parsed.sheet || sheet);
    const values = readRangeValues(ws, parsed.r1, parsed.c1, parsed.r2, parsed.c2, {
      includeFormulas: !!include_formulas,
    });
    return jsonOK({
      sheet: ws.name,
      range: `${colToLetters(parsed.c1)}${parsed.r1}:${colToLetters(parsed.c2)}${parsed.r2}`,
      rows: values.length,
      cols: values[0]?.length || 0,
      values,
    });
  } catch (e) {
    return jsonErr(e);
  }
}

function normalizeHeader(h) {
  return String(h || "")
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "");
}

function rowObjectsFromSheet(ws, headerRow = 1, maxRows = 100000, normalize = false) {
  const headerCells = ws.getRow(headerRow).values;
  const headers = [];
  for (let i = 1; i < headerCells.length; i++) {
    const raw = cellValueOut(headerCells[i]);
    const h = raw == null ? `col_${i}` : String(raw);
    headers.push(normalize ? normalizeHeader(h) : h);
  }
  const last = Math.min(ws.actualRowCount, headerRow + maxRows);
  const out = [];
  for (let r = headerRow + 1; r <= last; r++) {
    const rowVals = ws.getRow(r).values;
    if (!rowVals || rowVals.every((v) => v == null || v === "")) continue;
    const obj = {};
    for (let i = 0; i < headers.length; i++) obj[headers[i]] = cellValueOut(rowVals[i + 1] ?? null);
    out.push(obj);
  }
  return { headers, rows: out };
}

async function toolSheetReadTable({
  file_path,
  sheet,
  header_row = 1,
  max_rows = 100000,
  normalize_headers = false,
}) {
  try {
    const wb = await loadWorkbook(argText(file_path));
    const ws = getSheet(wb, sheet);
    const { headers, rows } = rowObjectsFromSheet(ws, header_row, max_rows, normalize_headers);
    return jsonOK({ sheet: ws.name, headers, row_count: rows.length, rows });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSheetWriteRange({ file_path, sheet, top_left, values }) {
  try {
    const fp = argText(file_path);
    const wb = fs.existsSync(fp) ? await loadWorkbook(fp) : new ExcelJS.Workbook();
    const ws = wb.getWorksheet(sheet) || wb.addWorksheet(sheet);
    const tl = a1ToRC(argText(top_left));
    writeRangeValues(ws, tl.row, tl.col, values);
    await saveWorkbook(wb, fp);
    return jsonOK({
      sheet: ws.name,
      cells_written: values.reduce((acc, r) => acc + (Array.isArray(r) ? r.length : 0), 0),
    });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSheetAppendRows({ file_path, sheet, rows }) {
  try {
    const fp = argText(file_path);
    const wb = fs.existsSync(fp) ? await loadWorkbook(fp) : new ExcelJS.Workbook();
    const ws = wb.getWorksheet(sheet) || wb.addWorksheet(sheet);
    for (const row of rows) ws.addRow(row);
    await saveWorkbook(wb, fp);
    return jsonOK({ sheet: ws.name, appended: rows.length });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSheetCreate({ file_path, sheet, overwrite = false }) {
  try {
    const fp = argText(file_path);
    const wb = fs.existsSync(fp) ? await loadWorkbook(fp) : new ExcelJS.Workbook();
    const existing = wb.getWorksheet(sheet);
    if (existing) {
      if (!overwrite) throw new Error(`Sheet already exists: ${sheet}`);
      wb.removeWorksheet(existing.id);
    }
    wb.addWorksheet(sheet);
    await saveWorkbook(wb, fp);
    return jsonOK({ created: sheet });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSheetDelete({ file_path, sheet }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    wb.removeWorksheet(ws.id);
    await saveWorkbook(wb, fp);
    return jsonOK({ deleted: sheet });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSheetRename({ file_path, old_name, new_name }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, old_name);
    ws.name = new_name;
    await saveWorkbook(wb, fp);
    return jsonOK({ renamed: { from: old_name, to: new_name } });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolRowColInsert({ file_path, sheet, at, count = 1 }, kind, action) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    if (kind === "row") {
      if (action === "insert") ws.spliceRows(at, 0, ...Array.from({ length: count }, () => []));
      else ws.spliceRows(at, count);
    } else {
      if (action === "insert") ws.spliceColumns(at, 0, ...Array.from({ length: count }, () => []));
      else ws.spliceColumns(at, count);
    }
    await saveWorkbook(wb, fp);
    return jsonOK({ sheet: ws.name, kind, action, at, count });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolFindReplace({
  file_path,
  sheet,
  range,
  find,
  replace,
  regex = false,
  match_case = false,
  whole_cell = false,
}) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    let r1 = 1,
      c1 = 1,
      r2 = ws.actualRowCount,
      c2 = ws.actualColumnCount;
    if (range) {
      const p = parseRange(range);
      r1 = p.r1;
      c1 = p.c1;
      r2 = p.r2;
      c2 = p.c2;
    }
    let matcher;
    if (regex) matcher = new RegExp(find, match_case ? "g" : "gi");
    let count = 0;
    for (let r = r1; r <= r2; r++) {
      for (let c = c1; c <= c2; c++) {
        const cell = ws.getCell(r, c);
        const v = cellValueOut(cell.value);
        if (v == null) continue;
        const s = String(v);
        if (whole_cell) {
          const matches = regex
            ? matcher.test(s)
            : match_case
              ? s === find
              : s.toLowerCase() === find.toLowerCase();
          if (matches) {
            cell.value = replace;
            count++;
          }
        } else if (regex) {
          if (matcher.test(s)) {
            cell.value = s.replace(new RegExp(find, match_case ? "g" : "gi"), replace);
            count++;
          }
        } else {
          const pattern = match_case ? find : find.toLowerCase();
          const hay = match_case ? s : s.toLowerCase();
          if (hay.includes(pattern)) {
            cell.value = match_case
              ? s.split(find).join(replace)
              : s.replace(new RegExp(find.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"), "gi"), replace);
            count++;
          }
        }
      }
    }
    await saveWorkbook(wb, fp);
    return jsonOK({ replacements: count });
  } catch (e) {
    return jsonErr(e);
  }
}

function resolveColumnIndex(headers, ref) {
  if (typeof ref === "number") return ref - 1;
  const idx = headers.findIndex((h) => h === ref || normalizeHeader(h) === normalizeHeader(ref));
  if (idx < 0) throw new Error(`Column not found: ${ref}`);
  return idx;
}

async function toolSort({ file_path, sheet, header_row = 1, sort_by }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    const { headers, rows } = rowObjectsFromSheet(ws, header_row, Infinity, false);
    const keys = sort_by.map((s) => ({
      idx: resolveColumnIndex(headers, s.column),
      dir: s.direction === "desc" ? -1 : 1,
    }));
    rows.sort((a, b) => {
      for (const k of keys) {
        const av = a[headers[k.idx]];
        const bv = b[headers[k.idx]];
        let cmp;
        if (av == null && bv == null) cmp = 0;
        else if (av == null) cmp = -1;
        else if (bv == null) cmp = 1;
        else if (typeof av === "number" && typeof bv === "number") cmp = av - bv;
        else cmp = String(av).localeCompare(String(bv));
        if (cmp !== 0) return cmp * k.dir;
      }
      return 0;
    });
    // Rewrite sorted rows back after header row
    for (let i = 0; i < rows.length; i++) {
      const row = headers.map((h) => rows[i][h] ?? null);
      for (let j = 0; j < row.length; j++) {
        ws.getCell(header_row + 1 + i, j + 1).value = row[j];
      }
    }
    await saveWorkbook(wb, fp);
    return jsonOK({ sorted_rows: rows.length });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolDedup({ file_path, sheet, header_row = 1, by }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    const { headers, rows } = rowObjectsFromSheet(ws, header_row, Infinity, false);
    const keyIdxs = by
      ? by.map((b) => resolveColumnIndex(headers, b))
      : headers.map((_, i) => i);
    const seen = new Set();
    const out = [];
    let dropped = 0;
    for (const r of rows) {
      const k = keyIdxs.map((i) => JSON.stringify(r[headers[i]])).join("\x1e");
      if (seen.has(k)) {
        dropped++;
        continue;
      }
      seen.add(k);
      out.push(r);
    }
    // Clear existing data rows and write back
    for (let r = ws.actualRowCount; r > header_row; r--) ws.spliceRows(r, 1);
    for (let i = 0; i < out.length; i++) {
      const row = headers.map((h) => out[i][h] ?? null);
      for (let j = 0; j < row.length; j++) ws.getCell(header_row + 1 + i, j + 1).value = row[j];
    }
    await saveWorkbook(wb, fp);
    return jsonOK({ kept: out.length, dropped });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolPivot({
  file_path,
  source_sheet,
  header_row = 1,
  group_by,
  aggregate,
  output_sheet,
}) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const src = getSheet(wb, source_sheet);
    const { headers, rows } = rowObjectsFromSheet(src, header_row, Infinity, false);
    const buckets = new Map();
    for (const r of rows) {
      const k = group_by.map((g) => String(r[g] ?? "")).join("\x1e");
      if (!buckets.has(k)) buckets.set(k, { keys: group_by.map((g) => r[g] ?? null), items: [] });
      buckets.get(k).items.push(r);
    }
    const outRows = [];
    for (const { keys, items } of buckets.values()) {
      const row = [...keys];
      for (const a of aggregate) {
        const vals = items.map((x) => x[a.column]).filter((v) => v != null);
        const nums = vals.filter((v) => typeof v === "number" || !Number.isNaN(Number(v))).map(Number);
        let val;
        switch (a.fn) {
          case "sum":
            val = nums.reduce((x, y) => x + y, 0);
            break;
          case "count":
            val = vals.length;
            break;
          case "avg":
            val = nums.length ? nums.reduce((x, y) => x + y, 0) / nums.length : 0;
            break;
          case "min":
            val = nums.length ? Math.min(...nums) : null;
            break;
          case "max":
            val = nums.length ? Math.max(...nums) : null;
            break;
          case "countDistinct":
            val = new Set(vals.map((v) => JSON.stringify(v))).size;
            break;
        }
        row.push(val);
      }
      outRows.push(row);
    }
    // Remove and recreate output sheet
    const existing = wb.getWorksheet(output_sheet);
    if (existing) wb.removeWorksheet(existing.id);
    const out = wb.addWorksheet(output_sheet);
    const headerRow = [...group_by, ...aggregate.map((a) => `${a.fn}(${a.column})`)];
    out.addRow(headerRow);
    for (const r of outRows) out.addRow(r);
    await saveWorkbook(wb, fp);
    return jsonOK({ output_sheet, groups: outRows.length, header: headerRow });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolSQL({ file_path, sql, header_row = 1, output_sheet }) {
  try {
    // Reject non-SELECT statements
    const normalized = String(sql).trim().replace(/^\s*--.*$/gm, "").trim();
    if (!/^\s*SELECT\b/i.test(normalized))
      throw new Error("Only SELECT statements are allowed");
    if (/\b(INSERT|UPDATE|DELETE|DROP|CREATE|ALTER|ATTACH|DETACH|PRAGMA)\b/i.test(normalized))
      throw new Error("DML/DDL keywords are not allowed");

    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const db = new alasql.Database();
    const sheetTables = {};
    for (const ws of wb.worksheets) {
      const { headers, rows } = rowObjectsFromSheet(ws, header_row, Infinity, false);
      sheetTables[ws.name] = { headers, rows };
      // Create table in alasql
      db.exec(
        `CREATE TABLE \`${ws.name.replace(/`/g, "")}\` (${headers
          .map((h) => `\`${h.replace(/`/g, "")}\``)
          .join(",")})`
      );
      if (rows.length > 0) db.tables[ws.name].data = rows;
    }
    const result = db.exec(sql);
    const rows = Array.isArray(result) ? result : [];
    if (output_sheet) {
      const existing = wb.getWorksheet(output_sheet);
      if (existing) wb.removeWorksheet(existing.id);
      const out = wb.addWorksheet(output_sheet);
      if (rows.length > 0) {
        const headers = Object.keys(rows[0]);
        out.addRow(headers);
        for (const r of rows) out.addRow(headers.map((h) => r[h] ?? null));
      }
      await saveWorkbook(wb, fp);
      return jsonOK({ output_sheet, rows: rows.length });
    }
    return jsonOK({ rows, count: rows.length });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolJoin({
  file_path,
  left_sheet,
  right_sheet,
  left_keys,
  right_keys,
  how = "inner",
  output_sheet,
}) {
  try {
    if (left_keys.length !== right_keys.length)
      throw new Error("left_keys and right_keys must have equal length");
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const L = rowObjectsFromSheet(getSheet(wb, left_sheet), 1, Infinity, false);
    const R = rowObjectsFromSheet(getSheet(wb, right_sheet), 1, Infinity, false);
    const keyOf = (row, cols) => cols.map((c) => JSON.stringify(row[c] ?? null)).join("\x1e");
    const rightIndex = new Map();
    for (const r of R.rows) {
      const k = keyOf(r, right_keys);
      if (!rightIndex.has(k)) rightIndex.set(k, []);
      rightIndex.get(k).push(r);
    }
    const outHeaders = [
      ...L.headers,
      ...R.headers.filter((h) => !L.headers.includes(h)).map((h) => (L.headers.includes(h) ? `r_${h}` : h)),
    ];
    const outRows = [];
    const matchedR = new Set();
    for (const l of L.rows) {
      const k = keyOf(l, left_keys);
      const rs = rightIndex.get(k) || [];
      if (rs.length === 0) {
        if (how === "left" || how === "outer")
          outRows.push({ ...Object.fromEntries(outHeaders.map((h) => [h, l[h] ?? null])) });
      } else {
        for (const r of rs) {
          matchedR.add(r);
          const merged = {};
          for (const h of outHeaders) merged[h] = l[h] ?? r[h] ?? null;
          outRows.push(merged);
        }
      }
    }
    if (how === "right" || how === "outer") {
      for (const r of R.rows) {
        if (!matchedR.has(r)) {
          const merged = {};
          for (const h of outHeaders) merged[h] = r[h] ?? null;
          outRows.push(merged);
        }
      }
    }
    const existing = wb.getWorksheet(output_sheet);
    if (existing) wb.removeWorksheet(existing.id);
    const out = wb.addWorksheet(output_sheet);
    out.addRow(outHeaders);
    for (const r of outRows) out.addRow(outHeaders.map((h) => r[h] ?? null));
    await saveWorkbook(wb, fp);
    return jsonOK({ output_sheet, rows: outRows.length, how });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolApplyFormula({ file_path, sheet, range, formula }) {
  try {
    if (!formula.startsWith("=")) throw new Error("Formula must start with '='");
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    const p = parseRange(range);
    // Determine offset from the top-left of the range so relative refs in the formula
    // behave like Excel's "drag to fill".
    const topLeftFormula = formula.slice(1);
    for (let r = p.r1; r <= p.r2; r++) {
      for (let c = p.c1; c <= p.c2; c++) {
        const dr = r - p.r1;
        const dc = c - p.c1;
        const shifted = topLeftFormula.replace(/(\$?)([A-Z]+)(\$?)(\d+)/g, (m, a1, cL, a2, rL) => {
          const colN = cL.split("").reduce((s, ch) => s * 26 + (ch.charCodeAt(0) - 64), 0);
          const rowN = parseInt(rL, 10);
          const newCol = a1 ? colN : colN + dc;
          const newRow = a2 ? rowN : rowN + dr;
          return `${a1}${colToLetters(newCol)}${a2}${newRow}`;
        });
        ws.getCell(r, c).value = { formula: shifted };
      }
    }
    await saveWorkbook(wb, fp);
    return jsonOK({ sheet: ws.name, cells: (p.r2 - p.r1 + 1) * (p.c2 - p.c1 + 1) });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolEvaluateFormulas({ file_path, output_path }) {
  try {
    const fp = argText(file_path);
    const outPath = output_path ? argText(output_path) : fp;
    const wb = await loadWorkbook(fp);
    const sheets = {};
    for (const ws of wb.worksheets) sheets[ws.name] = matrixToAOA(ws);
    const hf = HyperFormula.buildFromSheets(sheets, { licenseKey: "gpl-v3" });
    for (const ws of wb.worksheets) {
      const id = hf.getSheetId(ws.name);
      if (id == null) continue;
      ws.eachRow({ includeEmpty: true }, (row, rIdx) => {
        row.eachCell({ includeEmpty: true }, (cell, cIdx) => {
          if (cell.formula) {
            const v = hf.getCellValue({ sheet: id, row: rIdx - 1, col: cIdx - 1 });
            cell.value = v instanceof Error ? `#ERR:${v.message}` : v;
          }
        });
      });
    }
    await saveWorkbook(wb, outPath);
    return jsonOK({ output: outPath });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolFormatCells({ file_path, sheet, range, number_format, fill_color, font, alignment }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    const p = parseRange(range);
    for (let r = p.r1; r <= p.r2; r++) {
      for (let c = p.c1; c <= p.c2; c++) {
        const cell = ws.getCell(r, c);
        if (number_format) cell.numFmt = number_format;
        if (fill_color)
          cell.fill = { type: "pattern", pattern: "solid", fgColor: { argb: fill_color } };
        if (font) cell.font = { ...(cell.font || {}), ...font, color: font.color ? { argb: font.color } : cell.font?.color };
        if (alignment)
          cell.alignment = {
            ...(cell.alignment || {}),
            horizontal: alignment.horizontal,
            vertical: alignment.vertical,
            wrapText: alignment.wrap,
          };
      }
    }
    await saveWorkbook(wb, fp);
    return jsonOK({ cells_formatted: (p.r2 - p.r1 + 1) * (p.c2 - p.c1 + 1) });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolFreezePanes({ file_path, sheet, rows = 0, columns = 0 }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    ws.views = [{ state: "frozen", xSplit: columns, ySplit: rows, activeCell: "A1" }];
    await saveWorkbook(wb, fp);
    return jsonOK({ frozen: { rows, columns } });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolAutofilter({ file_path, sheet, range }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = getSheet(wb, sheet);
    ws.autoFilter = argText(range);
    await saveWorkbook(wb, fp);
    return jsonOK({ autofilter: range });
  } catch (e) {
    return jsonErr(e);
  }
}

function inferType(vals) {
  let nInt = 0,
    nFloat = 0,
    nBool = 0,
    nDate = 0,
    nString = 0,
    nNull = 0;
  for (const v of vals) {
    if (v == null || v === "") nNull++;
    else if (typeof v === "boolean") nBool++;
    else if (v instanceof Date) nDate++;
    else if (typeof v === "number") {
      if (Number.isInteger(v)) nInt++;
      else nFloat++;
    } else if (typeof v === "string") {
      const n = Number(v);
      if (!Number.isNaN(n) && /^-?\d+$/.test(v.trim())) nInt++;
      else if (!Number.isNaN(n)) nFloat++;
      else if (/^\d{4}-\d{2}-\d{2}/.test(v) && !Number.isNaN(Date.parse(v))) nDate++;
      else nString++;
    } else nString++;
  }
  const total = vals.length;
  if (total === 0 || nNull === total) return "empty";
  const nonNull = total - nNull;
  if (nBool / nonNull > 0.8) return "bool";
  if ((nInt + nFloat) / nonNull > 0.8) return nFloat > 0 ? "float" : "int";
  if (nDate / nonNull > 0.8) return "date";
  return "string";
}

async function toolSummary({ file_path, sheet, header_row = 1 }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    const ws = sheet ? getSheet(wb, sheet) : wb.worksheets[0];
    const { headers, rows } = rowObjectsFromSheet(ws, header_row, Infinity, false);
    const cols = [];
    for (const h of headers) {
      const vals = rows.map((r) => r[h]);
      const nonNull = vals.filter((v) => v != null && v !== "");
      const distinct = new Set(nonNull.map((v) => JSON.stringify(v)));
      const type = inferType(vals);
      const col = {
        name: h,
        type,
        count: vals.length,
        null_count: vals.length - nonNull.length,
        distinct_count: distinct.size,
      };
      if (type === "int" || type === "float") {
        const nums = nonNull.map(Number).filter((v) => !Number.isNaN(v)).sort((a, b) => a - b);
        if (nums.length) {
          col.min = nums[0];
          col.max = nums[nums.length - 1];
          col.mean = nums.reduce((x, y) => x + y, 0) / nums.length;
          col.median = nums[Math.floor(nums.length / 2)];
        }
      } else if (type === "string") {
        const freq = new Map();
        for (const v of nonNull) freq.set(v, (freq.get(v) || 0) + 1);
        col.top_values = Array.from(freq.entries())
          .sort((a, b) => b[1] - a[1])
          .slice(0, 5)
          .map(([value, count]) => ({ value, count }));
      }
      cols.push(col);
    }
    return jsonOK({ sheet: ws.name, row_count: rows.length, columns: cols });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolCSVtoXLSX({ csv_path, xlsx_path, sheet = "Sheet1", delimiter, has_header = true }) {
  try {
    const raw = fs.readFileSync(csv_path, "utf8");
    const delim = delimiter || autodetectCSVDelim(raw.slice(0, 8192));
    const records = csvParse(raw, {
      delimiter: delim,
      columns: false,
      skip_empty_lines: true,
      relax_quotes: true,
      relax_column_count: true,
    });
    const wb = new ExcelJS.Workbook();
    const ws = wb.addWorksheet(sheet);
    for (const row of records) ws.addRow(row);
    await saveWorkbook(wb, xlsx_path);
    return jsonOK({ xlsx_path, rows: records.length, delimiter: delim, has_header });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolXLSXtoCSV({ xlsx_path, csv_path, sheet, delimiter = "," }) {
  try {
    const wb = await loadWorkbook(xlsx_path);
    const ws = sheet ? getSheet(wb, sheet) : wb.worksheets[0];
    const aoa = matrixToAOA(ws);
    const s = csvStringify(aoa, { delimiter });
    const dir = path.dirname(csv_path);
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(csv_path, s, "utf8");
    return jsonOK({ csv_path, rows: aoa.length });
  } catch (e) {
    return jsonErr(e);
  }
}

async function toolWorkbookMetadata({ file_path, mode = "read", ...meta }) {
  try {
    const fp = argText(file_path);
    const wb = await loadWorkbook(fp);
    if (mode === "read") {
      const p = wb.properties || {};
      return jsonOK({
        title: p.title || null,
        subject: p.subject || null,
        creator: p.creator || null,
        last_modified_by: p.lastModifiedBy || null,
        keywords: p.keywords || null,
        description: p.description || null,
        category: p.category || null,
        company: p.company || null,
        created: p.created ? new Date(p.created).toISOString() : null,
        modified: p.modified ? new Date(p.modified).toISOString() : null,
      });
    }
    wb.properties = wb.properties || {};
    const map = {
      title: "title",
      subject: "subject",
      creator: "creator",
      last_modified_by: "lastModifiedBy",
      keywords: "keywords",
      description: "description",
      category: "category",
      company: "company",
    };
    for (const [k, v] of Object.entries(map)) if (meta[k] != null) wb.properties[v] = meta[k];
    await saveWorkbook(wb, fp);
    return jsonOK({ written: true });
  } catch (e) {
    return jsonErr(e);
  }
}

// ---------------- main ----------------

const server = new Server(
  { name: "spreadsheet-ops-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));
server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    return await runTool(name, args || {});
  } catch (e) {
    return jsonErr(e);
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
