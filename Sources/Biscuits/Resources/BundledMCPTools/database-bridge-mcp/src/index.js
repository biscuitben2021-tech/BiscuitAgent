#!/usr/bin/env node
// database-bridge-mcp: Production SQL/NoSQL bridge via MCP.
// Read-only by default: db_query / db_explain / db_schema / db_sample / db_index_suggest
// run SELECT-only guards and reject any mutating verb. db_exec_unsafe is the one
// escape hatch — it requires confirm:true, a human-readable reason, and is
// append-written to audit.log next to this file. Session-pooled per engine,
// credentials in-memory only, passwords redacted in any error surface,
// SQLite ATTACH/DETACH blocked (mirrors a real vuln class in the parent project).
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import pg from "pg";
import mysql from "mysql2/promise";
import Database from "better-sqlite3";
import { MongoClient } from "mongodb";
import { randomUUID } from "node:crypto";
import { appendFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const { Pool: PgPool } = pg;

const __filename = fileURLToPath(import.meta.url);
const __dirname = dirname(__filename);
const AUDIT_LOG_PATH = join(__dirname, "..", "audit.log");

// --- session registry ------------------------------------------------------

/**
 * Each entry: {
 *   engine: "postgres" | "mysql" | "sqlite" | "mongodb",
 *   pool: <driver-specific pool or client>,
 *   meta: { host?, database?, user?, path? } -- sanitized, never passwords
 * }
 */
const sessions = new Map();

// --- helpers ---------------------------------------------------------------

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${redact(String(msg))}`)] };
}

// Redact embedded passwords in connection-URI-shaped strings, as well as any
// `password: "..."` pairs that might leak through driver errors.
function redact(s) {
  if (!s) return s;
  let out = String(s);
  // scheme://user:pass@host  ->  scheme://user:***@host
  out = out.replace(/([a-zA-Z][a-zA-Z0-9+.-]*:\/\/)([^:/\s@]+):([^@\s]+)@/g, "$1$2:***@");
  // password=... or password: "..."
  out = out.replace(/(password\s*[:=]\s*)(['"]?)([^\s'",}]+)\2/gi, "$1$2***$2");
  // Mongo option style ?authSource=...&password=xyz
  out = out.replace(/([?&]password=)[^&\s]+/gi, "$1***");
  return out;
}

// Word-boundary, case-insensitive match against mutating verbs. We intentionally
// match the keyword anywhere in the statement rather than only the first token,
// because compound queries (e.g. SELECT ... ; DELETE ...) are often sent as a
// single string. Identifiers that merely contain these substrings (e.g. a
// column named `created_at` — does NOT match CREATE thanks to \b) are fine.
const MUTATING_VERBS = /\b(INSERT|UPDATE|DELETE|DROP|ALTER|TRUNCATE|MERGE|ATTACH|DETACH|CREATE|GRANT|REVOKE|REPLACE|RENAME|VACUUM|REINDEX|PRAGMA|COPY|LOAD|CALL|EXEC|EXECUTE)\b/i;
const ATTACH_DETACH = /\b(ATTACH|DETACH)\b/i;

function stripComments(sql) {
  // -- line comments
  let out = sql.replace(/--[^\n]*/g, " ");
  // /* block comments */ (non-nesting, which is what Postgres/MySQL/SQLite accept)
  out = out.replace(/\/\*[\s\S]*?\*\//g, " ");
  return out;
}

function assertReadOnly(sql) {
  const cleaned = stripComments(sql);
  // Strip string literals before verb-scan so a SELECT like
  //   SELECT 'DROP ME' AS label FROM t
  // is not falsely flagged.
  const noStrings = cleaned.replace(/'(?:[^']|'')*'/g, "''").replace(/"(?:[^"]|"")*"/g, '""');
  if (MUTATING_VERBS.test(noStrings)) {
    throw new Error("Read-only guard: query contains a mutating verb. Use db_exec_unsafe for mutations.");
  }
  if (ATTACH_DETACH.test(noStrings)) {
    throw new Error("ATTACH/DETACH is blocked in read paths (host-file disclosure vector).");
  }
}

function assertNoAttachDetach(sql) {
  const cleaned = stripComments(sql);
  const noStrings = cleaned.replace(/'(?:[^']|'')*'/g, "''").replace(/"(?:[^"]|"")*"/g, '""');
  if (ATTACH_DETACH.test(noStrings)) {
    throw new Error("ATTACH/DETACH is blocked even in db_exec_unsafe (mounts arbitrary host files).");
  }
}

function getSession(id) {
  const s = sessions.get(id);
  if (!s) throw new Error(`Unknown session_id: ${id}`);
  return s;
}

// Race a promise against a timeout. We deliberately do NOT cancel the inner
// driver operation on timeout — that is each driver's responsibility via its
// own statement-timeout knobs — but we DO stop waiting so the MCP call returns.
function withTimeout(promise, ms, label) {
  let t;
  const timer = new Promise((_, reject) => {
    t = setTimeout(() => reject(new Error(`${label} exceeded ${ms}ms timeout`)), ms);
  });
  return Promise.race([promise, timer]).finally(() => clearTimeout(t));
}

function capRows(rows, max) {
  const limit = Math.max(1, Math.min(max ?? 1000, 100000));
  if (!Array.isArray(rows)) return { rows, truncated: false };
  if (rows.length <= limit) return { rows, truncated: false, returnedRows: rows.length };
  return { rows: rows.slice(0, limit), truncated: true, returnedRows: limit, totalRows: rows.length };
}

async function auditLog(entry) {
  const line = JSON.stringify({ ts: new Date().toISOString(), ...entry }) + "\n";
  try {
    await appendFile(AUDIT_LOG_PATH, line, { encoding: "utf8", mode: 0o600 });
  } catch (err) {
    // Never let a logging failure mask the actual tool result.
    console.error("audit log write failed:", redact(err?.message ?? String(err)));
  }
}

// --- engine-specific helpers ----------------------------------------------

async function openPostgres(opts) {
  const pool = new PgPool({
    host: opts.host,
    port: opts.port ?? 5432,
    user: opts.user,
    password: opts.password,
    database: opts.database,
    ssl: opts.ssl ?? undefined,
    connectionString: opts.connectionString,
    max: opts.poolMax ?? 5,
    idleTimeoutMillis: 30_000,
    connectionTimeoutMillis: 10_000,
  });
  // Smoke test the pool so bad creds fail at connect time, not first query.
  const client = await pool.connect();
  try { await client.query("SELECT 1"); } finally { client.release(); }
  return {
    engine: "postgres",
    pool,
    meta: sanitizeMeta({ host: opts.host, port: opts.port, user: opts.user, database: opts.database }),
  };
}

async function openMysql(opts) {
  const pool = mysql.createPool({
    host: opts.host,
    port: opts.port ?? 3306,
    user: opts.user,
    password: opts.password,
    database: opts.database,
    uri: opts.connectionString,
    connectionLimit: opts.poolMax ?? 5,
    connectTimeout: 10_000,
    waitForConnections: true,
    multipleStatements: false, // defence in depth against stacked-query injection
  });
  const conn = await pool.getConnection();
  try { await conn.query("SELECT 1"); } finally { conn.release(); }
  return {
    engine: "mysql",
    pool,
    meta: sanitizeMeta({ host: opts.host, port: opts.port, user: opts.user, database: opts.database }),
  };
}

function openSqlite(opts) {
  if (!opts.path) throw new Error("sqlite requires { path: '...' }");
  const db = new Database(opts.path, { readonly: opts.readonly ?? false, fileMustExist: opts.fileMustExist ?? false });
  // Nudge SQLite toward safer defaults for an agent-driven workload.
  try { db.pragma("journal_mode = WAL"); } catch { /* best-effort */ }
  db.pragma("busy_timeout = 5000");
  return {
    engine: "sqlite",
    pool: db, // better-sqlite3 is synchronous, single handle == the "pool"
    meta: sanitizeMeta({ path: opts.path, readonly: !!opts.readonly }),
  };
}

async function openMongo(opts) {
  const uri = opts.connectionString ?? (() => {
    if (!opts.host || !opts.database) throw new Error("mongodb requires connectionString OR host+database");
    const auth = opts.user ? `${encodeURIComponent(opts.user)}:${encodeURIComponent(opts.password ?? "")}@` : "";
    const port = opts.port ?? 27017;
    return `mongodb://${auth}${opts.host}:${port}/${opts.database}`;
  })();
  const client = new MongoClient(uri, {
    serverSelectionTimeoutMS: 10_000,
    socketTimeoutMS: 30_000,
    maxPoolSize: opts.poolMax ?? 5,
  });
  await client.connect();
  // Ping so a bad URI surfaces immediately.
  await client.db(opts.database ?? "admin").command({ ping: 1 });
  return {
    engine: "mongodb",
    pool: client,
    meta: sanitizeMeta({ host: opts.host, port: opts.port, user: opts.user, database: opts.database }),
    defaultDb: opts.database,
  };
}

function sanitizeMeta(m) {
  // Ensure we never accidentally persist a password key even if the caller
  // smuggled one in on an unexpected field.
  const clean = {};
  for (const [k, v] of Object.entries(m)) {
    if (/pass|secret|token/i.test(k)) continue;
    clean[k] = v;
  }
  return clean;
}

async function closeSession(id) {
  const s = sessions.get(id);
  if (!s) return false;
  try {
    if (s.engine === "postgres") await s.pool.end();
    else if (s.engine === "mysql") await s.pool.end();
    else if (s.engine === "sqlite") s.pool.close();
    else if (s.engine === "mongodb") await s.pool.close();
  } catch (err) {
    console.error("close session error:", redact(err?.message ?? String(err)));
  }
  sessions.delete(id);
  return true;
}

// --- schema discovery ------------------------------------------------------

async function introspectPostgres(session, schemaName) {
  const schema = schemaName ?? "public";
  const client = await session.pool.connect();
  try {
    const tables = (await client.query(
      `SELECT table_name FROM information_schema.tables
       WHERE table_schema = $1 AND table_type IN ('BASE TABLE','VIEW')
       ORDER BY table_name`,
      [schema],
    )).rows.map((r) => r.table_name);

    const out = [];
    for (const t of tables) {
      const cols = (await client.query(
        `SELECT column_name, data_type, is_nullable, column_default
         FROM information_schema.columns
         WHERE table_schema = $1 AND table_name = $2
         ORDER BY ordinal_position`,
        [schema, t],
      )).rows;
      const pks = (await client.query(
        `SELECT a.attname AS column_name
         FROM pg_index i
         JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
         WHERE i.indrelid = ($1 || '.' || $2)::regclass AND i.indisprimary`,
        [schema, t],
      )).rows.map((r) => r.column_name);
      const idx = (await client.query(
        `SELECT indexname, indexdef FROM pg_indexes
         WHERE schemaname = $1 AND tablename = $2`,
        [schema, t],
      )).rows;
      const rowCount = (await client.query(
        `SELECT reltuples::bigint AS estimate
         FROM pg_class WHERE oid = ($1 || '.' || $2)::regclass`,
        [schema, t],
      )).rows[0]?.estimate ?? null;
      out.push({
        table: t,
        columns: cols.map((c) => ({
          name: c.column_name, type: c.data_type,
          nullable: c.is_nullable === "YES", default: c.column_default,
        })),
        primaryKey: pks,
        indexes: idx.map((i) => ({ name: i.indexname, definition: i.indexdef })),
        estimatedRows: rowCount == null ? null : Number(rowCount),
      });
    }
    return { schema, tables: out };
  } finally {
    client.release();
  }
}

async function introspectMysql(session, schemaName) {
  const db = schemaName ?? session.meta.database;
  if (!db) throw new Error("mysql schema introspection requires a database name");
  const [tables] = await session.pool.query(
    `SELECT table_name FROM information_schema.tables
     WHERE table_schema = ? AND table_type IN ('BASE TABLE','VIEW')
     ORDER BY table_name`,
    [db],
  );
  const out = [];
  for (const row of tables) {
    const t = row.table_name ?? row.TABLE_NAME;
    const [cols] = await session.pool.query(
      `SELECT column_name, data_type, is_nullable, column_default, column_key
       FROM information_schema.columns
       WHERE table_schema = ? AND table_name = ?
       ORDER BY ordinal_position`,
      [db, t],
    );
    const [idx] = await session.pool.query(
      `SELECT index_name, column_name, non_unique
       FROM information_schema.statistics
       WHERE table_schema = ? AND table_name = ?
       ORDER BY index_name, seq_in_index`,
      [db, t],
    );
    const [stats] = await session.pool.query(
      `SELECT table_rows FROM information_schema.tables WHERE table_schema = ? AND table_name = ?`,
      [db, t],
    );
    const indexGroups = new Map();
    for (const r of idx) {
      const name = r.index_name ?? r.INDEX_NAME;
      if (!indexGroups.has(name)) indexGroups.set(name, { name, columns: [], unique: (r.non_unique ?? r.NON_UNIQUE) === 0 });
      indexGroups.get(name).columns.push(r.column_name ?? r.COLUMN_NAME);
    }
    const pk = cols.filter((c) => (c.column_key ?? c.COLUMN_KEY) === "PRI").map((c) => c.column_name ?? c.COLUMN_NAME);
    out.push({
      table: t,
      columns: cols.map((c) => ({
        name: c.column_name ?? c.COLUMN_NAME,
        type: c.data_type ?? c.DATA_TYPE,
        nullable: (c.is_nullable ?? c.IS_NULLABLE) === "YES",
        default: c.column_default ?? c.COLUMN_DEFAULT,
      })),
      primaryKey: pk,
      indexes: [...indexGroups.values()],
      estimatedRows: Number(stats[0]?.table_rows ?? stats[0]?.TABLE_ROWS ?? 0),
    });
  }
  return { schema: db, tables: out };
}

function introspectSqlite(session) {
  const db = session.pool;
  const tables = db.prepare(
    `SELECT name FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name`,
  ).all().map((r) => r.name);
  const out = [];
  for (const t of tables) {
    // `table_info` + `index_list` are pragma-style virtual tables. They only
    // accept the identifier inline, but SQLite won't parameter-bind an
    // identifier — we guard by re-matching against the `tables` list we just
    // pulled from sqlite_master (so no user string ever reaches this path).
    if (!/^[A-Za-z0-9_]+$/.test(t)) continue;
    const cols = db.prepare(`PRAGMA table_info(${t})`).all();
    const idxRows = db.prepare(`PRAGMA index_list(${t})`).all();
    const idx = idxRows.map((ix) => {
      const info = db.prepare(`PRAGMA index_info(${ix.name})`).all();
      return { name: ix.name, unique: !!ix.unique, columns: info.map((i) => i.name) };
    });
    const rowCount = db.prepare(`SELECT COUNT(*) AS n FROM ${t}`).get()?.n ?? null;
    out.push({
      table: t,
      columns: cols.map((c) => ({ name: c.name, type: c.type, nullable: !c.notnull, default: c.dflt_value })),
      primaryKey: cols.filter((c) => c.pk > 0).sort((a, b) => a.pk - b.pk).map((c) => c.name),
      indexes: idx,
      estimatedRows: rowCount,
    });
  }
  return { schema: "main", tables: out };
}

async function introspectMongo(session, dbName) {
  const name = dbName ?? session.defaultDb;
  if (!name) throw new Error("mongodb schema introspection requires a database name");
  const db = session.pool.db(name);
  const collections = await db.listCollections().toArray();
  const out = [];
  for (const c of collections) {
    const col = db.collection(c.name);
    const idx = await col.indexes();
    const count = await col.estimatedDocumentCount();
    // Mongo has no fixed schema — we sample up to 25 docs and union their keys
    // with their observed BSON types. Good enough for orientation, not a contract.
    const sample = await col.find({}, { limit: 25 }).toArray();
    const fields = new Map();
    for (const doc of sample) {
      for (const [k, v] of Object.entries(doc)) {
        const type = Array.isArray(v) ? "array" : (v === null ? "null" : typeof v === "object" ? (v._bsontype ?? "object") : typeof v);
        if (!fields.has(k)) fields.set(k, new Set());
        fields.get(k).add(type);
      }
    }
    out.push({
      collection: c.name,
      fields: [...fields.entries()].map(([k, types]) => ({ name: k, types: [...types] })),
      indexes: idx.map((i) => ({ name: i.name, key: i.key, unique: !!i.unique })),
      estimatedDocs: count,
    });
  }
  return { schema: name, collections: out };
}

// --- query execution -------------------------------------------------------

async function runQueryPostgres(session, sql, args, opts) {
  const client = await session.pool.connect();
  try {
    if (opts.timeoutMs) await client.query(`SET LOCAL statement_timeout = ${Number(opts.timeoutMs) | 0}`);
    const res = await client.query(sql, args);
    return { rows: res.rows, fields: res.fields?.map((f) => ({ name: f.name, dataTypeID: f.dataTypeID })) };
  } finally {
    client.release();
  }
}

async function runQueryMysql(session, sql, args, opts) {
  const conn = await session.pool.getConnection();
  try {
    if (opts.timeoutMs) await conn.query(`SET SESSION max_execution_time = ?`, [Number(opts.timeoutMs) | 0]);
    const [rows, fields] = await conn.query({ sql, values: args ?? [], timeout: opts.timeoutMs });
    return { rows, fields: Array.isArray(fields) ? fields.map((f) => ({ name: f.name })) : [] };
  } finally {
    conn.release();
  }
}

function runQuerySqlite(session, sql, args) {
  const db = session.pool;
  // better-sqlite3 distinguishes prepare/all vs prepare/run. For SELECT we
  // always want .all(); reader determines that via the statement's `reader`
  // flag, which it sets by asking SQLite whether the statement returns rows.
  const stmt = db.prepare(sql);
  if (!stmt.reader) {
    throw new Error("SQLite statement does not return rows — use db_exec_unsafe for mutations.");
  }
  const rows = args && args.length ? stmt.all(...args) : stmt.all();
  return { rows, fields: stmt.columns().map((c) => ({ name: c.name, type: c.type })) };
}

async function runFindMongo(session, args) {
  const db = session.pool.db(args.database ?? session.defaultDb);
  if (!args.collection) throw new Error("mongodb query requires { collection }");
  const col = db.collection(args.collection);
  const cursor = col.find(args.filter ?? {}, {
    projection: args.projection,
    sort: args.sort,
    limit: args.limit ?? 1000,
    skip: args.skip,
  });
  const rows = await cursor.toArray();
  return { rows };
}

// --- index suggestion (heuristic, NOT a real planner) ---------------------

// We extract candidate column names from WHERE / JOIN / ORDER BY clauses with
// a regex-only scan. This is a *heuristic* — it intentionally does NOT parse
// the SQL tree. Document the limitation loudly in the README so callers don't
// mistake this for a planner.
function suggestIndexes(sql, schemaTables) {
  const cleaned = stripComments(sql).replace(/\s+/g, " ");
  const tableNames = new Set((schemaTables ?? []).map((t) => t.table ?? t.collection).filter(Boolean));

  // Pull out `FROM <t>` and `JOIN <t>` tokens. Multi-word table refs
  // (schema.table) are preserved whole; aliases are dropped.
  const usedTables = new Set();
  for (const m of cleaned.matchAll(/\b(?:FROM|JOIN)\s+([A-Za-z0-9_.`"]+)/gi)) {
    const raw = m[1].replace(/[`"]/g, "");
    const bare = raw.includes(".") ? raw.split(".").pop() : raw;
    if (tableNames.size === 0 || tableNames.has(bare)) usedTables.add(bare);
  }

  const whereCols = new Set();
  const orderCols = new Set();
  const joinCols = new Set();

  // WHERE ... (stop at GROUP/ORDER/LIMIT/HAVING/UNION/;)
  const whereMatch = cleaned.match(/\bWHERE\b([\s\S]*?)(?=\bGROUP\b|\bORDER\b|\bLIMIT\b|\bHAVING\b|\bUNION\b|;|$)/i);
  if (whereMatch) {
    for (const m of whereMatch[1].matchAll(/([A-Za-z_][A-Za-z0-9_.`"]*)\s*(=|<|>|<=|>=|<>|!=|\bLIKE\b|\bIN\b|\bBETWEEN\b)/gi)) {
      whereCols.add(stripIdent(m[1]));
    }
  }

  // ORDER BY cols
  const orderMatch = cleaned.match(/\bORDER\s+BY\b([\s\S]*?)(?=\bLIMIT\b|\bUNION\b|;|$)/i);
  if (orderMatch) {
    for (const col of orderMatch[1].split(",")) {
      const token = col.trim().split(/\s+/)[0];
      if (token) orderCols.add(stripIdent(token));
    }
  }

  // JOIN ... ON a.x = b.y
  for (const m of cleaned.matchAll(/\bON\b\s+([A-Za-z_][A-Za-z0-9_.`"]*)\s*=\s*([A-Za-z_][A-Za-z0-9_.`"]*)/gi)) {
    joinCols.add(stripIdent(m[1]));
    joinCols.add(stripIdent(m[2]));
  }

  // Build a set of already-indexed (table, column) pairs.
  const indexedPairs = new Set();
  for (const t of schemaTables ?? []) {
    const name = t.table ?? t.collection;
    for (const idx of t.indexes ?? []) {
      const cols = idx.columns ?? (idx.key ? Object.keys(idx.key) : []);
      for (const c of cols) indexedPairs.add(`${name}.${c}`);
      if (cols[0]) indexedPairs.add(`${name}.${cols[0]}`); // leftmost-prefix
    }
    for (const pk of t.primaryKey ?? []) indexedPairs.add(`${name}.${pk}`);
  }

  const suggestions = [];
  const addIfUnindexed = (col, reason) => {
    // col may be `table.col` or bare `col`. If bare, we associate with every
    // used table (the heuristic can't disambiguate without a parser).
    if (col.includes(".")) {
      if (!indexedPairs.has(col)) {
        const [table, column] = col.split(".");
        suggestions.push({ table, column, reason, sql: `CREATE INDEX idx_${table}_${column} ON ${table} (${column});` });
      }
    } else {
      for (const t of usedTables) {
        const pair = `${t}.${col}`;
        if (!indexedPairs.has(pair)) {
          suggestions.push({ table: t, column: col, reason, sql: `CREATE INDEX idx_${t}_${col} ON ${t} (${col});` });
        }
      }
    }
  };

  for (const c of whereCols) addIfUnindexed(c, "appears in WHERE predicate");
  for (const c of joinCols) addIfUnindexed(c, "appears in JOIN condition");
  for (const c of orderCols) addIfUnindexed(c, "appears in ORDER BY");

  // Dedupe identical suggestions.
  const seen = new Set();
  return suggestions.filter((s) => {
    const key = `${s.table}.${s.column}.${s.reason}`;
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
}

function stripIdent(s) {
  return s.replace(/[`"]/g, "").trim();
}

// --- tool definitions ------------------------------------------------------

const ENGINE_ENUM = ["postgres", "mysql", "sqlite", "mongodb"];

const connectionSchema = {
  type: "object",
  properties: {
    engine: { type: "string", enum: ENGINE_ENUM },
    connectionString: { type: "string", description: "Full URI (optional — alternative to host/user/password)." },
    host: { type: "string" },
    port: { type: "number" },
    user: { type: "string" },
    password: { type: "string" },
    database: { type: "string" },
    path: { type: "string", description: "SQLite: absolute path to the .db file." },
    readonly: { type: "boolean", description: "SQLite: open read-only at OS level." },
    ssl: { type: "object", description: "Postgres: pg-style SSL options." },
    poolMax: { type: "number", default: 5 },
    fileMustExist: { type: "boolean", description: "SQLite: fail if the path doesn't exist." },
  },
  required: ["engine"],
};

const TOOLS = [
  {
    name: "db_connect",
    description:
      "Open a pooled connection for one of postgres|mysql|sqlite|mongodb. Credentials live in-session only; no disk persistence. Returns { session_id, engine, meta }.",
    inputSchema: connectionSchema,
  },
  {
    name: "db_disconnect",
    description: "Close the pool/client for a given session_id. Idempotent.",
    inputSchema: { type: "object", required: ["session_id"], properties: { session_id: { type: "string" } } },
  },
  {
    name: "db_list_sessions",
    description: "List active sessions with engine and sanitized meta (never exposes passwords).",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "db_schema",
    description:
      "Introspect the live database: tables/collections, columns with types, primary keys, indexes, and row-count estimates.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        schema: { type: "string", description: "Postgres schema name (default: 'public') or Mongo DB name." },
      },
    },
  },
  {
    name: "db_query",
    description:
      "Run a read-only query. SQL engines accept SELECT only; any INSERT/UPDATE/DELETE/DROP/ALTER/TRUNCATE/MERGE/ATTACH/DETACH/CREATE/GRANT/REVOKE is rejected by regex guard. Mongo accepts find() only. Rows are capped at maxRows (default 1000) with { truncated: true } when capped.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        sql: { type: "string", description: "SQL SELECT (postgres/mysql/sqlite)." },
        args: { type: "array", description: "Positional parameters for the driver. Preferred over string interpolation." },
        raw: { type: "boolean", description: "Allow raw string mode (no param binding). Requires args is empty." },
        collection: { type: "string", description: "MongoDB collection name." },
        database: { type: "string", description: "MongoDB DB name override." },
        filter: { type: "object", description: "MongoDB find filter." },
        projection: { type: "object" },
        sort: { type: "object" },
        limit: { type: "number" },
        skip: { type: "number" },
        maxRows: { type: "number", default: 1000 },
        timeoutMs: { type: "number", default: 30000 },
      },
    },
  },
  {
    name: "db_explain",
    description:
      "Wrap a SELECT with the engine-appropriate EXPLAIN. Postgres: EXPLAIN (FORMAT JSON) or EXPLAIN (ANALYZE, FORMAT JSON) when analyze:true (note: ANALYZE actually executes the query). MySQL: EXPLAIN FORMAT=JSON. SQLite: EXPLAIN QUERY PLAN. MongoDB: explain('executionStats') on a find().",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        sql: { type: "string" },
        args: { type: "array" },
        analyze: { type: "boolean", default: false },
        collection: { type: "string" },
        filter: { type: "object" },
        sort: { type: "object" },
        timeoutMs: { type: "number", default: 30000 },
      },
    },
  },
  {
    name: "db_index_suggest",
    description:
      "Given a SELECT and the live schema, suggest indexes for columns that appear in WHERE / JOIN ON / ORDER BY but aren't already covered by an index or the primary key. Heuristic regex pass — NOT a full SQL parser. Do not use on SELECTs with subqueries / CTEs / window functions without review.",
    inputSchema: {
      type: "object",
      required: ["session_id", "sql"],
      properties: {
        session_id: { type: "string" },
        sql: { type: "string" },
        schema: { type: "string", description: "Schema/database name to introspect for the suggestion pass." },
      },
    },
  },
  {
    name: "db_exec_unsafe",
    description:
      "MUTATING escape hatch. Runs INSERT/UPDATE/DELETE/DDL on SQL engines and insertOne/updateOne/deleteOne/bulkWrite on MongoDB. REQUIRES { confirm: true } AND { reason: string }. Every call is append-logged to audit.log in the package directory (sql, args, session meta, reason, timestamp). ATTACH/DETACH is blocked even here.",
    inputSchema: {
      type: "object",
      required: ["session_id", "confirm", "reason"],
      properties: {
        session_id: { type: "string" },
        confirm: { type: "boolean", enum: [true], description: "Must be literally true." },
        reason: { type: "string", description: "Why this mutation is needed. Logged verbatim to audit.log." },
        sql: { type: "string" },
        args: { type: "array" },
        // MongoDB-specific
        collection: { type: "string" },
        database: { type: "string" },
        op: { type: "string", enum: ["insertOne", "updateOne", "deleteOne", "bulkWrite"] },
        doc: { type: "object" },
        filter: { type: "object" },
        update: { type: "object" },
        operations: { type: "array", description: "Mongo bulkWrite ops array." },
        timeoutMs: { type: "number", default: 30000 },
      },
    },
  },
  {
    name: "db_transaction",
    description:
      "Run a batch of read-only queries inside a single transaction (consistent snapshot across multiple SELECTs). SQL engines only — MongoDB not supported here. Rolls back at the end regardless; this tool never commits. Each query in `queries` is { sql, args? }.",
    inputSchema: {
      type: "object",
      required: ["session_id", "queries"],
      properties: {
        session_id: { type: "string" },
        queries: {
          type: "array",
          items: {
            type: "object",
            required: ["sql"],
            properties: { sql: { type: "string" }, args: { type: "array" }, maxRows: { type: "number" } },
          },
        },
        timeoutMs: { type: "number", default: 30000 },
      },
    },
  },
  {
    name: "db_diff_schemas",
    description:
      "Compare the live schemas of two sessions. Returns tables/collections added, removed, and changed (column additions/removals/type-changes).",
    inputSchema: {
      type: "object",
      required: ["session_a", "session_b"],
      properties: {
        session_a: { type: "string" },
        session_b: { type: "string" },
        schema_a: { type: "string" },
        schema_b: { type: "string" },
      },
    },
  },
  {
    name: "db_sample",
    description:
      "Return a random N rows from a table/collection for quick profiling. Uses engine-appropriate randomness: Postgres TABLESAMPLE SYSTEM, MySQL ORDER BY RAND(), SQLite ORDER BY RANDOM(), Mongo $sample aggregation.",
    inputSchema: {
      type: "object",
      required: ["session_id"],
      properties: {
        session_id: { type: "string" },
        table: { type: "string", description: "SQL table name." },
        collection: { type: "string", description: "Mongo collection." },
        database: { type: "string" },
        n: { type: "number", default: 10 },
        timeoutMs: { type: "number", default: 30000 },
      },
    },
  },
];

// --- dispatch --------------------------------------------------------------

const server = new Server(
  { name: "database-bridge-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "db_connect": {
        if (!ENGINE_ENUM.includes(args.engine)) return errText(`engine must be one of ${ENGINE_ENUM.join("|")}`);
        let session;
        if (args.engine === "postgres") session = await openPostgres(args);
        else if (args.engine === "mysql") session = await openMysql(args);
        else if (args.engine === "sqlite") session = openSqlite(args);
        else if (args.engine === "mongodb") session = await openMongo(args);
        const sessionID = randomUUID();
        sessions.set(sessionID, session);
        return { content: [argText({ session_id: sessionID, engine: session.engine, meta: session.meta })] };
      }

      case "db_disconnect": {
        const ok = await closeSession(args.session_id);
        return { content: [argText({ closed: ok })] };
      }

      case "db_list_sessions": {
        const list = [...sessions.entries()].map(([id, s]) => ({ session_id: id, engine: s.engine, meta: s.meta }));
        return { content: [argText({ count: list.length, sessions: list })] };
      }

      case "db_schema": {
        const s = getSession(args.session_id);
        let result;
        if (s.engine === "postgres") result = await introspectPostgres(s, args.schema);
        else if (s.engine === "mysql") result = await introspectMysql(s, args.schema);
        else if (s.engine === "sqlite") result = introspectSqlite(s);
        else if (s.engine === "mongodb") result = await introspectMongo(s, args.schema);
        return { content: [argText(result)] };
      }

      case "db_query": {
        const s = getSession(args.session_id);
        const timeoutMs = Math.min(Math.max(1000, args.timeoutMs ?? 30_000), 120_000);

        if (s.engine === "mongodb") {
          const { rows } = await withTimeout(runFindMongo(s, args), timeoutMs, "db_query");
          return { content: [argText(capRows(rows, args.maxRows))] };
        }

        if (!args.sql || typeof args.sql !== "string") return errText("sql is required for SQL engines");
        assertReadOnly(args.sql);

        // Param binding is strongly preferred. When `raw: true`, we tolerate a
        // no-args string mode — but still refuse mutations via the guard above.
        if (args.args && args.args.length > 0 && args.raw) {
          return errText("raw:true and args are mutually exclusive — use one or the other");
        }

        let result;
        if (s.engine === "postgres") {
          result = await withTimeout(runQueryPostgres(s, args.sql, args.args ?? [], { timeoutMs }), timeoutMs, "db_query");
        } else if (s.engine === "mysql") {
          result = await withTimeout(runQueryMysql(s, args.sql, args.args ?? [], { timeoutMs }), timeoutMs, "db_query");
        } else if (s.engine === "sqlite") {
          result = await withTimeout(Promise.resolve().then(() => runQuerySqlite(s, args.sql, args.args ?? [])), timeoutMs, "db_query");
        }
        const capped = capRows(result.rows, args.maxRows);
        return { content: [argText({ ...capped, fields: result.fields })] };
      }

      case "db_explain": {
        const s = getSession(args.session_id);
        const timeoutMs = Math.min(Math.max(1000, args.timeoutMs ?? 30_000), 120_000);

        if (s.engine === "mongodb") {
          const db = s.pool.db(args.database ?? s.defaultDb);
          if (!args.collection) return errText("collection required for mongo explain");
          const plan = await db.collection(args.collection)
            .find(args.filter ?? {}, { sort: args.sort })
            .explain("executionStats");
          return { content: [argText(plan)] };
        }

        if (!args.sql) return errText("sql is required");
        assertReadOnly(args.sql);

        let wrapped;
        if (s.engine === "postgres") {
          wrapped = args.analyze
            ? `EXPLAIN (ANALYZE, FORMAT JSON) ${args.sql}`
            : `EXPLAIN (FORMAT JSON) ${args.sql}`;
          const { rows } = await withTimeout(runQueryPostgres(s, wrapped, args.args ?? [], { timeoutMs }), timeoutMs, "db_explain");
          return { content: [argText(rows[0]?.["QUERY PLAN"] ?? rows)] };
        }
        if (s.engine === "mysql") {
          wrapped = `EXPLAIN FORMAT=JSON ${args.sql}`;
          const { rows } = await withTimeout(runQueryMysql(s, wrapped, args.args ?? [], { timeoutMs }), timeoutMs, "db_explain");
          // mysql2 returns `{ EXPLAIN: "<json>" }`; parse if possible.
          const payload = rows[0]?.EXPLAIN ?? rows[0]?.explain ?? rows;
          let parsed = payload;
          try { parsed = typeof payload === "string" ? JSON.parse(payload) : payload; } catch { /* keep raw */ }
          return { content: [argText(parsed)] };
        }
        if (s.engine === "sqlite") {
          const rows = s.pool.prepare(`EXPLAIN QUERY PLAN ${args.sql}`).all(...(args.args ?? []));
          return { content: [argText({ plan: rows })] };
        }
        return errText(`db_explain not supported for engine ${s.engine}`);
      }

      case "db_index_suggest": {
        const s = getSession(args.session_id);
        if (!args.sql) return errText("sql is required");
        assertReadOnly(args.sql);
        let schemaInfo;
        if (s.engine === "postgres") schemaInfo = await introspectPostgres(s, args.schema);
        else if (s.engine === "mysql") schemaInfo = await introspectMysql(s, args.schema);
        else if (s.engine === "sqlite") schemaInfo = introspectSqlite(s);
        else return errText(`db_index_suggest not supported for engine ${s.engine}`);
        const suggestions = suggestIndexes(args.sql, schemaInfo.tables);
        return { content: [argText({
          engine: s.engine,
          heuristic: "regex-only WHERE/JOIN/ORDER BY scan — NOT a SQL parser; review before applying",
          schema: schemaInfo.schema,
          suggestions,
        })] };
      }

      case "db_exec_unsafe": {
        const s = getSession(args.session_id);
        if (args.confirm !== true) return errText("confirm:true required");
        if (!args.reason || typeof args.reason !== "string" || args.reason.trim().length < 3) {
          return errText("reason (>=3 chars) required");
        }
        const timeoutMs = Math.min(Math.max(1000, args.timeoutMs ?? 30_000), 120_000);

        await auditLog({
          tool: "db_exec_unsafe",
          sessionId: args.session_id,
          engine: s.engine,
          meta: s.meta,
          reason: args.reason,
          sql: args.sql ? args.sql.slice(0, 4000) : undefined,
          args: args.args ? args.args.slice(0, 32) : undefined,
          op: args.op,
          collection: args.collection,
          database: args.database,
        });

        if (s.engine === "mongodb") {
          const db = s.pool.db(args.database ?? s.defaultDb);
          if (!args.collection) return errText("collection required for mongo mutation");
          const col = db.collection(args.collection);
          let result;
          switch (args.op) {
            case "insertOne":
              if (!args.doc) return errText("insertOne requires doc");
              result = await col.insertOne(args.doc); break;
            case "updateOne":
              if (!args.filter || !args.update) return errText("updateOne requires filter and update");
              result = await col.updateOne(args.filter, args.update); break;
            case "deleteOne":
              if (!args.filter) return errText("deleteOne requires filter");
              result = await col.deleteOne(args.filter); break;
            case "bulkWrite":
              if (!Array.isArray(args.operations) || args.operations.length === 0) return errText("bulkWrite requires operations[]");
              result = await col.bulkWrite(args.operations); break;
            default: return errText(`op must be one of insertOne|updateOne|deleteOne|bulkWrite`);
          }
          return { content: [argText({ ok: true, op: args.op, result })] };
        }

        if (!args.sql) return errText("sql is required");
        assertNoAttachDetach(args.sql);

        if (s.engine === "postgres") {
          const res = await withTimeout(runQueryPostgres(s, args.sql, args.args ?? [], { timeoutMs }), timeoutMs, "db_exec_unsafe");
          return { content: [argText({ ok: true, rowCount: res.rows?.length ?? 0, rows: res.rows })] };
        }
        if (s.engine === "mysql") {
          const conn = await s.pool.getConnection();
          try {
            if (timeoutMs) await conn.query(`SET SESSION max_execution_time = ?`, [Number(timeoutMs) | 0]);
            const [res] = await withTimeout(conn.query({ sql: args.sql, values: args.args ?? [] }), timeoutMs, "db_exec_unsafe");
            return { content: [argText({ ok: true, result: res })] };
          } finally { conn.release(); }
        }
        if (s.engine === "sqlite") {
          const stmt = s.pool.prepare(args.sql);
          if (stmt.reader) {
            // Run it as a query for consistency rather than blowing up.
            const rows = args.args && args.args.length ? stmt.all(...args.args) : stmt.all();
            return { content: [argText({ ok: true, rows })] };
          }
          const res = args.args && args.args.length ? stmt.run(...args.args) : stmt.run();
          return { content: [argText({ ok: true, changes: res.changes, lastInsertRowid: Number(res.lastInsertRowid) })] };
        }
        return errText(`db_exec_unsafe not supported for engine ${s.engine}`);
      }

      case "db_transaction": {
        const s = getSession(args.session_id);
        if (s.engine === "mongodb") return errText("db_transaction is for SQL engines; use Mongo session APIs directly for multi-doc transactions.");
        if (!Array.isArray(args.queries) || args.queries.length === 0) return errText("queries[] required");
        for (const q of args.queries) assertReadOnly(q.sql);
        const timeoutMs = Math.min(Math.max(1000, args.timeoutMs ?? 30_000), 120_000);
        const results = [];

        if (s.engine === "postgres") {
          const client = await s.pool.connect();
          try {
            await client.query("BEGIN READ ONLY");
            if (timeoutMs) await client.query(`SET LOCAL statement_timeout = ${Number(timeoutMs) | 0}`);
            for (const q of args.queries) {
              const res = await withTimeout(client.query(q.sql, q.args ?? []), timeoutMs, "db_transaction");
              results.push(capRows(res.rows, q.maxRows));
            }
          } finally {
            try { await client.query("ROLLBACK"); } catch { /* ignore */ }
            client.release();
          }
        } else if (s.engine === "mysql") {
          const conn = await s.pool.getConnection();
          try {
            await conn.beginTransaction();
            for (const q of args.queries) {
              const [rows] = await withTimeout(conn.query({ sql: q.sql, values: q.args ?? [] }), timeoutMs, "db_transaction");
              results.push(capRows(rows, q.maxRows));
            }
          } finally {
            try { await conn.rollback(); } catch { /* ignore */ }
            conn.release();
          }
        } else if (s.engine === "sqlite") {
          const db = s.pool;
          // better-sqlite3 is sync; wrap in a deferred transaction and roll back.
          db.exec("BEGIN DEFERRED");
          try {
            for (const q of args.queries) {
              const stmt = db.prepare(q.sql);
              if (!stmt.reader) throw new Error("non-SELECT in db_transaction");
              const rows = q.args && q.args.length ? stmt.all(...q.args) : stmt.all();
              results.push(capRows(rows, q.maxRows));
            }
          } finally {
            db.exec("ROLLBACK");
          }
        }
        return { content: [argText({ count: results.length, results })] };
      }

      case "db_diff_schemas": {
        const a = getSession(args.session_a);
        const b = getSession(args.session_b);
        const introspect = async (sess, schemaName) => {
          if (sess.engine === "postgres") return introspectPostgres(sess, schemaName);
          if (sess.engine === "mysql") return introspectMysql(sess, schemaName);
          if (sess.engine === "sqlite") return introspectSqlite(sess);
          if (sess.engine === "mongodb") return introspectMongo(sess, schemaName);
          throw new Error(`unsupported engine: ${sess.engine}`);
        };
        const [sa, sb] = await Promise.all([
          introspect(a, args.schema_a),
          introspect(b, args.schema_b),
        ]);
        const aItems = new Map((sa.tables ?? sa.collections ?? []).map((x) => [x.table ?? x.collection, x]));
        const bItems = new Map((sb.tables ?? sb.collections ?? []).map((x) => [x.table ?? x.collection, x]));
        const added = [...bItems.keys()].filter((k) => !aItems.has(k));
        const removed = [...aItems.keys()].filter((k) => !bItems.has(k));
        const changed = [];
        for (const k of aItems.keys()) {
          if (!bItems.has(k)) continue;
          const ca = aItems.get(k);
          const cb = bItems.get(k);
          const colsA = new Map((ca.columns ?? ca.fields ?? []).map((c) => [c.name, c]));
          const colsB = new Map((cb.columns ?? cb.fields ?? []).map((c) => [c.name, c]));
          const colAdded = [...colsB.keys()].filter((c) => !colsA.has(c));
          const colRemoved = [...colsA.keys()].filter((c) => !colsB.has(c));
          const colChanged = [];
          for (const name of colsA.keys()) {
            if (!colsB.has(name)) continue;
            const x = colsA.get(name);
            const y = colsB.get(name);
            const tx = x.type ?? (x.types?.join("|"));
            const ty = y.type ?? (y.types?.join("|"));
            if (tx !== ty) colChanged.push({ name, before: tx, after: ty });
          }
          if (colAdded.length || colRemoved.length || colChanged.length) {
            changed.push({ name: k, columnsAdded: colAdded, columnsRemoved: colRemoved, columnsChanged: colChanged });
          }
        }
        return { content: [argText({
          a: { session: args.session_a, schema: sa.schema },
          b: { session: args.session_b, schema: sb.schema },
          added, removed, changed,
        })] };
      }

      case "db_sample": {
        const s = getSession(args.session_id);
        const n = Math.max(1, Math.min(args.n ?? 10, 10_000));
        const timeoutMs = Math.min(Math.max(1000, args.timeoutMs ?? 30_000), 120_000);

        if (s.engine === "mongodb") {
          if (!args.collection) return errText("collection required for mongo sample");
          const db = s.pool.db(args.database ?? s.defaultDb);
          const rows = await db.collection(args.collection).aggregate([{ $sample: { size: n } }]).toArray();
          return { content: [argText({ rows })] };
        }

        if (!args.table) return errText("table required for SQL sample");
        // Validate identifier shape so this tool never reaches raw-SQL injection territory.
        if (!/^[A-Za-z_][A-Za-z0-9_.]*$/.test(args.table)) return errText("table must be a bare identifier");

        if (s.engine === "postgres") {
          // TABLESAMPLE requires knowing an approximate percentage; for a small
          // row target we sample ~1% and LIMIT, which is cheap on any real table.
          const sql = `SELECT * FROM ${args.table} TABLESAMPLE SYSTEM (1) LIMIT ${n}`;
          const { rows } = await withTimeout(runQueryPostgres(s, sql, [], { timeoutMs }), timeoutMs, "db_sample");
          // If the 1% sample returned nothing (small table), fall back to ORDER BY random().
          if (rows.length === 0) {
            const fb = `SELECT * FROM ${args.table} ORDER BY random() LIMIT ${n}`;
            const { rows: rows2 } = await withTimeout(runQueryPostgres(s, fb, [], { timeoutMs }), timeoutMs, "db_sample");
            return { content: [argText({ rows: rows2, strategy: "order-by-random-fallback" })] };
          }
          return { content: [argText({ rows, strategy: "tablesample-system-1pct" })] };
        }
        if (s.engine === "mysql") {
          const sql = `SELECT * FROM ${args.table} ORDER BY RAND() LIMIT ${n}`;
          const { rows } = await withTimeout(runQueryMysql(s, sql, [], { timeoutMs }), timeoutMs, "db_sample");
          return { content: [argText({ rows, strategy: "order-by-rand" })] };
        }
        if (s.engine === "sqlite") {
          const rows = s.pool.prepare(`SELECT * FROM ${args.table} ORDER BY RANDOM() LIMIT ?`).all(n);
          return { content: [argText({ rows, strategy: "order-by-random" })] };
        }
        return errText(`db_sample not supported for engine ${s.engine}`);
      }

      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

// --- graceful shutdown -----------------------------------------------------

async function shutdown() {
  for (const id of [...sessions.keys()]) {
    try { await closeSession(id); } catch { /* ignore */ }
  }
}
process.on("SIGTERM", () => { shutdown().finally(() => process.exit(0)); });
process.on("SIGINT", () => { shutdown().finally(() => process.exit(0)); });

const transport = new StdioServerTransport();
await server.connect(transport);
