# database-bridge-mcp

Production-grade MCP server that bridges an agent to Postgres, MySQL, SQLite, and MongoDB through a single, read-only-by-default tool surface. Credentials live only in the running session, mutations are gated behind an explicit confirm + audit log, and SQLite `ATTACH`/`DETACH` is blocked on every code path.

## Setup

```bash
cd database-bridge-mcp
npm install
node src/index.js   # stdio MCP server
```

Register in your MCP client (Claude Desktop / Biscuits / Cline) by pointing at `src/index.js` as the command, with `type: stdio`.

## Tools

| Tool | What it does |
|------|-------------|
| `db_connect` | Open a pooled connection for `postgres` / `mysql` / `sqlite` / `mongodb`. Returns a `session_id`. Credentials are held in-memory only. |
| `db_disconnect` | Tear down a session's pool/client. Idempotent. |
| `db_list_sessions` | Enumerate open sessions with sanitized meta (host, user, database, path — never passwords). |
| `db_schema` | Introspect the live DB: tables/collections, columns with types, primary keys, indexes, row-count estimates. Mongo schemas are derived from a 25-doc sample. |
| `db_query` | **Read-only.** SQL engines accept `SELECT` only; any `INSERT`/`UPDATE`/`DELETE`/`DROP`/`ALTER`/`TRUNCATE`/`MERGE`/`ATTACH`/`DETACH`/`CREATE`/`GRANT`/`REVOKE`/`REPLACE`/`RENAME`/`VACUUM`/`REINDEX`/`PRAGMA`/`COPY`/`LOAD`/`CALL`/`EXEC` is rejected by the guard. Mongo uses `find()` only. Rows are capped at `maxRows` (default 1000) with `truncated: true` when exceeded. |
| `db_explain` | Engine-appropriate `EXPLAIN`: Postgres `EXPLAIN (FORMAT JSON)` (or `ANALYZE, FORMAT JSON` when `analyze: true` — note that `ANALYZE` actually executes the query). MySQL `EXPLAIN FORMAT=JSON`. SQLite `EXPLAIN QUERY PLAN`. Mongo `.explain("executionStats")`. |
| `db_index_suggest` | Heuristic regex scan of a `SELECT` that flags columns appearing in `WHERE`/`JOIN ON`/`ORDER BY` but not covered by an existing index or PK. **Not a SQL parser** — noisy on CTEs, subqueries, and window functions. Treat output as a starting point, not a plan. |
| `db_exec_unsafe` | The mutating escape hatch. Requires `confirm: true` AND a human-readable `reason`. Every call is append-written to `audit.log` next to the package (JSONL: ts, sessionId, engine, meta, reason, sql, args, op). `ATTACH`/`DETACH` is blocked even here. |
| `db_transaction` | Run a batch of `SELECT`s inside a single transaction for a consistent snapshot across multiple reads. SQL engines only. The transaction is always rolled back — this tool never commits. |
| `db_diff_schemas` | Compare the live schemas of two sessions. Returns tables/collections added, removed, and changed (plus per-column additions, removals, and type changes). |
| `db_sample` | Random N rows for profiling. Postgres `TABLESAMPLE SYSTEM (1)` with `ORDER BY random()` fallback for small tables; MySQL `ORDER BY RAND()`; SQLite `ORDER BY RANDOM()`; Mongo `$sample`. |

## Safety model

- **Parameter binding is preferred.** `db_query` and `db_exec_unsafe` take `args: []`; drivers bind positionally. Raw-string mode (`raw: true`) is tolerated only when `args` is empty — never both.
- **`multipleStatements` is disabled** on the MySQL pool (defence in depth against stacked-query injection).
- **SQLite `ATTACH`/`DETACH` blocked everywhere.** Mirrors a real vulnerability class in the parent Biscuits project — attaching an arbitrary file path would let an agent read any host file SQLite can open.
- **Password redaction.** Any error text passing through the MCP boundary runs through a redactor that rewrites `scheme://user:PASS@host` → `scheme://user:***@host` and scrubs `password=`/`password:` pairs and `?password=...` URL params.
- **No plaintext credentials on disk.** Sessions are in-memory only. `db_list_sessions` exposes meta only.
- **Query timeout.** Default 30s, max 120s. Applied both via the driver's statement-timeout knob (where available) and via a `Promise.race` fallback so an MCP call never hangs indefinitely.
- **Row caps.** `db_query` caps at `maxRows` (default 1000, max 100000). When capped, the response carries `truncated: true` plus `totalRows`.

## Audit log

`db_exec_unsafe` appends one JSON line per call to `audit.log` in the package directory:

```json
{"ts":"2026-04-23T14:02:11.913Z","tool":"db_exec_unsafe","sessionId":"...","engine":"postgres","meta":{"host":"db.internal","user":"app"},"reason":"backfill new column","sql":"UPDATE users SET role = $1 WHERE id = $2","args":["admin",42]}
```

The file is created with mode `0600`. Rotate it yourself if it grows — this server never truncates or renames it.

## Engine notes

- **Postgres:** uses `pg` pool. `statement_timeout` is applied per-call via `SET LOCAL`. Schema introspection uses `information_schema` + `pg_indexes` + `pg_class.reltuples` for row-count estimates.
- **MySQL:** uses `mysql2/promise`. `max_execution_time` applied per-session. Row-count estimates come from `information_schema.tables.table_rows`.
- **SQLite:** uses `better-sqlite3` (synchronous). `journal_mode=WAL` and `busy_timeout=5000` set at open. Can be opened read-only at the OS level with `readonly: true`. Schema introspection is `sqlite_master` + `PRAGMA table_info` + `PRAGMA index_list`.
- **MongoDB:** uses the official `mongodb` driver. Schema is a 25-doc field-type sample per collection (informational only — Mongo has no fixed schema). Transactions are not exposed through `db_transaction`; use the driver's session API directly if you need multi-document consistency.

## Heuristic limitations: `db_index_suggest`

The suggester is a regex pass over the statement — it extracts column references from `WHERE`, `JOIN ... ON`, and `ORDER BY` clauses, then cross-references against existing indexes and primary keys pulled from `db_schema`. It does NOT:

- Parse CTEs, subqueries, or derived tables
- Understand window functions
- Distinguish correlated vs. uncorrelated predicates
- Consider selectivity or cardinality
- Reason about composite-index column order

Use it to flag obviously missing single-column indexes. For anything more nuanced, pair with `db_explain` and read the plan.
