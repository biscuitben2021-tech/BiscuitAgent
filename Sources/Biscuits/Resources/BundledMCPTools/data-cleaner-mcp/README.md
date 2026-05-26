# data-cleaner-mcp

MCP server for tabular data cleaning. Schema inference, type coercion, fuzzy dedup, outlier detection, missing-value imputation, string normalization, validation against a rule DSL, row/column profiling, and format auto-repair for CSV / JSONL / JSON / XLSX.

## Why this exists

Agents get handed messy tables constantly — CSV exports with mixed quote escaping, JSONL with one bad line in the middle, XLSX workbooks where the "date" column is 70% ISO dates and 30% Excel serial numbers. The standard answer is "open a notebook and spend an hour," and most agents can't do that. This server gives an LLM a single coherent surface for the 15 operations that solve 95% of tabular cleanup: profile, infer, coerce, dedup (exact + fuzzy), detect outliers, impute, normalize strings, validate, repair format, filter, rename, select, convert.

## Tools
| Tool | What it does |
|---|---|
| `table_profile` | Row count + per-column type (with confidence), null rate, distinct count, numeric stats (min/max/mean/median/stddev/q1/q3), top-5 values for strings. |
| `table_infer_schema` | JSON-schema-like spec from an observed table. Emits `format` hints for date / email / uri / uuid and populates `required` when the column has no empties. |
| `table_coerce_types` | Apply per-column `int | float | bool | date | string` targets; unparseable cells become null (or stay on failure, per flag). |
| `table_dedup_exact` | Remove exact duplicates. Optional subset columns. `keep: first | last`. |
| `table_dedup_fuzzy` | Levenshtein-similarity dedup on string columns. Union-find groups rows above threshold (default 0.85). Canonical representative = longest non-empty. |
| `table_detect_outliers` | Per-column numeric outliers. Methods: `iqr` (Tukey 1.5×IQR), `zscore` (`|z| ≥ t`), `modified-zscore` (MAD-based, robust to non-normal). Returns bounds + row indices. |
| `table_impute_missing` | Fill missing values per column. Strategies: `mean`, `median`, `mode`, `constant`, `ffill`, `bfill`. |
| `table_normalize_strings` | Unicode normalization (NFC/NFD/NFKC/NFKD), trim, whitespace collapse, control-char strip, punct strip, diacritic strip, `lower|upper|title` case. |
| `table_validate` | Rule DSL: `required`, `type`, `regex`, `enum`, `min`/`max`, `minLength`/`maxLength`. Returns per-row errors up to `max_errors`. |
| `table_find_duplicates_key` | Uniqueness-constraint violations on N key columns. Returns offending groups with row indices. |
| `table_repair_format` | Auto-repair malformed CSV (retry delimiters, strip BOM, relax quotes) or JSONL (skip bad lines). Re-emits in the target format. |
| `table_filter` | Row filter over a JSON predicate tree: `eq/ne/lt/le/gt/ge/in/nin/contains/regex/is_null/not_null`, plus `and/or` groups. |
| `table_rename_columns` | Rename columns via a `{old: new}` map. |
| `table_select_columns` | Keep or drop named columns. |
| `table_convert_format` | CSV ↔ TSV ↔ JSONL ↔ JSON ↔ XLSX with delimiter autodetection on input. |

## Install
```bash
cd data-cleaner-mcp
npm install
```

Register in your MCP client config:
```json
{
  "mcpServers": {
    "data-cleaner": {
      "command": "node",
      "args": ["/absolute/path/to/data-cleaner-mcp/src/index.js"]
    }
  }
}
```

## Notes
- CSV delimiter is autodetected by column-count variance across the first 50 lines against `,` `;` `\t` `|`. Explicit `delimiter` / `output_delimiter` overrides.
- `table_dedup_fuzzy` is O(n²) in the comparison count but prunes aggressively on length ratio before computing Levenshtein. Works fine up to ~50k rows. For larger tables, shard on a blocking key first.
- Type inference uses regex probes (ISO dates, email, URL, UUID, phone) + a numeric check. A column is assigned a concrete type only if ≥ 80% of non-empty values match; otherwise it falls back to `string`.
- `table_validate` rules are plain JSON — an agent can construct them from a natural-language spec without needing a separate schema file.
- `table_impute_missing` `ffill` / `bfill` carry values along the original row order. Sort the table first if you need a specific ordering.
- `table_repair_format` is deliberately permissive on CSV (`relax_quotes: true`) and tolerant on JSONL (counts but skips malformed lines). It will not recover corrupted XLSX files — for those, open in Excel and re-save.
- Outputs are written via `fs.writeFileSync` (CSV/JSONL/JSON) or ExcelJS (XLSX). All paths are absolute. The server does no path validation — it trusts its MCP host.
