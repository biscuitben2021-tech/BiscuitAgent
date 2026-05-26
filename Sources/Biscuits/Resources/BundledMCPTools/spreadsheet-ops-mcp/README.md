# spreadsheet-ops-mcp

MCP server for XLSX + CSV operations with the semantics an agent actually needs. Sheet CRUD, range read/write, formulas with re-evaluation, pivots, joins, SQL-over-sheets, dedup, sort, find/replace, summary statistics, cell formatting, freeze panes, autofilter, and CSV↔XLSX conversion with delimiter autodetection.

## Why this exists
"Open this spreadsheet and..." is the single most common business task an agent gets asked. The existing landscape is either a thin pandas wrapper (no formulas, no styling, no XLSX roundtrip) or Excel VBA (not available to an agent). This server gives an LLM one coherent surface: read as objects, write back as formulas or values, run SQL over sheets as if they were tables, preserve styling on roundtrip.

## Tools
| Tool | What it does |
|---|---|
| `sheet_list` | Enumerate sheets with row/col counts. |
| `sheet_read_range` | Read a range in A1 notation (`Sheet1!A1:C10`). Returns 2D array, with optional formula passthrough. |
| `sheet_read_table` | Read a sheet as row objects using header row 1. Header normalization optional (snake_case). |
| `sheet_write_range` | Write a 2D array. Strings beginning with `=` land as formulas. Creates workbook/sheet if missing. |
| `sheet_append_rows` | Append rows at the bottom (after last used row). |
| `sheet_create` / `sheet_delete` / `sheet_rename` | Sheet-level CRUD. |
| `sheet_insert_rows` / `sheet_delete_rows` / `sheet_insert_columns` / `sheet_delete_columns` | Structural mutation. |
| `sheet_find_replace` | Find/replace over a range with regex, match-case, whole-cell options. |
| `sheet_sort` | Multi-column sort with per-column asc/desc. |
| `sheet_dedup` | Remove duplicate rows. Optional subset-column comparison. |
| `sheet_pivot` | GROUP BY + aggregate (sum/count/avg/min/max/countDistinct) into a destination sheet. |
| `sheet_sql` | SELECT over sheets as tables via alasql. DML/DDL keywords rejected. |
| `sheet_join` | inner/left/right/outer join on N key columns between two sheets. |
| `sheet_apply_formula` | Fill a range with a formula; relative refs auto-adjust per cell (drag-to-fill semantics). |
| `sheet_evaluate_formulas` | Re-evaluate every formula in the workbook via HyperFormula and write back cached values. |
| `sheet_format_cells` | Number format (Excel codes), fill color (ARGB), font style, alignment, wrap. |
| `sheet_freeze_panes` | Freeze top N rows / left N columns. |
| `sheet_autofilter` | Apply autofilter to a range. |
| `sheet_summary` | Per-column type inference + null count + distinct count + numeric stats (min/max/mean/median) + top-5 values for string columns. |
| `csv_to_xlsx` / `xlsx_to_csv` | Conversion with CSV delimiter autodetect (`,` / `;` / `\t` / `\|`). |
| `workbook_metadata` | Read/write title, subject, creator, keywords, description, category, company. |

## Install
```bash
cd spreadsheet-ops-mcp
npm install
```

Register in your MCP client config:
```json
{
  "mcpServers": {
    "spreadsheet-ops": {
      "command": "node",
      "args": ["/absolute/path/to/spreadsheet-ops-mcp/src/index.js"]
    }
  }
}
```

## Notes
- Uses ExcelJS for XLSX roundtrip, HyperFormula for formula evaluation (GPL license key — fine for tooling use), alasql for SQL over sheets.
- `sheet_sql` is read-only: only `SELECT` is accepted; `INSERT/UPDATE/DELETE/DROP/CREATE/ALTER/ATTACH/DETACH/PRAGMA` are rejected by a pre-parse regex. Use `sheet_sql` with `output_sheet` to materialize results back into the workbook.
- `sheet_apply_formula` supports absolute references with `$` (e.g. `$A$1` stays fixed).
- CSV writer uses the evaluated value (not the formula text). To preserve formulas in CSV, export via XLSX first.
- All paths are absolute. The server does no path validation — it trusts its MCP host.
