#!/usr/bin/env node
// bigquery-warehouse-mcp — Google BigQuery MCP server.
// Auth: GOOGLE_APPLICATION_CREDENTIALS pointing to a service account JSON.
// Self-mints OAuth2 tokens via JWT-bearer (RFC 7523). No SDK required.
// Every query dry-runs first; non-SELECT and over-cap queries require confirm.
// maximumBytesBilled set at the job level for defense-in-depth.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { readFileSync } from "node:fs";
import { createSign } from "node:crypto";

const SA_PATH = process.env.GOOGLE_APPLICATION_CREDENTIALS;
const PROJECT_ID_ENV = process.env.BQ_PROJECT_ID || null;
const LOCATION = process.env.BQ_LOCATION || "US";
const MAX_BYTES_BILLED_DEFAULT = parseInt(process.env.BQ_MAX_BYTES_BILLED || `${1024 * 1024 * 1024}`, 10);
const PRICE_PER_TIB = parseFloat(process.env.BQ_PRICE_PER_TIB_USD || "6.25");
const REQUEST_TIMEOUT_MS = 60_000;
const QUERY_TIMEOUT_MS = 5 * 60_000;
const MAX_RESPONSE_BYTES = 10 * 1024 * 1024;

let SA = null;
let SA_LOAD_ERROR = null;
if (SA_PATH) {
  try {
    SA = JSON.parse(readFileSync(SA_PATH, "utf8"));
    if (!SA.client_email || !SA.private_key) throw new Error("service account JSON missing client_email or private_key");
  } catch (e) {
    SA_LOAD_ERROR = e.message || String(e);
  }
}

const SCOPE = "https://www.googleapis.com/auth/bigquery";
let cachedToken = null; // { token, exp }

// -------- helpers --------

function scrubError(err) {
  let msg = err && err.message ? String(err.message) : String(err);
  msg = msg.replace(/Authorization:\s*[^\s,]+/gi, "Authorization: [redacted]");
  msg = msg.replace(/-----BEGIN [A-Z ]+-----[\s\S]+?-----END [A-Z ]+-----/g, "[redacted-key]");
  if (cachedToken && cachedToken.token) msg = msg.split(cachedToken.token).join("[redacted-token]");
  return msg.slice(0, 2000);
}
function requireBigQueryCredentials() {
  if (!SA_PATH) throw new Error("BigQuery is not configured: set GOOGLE_APPLICATION_CREDENTIALS to a service account JSON path.");
  if (SA_LOAD_ERROR) throw new Error(`BigQuery service account could not be loaded: ${SA_LOAD_ERROR}`);
  if (!SA) throw new Error("BigQuery service account is unavailable.");
}

function requireConfirm(args, toolName) {
  if (!args || args.confirm !== true) {
    throw new Error(`${toolName} is a mutating call. Re-run with { "confirm": true } to proceed.`);
  }
}
function requireConfirmTarget(args, expected, toolName) {
  if (!args.confirm_target || args.confirm_target !== expected) {
    throw new Error(`${toolName} requires confirm_target to exactly equal '${expected}' (typo guard).`);
  }
}
function ensureString(v, name) {
  if (typeof v !== "string" || !v.trim()) throw new Error(`Argument '${name}' must be a non-empty string`);
  return v;
}
function resolveProject(args) {
  return ensureString(args.project_id || PROJECT_ID_ENV, "project_id");
}

function b64url(buf) {
  return Buffer.from(buf).toString("base64").replace(/=+$/, "").replace(/\+/g, "-").replace(/\//g, "_");
}

async function mintToken() {
  requireBigQueryCredentials();
  const now = Math.floor(Date.now() / 1000);
  if (cachedToken && cachedToken.exp - now > 120) return cachedToken.token;
  const header = { alg: "RS256", typ: "JWT", kid: SA.private_key_id };
  const claim = {
    iss: SA.client_email,
    scope: SCOPE,
    aud: SA.token_uri || "https://oauth2.googleapis.com/token",
    exp: now + 3600,
    iat: now,
  };
  const headerB64 = b64url(JSON.stringify(header));
  const claimB64 = b64url(JSON.stringify(claim));
  const signingInput = `${headerB64}.${claimB64}`;
  const signer = createSign("RSA-SHA256");
  signer.update(signingInput);
  const sig = signer.sign(SA.private_key);
  const jwt = `${signingInput}.${b64url(sig)}`;
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(claim.aud, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion: jwt,
      }),
      signal: ctl.signal,
    });
  } finally { clearTimeout(timer); }
  const txt = await res.text();
  if (!res.ok) throw new Error(`token mint failed: ${res.status} ${txt.slice(0, 400)}`);
  const json = JSON.parse(txt);
  cachedToken = { token: json.access_token, exp: now + (json.expires_in || 3600) };
  return cachedToken.token;
}

async function bq(path, { method = "GET", body, query, timeout = REQUEST_TIMEOUT_MS } = {}) {
  const tok = await mintToken();
  const base = "https://bigquery.googleapis.com";
  let url = `${base}${path}`;
  if (query && Object.keys(query).length) {
    const usp = new URLSearchParams();
    for (const [k, v] of Object.entries(query)) {
      if (v === undefined || v === null) continue;
      if (Array.isArray(v)) for (const item of v) usp.append(k, String(item));
      else usp.append(k, String(v));
    }
    const qs = usp.toString();
    if (qs) url += (url.includes("?") ? "&" : "?") + qs;
  }
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeout);
  let res;
  try {
    res = await fetch(url, {
      method,
      headers: {
        Authorization: `Bearer ${tok}`,
        Accept: "application/json",
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    if (e.name === "AbortError") throw new Error(`BigQuery request timed out after ${timeout}ms (${method} ${path})`);
    throw new Error(`BigQuery network error (${method} ${path}): ${scrubError(e)}`);
  }
  clearTimeout(timer);

  const reader = res.body && res.body.getReader ? res.body.getReader() : null;
  let bodyText = "";
  if (reader) {
    let total = 0;
    const dec = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_RESPONSE_BYTES) {
        try { reader.cancel(); } catch (_) {}
        throw new Error(`BigQuery response exceeded ${MAX_RESPONSE_BYTES} bytes — refine your query or materialize via bq_table_create_from_select then bq_table_preview`);
      }
      bodyText += dec.decode(value, { stream: true });
    }
    bodyText += dec.decode();
  } else {
    bodyText = await res.text();
  }

  let parsed;
  try { parsed = bodyText ? JSON.parse(bodyText) : {}; }
  catch (_) { parsed = { raw: bodyText.slice(0, 4000) }; }

  if (!res.ok) {
    const err = (parsed && parsed.error && (parsed.error.message || JSON.stringify(parsed.error))) || bodyText.slice(0, 500);
    throw new Error(`BigQuery API ${res.status} ${res.statusText} (${method} ${path}): ${scrubError({ message: err })}`);
  }
  return parsed;
}

function estimateCostUsd(bytesBilled) {
  const tib = bytesBilled / (1024 ** 4);
  return tib * PRICE_PER_TIB;
}

function formatBytes(b) {
  if (b < 1024) return `${b} B`;
  const units = ["KiB", "MiB", "GiB", "TiB", "PiB"];
  let v = b / 1024;
  for (const u of units) {
    if (v < 1024) return `${v.toFixed(2)} ${u}`;
    v /= 1024;
  }
  return `${b} B`;
}

async function dryRunQuery(projectId, sql, params) {
  const body = {
    configuration: {
      dryRun: true,
      query: {
        query: sql,
        useLegacySql: false,
        ...(params ? { queryParameters: params } : {}),
      },
    },
    jobReference: { projectId, location: LOCATION },
  };
  const res = await bq(`/bigquery/v2/projects/${encodeURIComponent(projectId)}/jobs`, { method: "POST", body });
  const stats = res.statistics || {};
  const q = stats.query || {};
  return {
    bytes_processed: parseInt(q.totalBytesProcessed || "0", 10),
    bytes_billed: parseInt(q.totalBytesBilled || q.totalBytesProcessed || "0", 10),
    statement_type: q.statementType || "UNKNOWN",
    referenced_tables: q.referencedTables || [],
    schema: q.schema || null,
    cache_hit: q.cacheHit || false,
  };
}

async function executeQuery(projectId, sql, { params, maximumBytesBilled, useLegacySql = false } = {}) {
  const body = {
    query: sql,
    useLegacySql,
    location: LOCATION,
    timeoutMs: 30_000,
    maxResults: 1000,
    ...(params ? { queryParameters: params, parameterMode: "NAMED" } : {}),
    ...(maximumBytesBilled ? { maximumBytesBilled: String(maximumBytesBilled) } : {}),
  };
  const start = await bq(`/bigquery/v2/projects/${encodeURIComponent(projectId)}/queries`, { method: "POST", body, timeout: QUERY_TIMEOUT_MS });
  if (start.jobComplete) return start;
  // Poll
  const jobId = start.jobReference.jobId;
  const deadline = Date.now() + QUERY_TIMEOUT_MS;
  while (Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 1500));
    const poll = await bq(
      `/bigquery/v2/projects/${encodeURIComponent(projectId)}/queries/${encodeURIComponent(jobId)}`,
      { query: { location: LOCATION, timeoutMs: 10_000, maxResults: 1000 } }
    );
    if (poll.jobComplete) return poll;
  }
  throw new Error(`Query did not complete within ${QUERY_TIMEOUT_MS}ms — fetch results separately via bq_job_query_results`);
}

// -------- tool definitions --------

const TOOLS = [
  // discovery
  { name: "bq_projects_list_accessible", description: "List GCP projects the service account can submit BigQuery jobs to.", inputSchema: { type: "object", properties: {} } },
  { name: "bq_datasets_list", description: "List datasets in a project.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, all: { type: "boolean", description: "Include hidden datasets." } } } },
  { name: "bq_dataset_get", description: "Get dataset metadata: location, default table expiration, labels, access entries.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" } }, required: ["dataset_id"] } },
  { name: "bq_tables_list", description: "List tables in a dataset (paginated).", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" }, max_results: { type: "number", default: 50 } }, required: ["dataset_id"] } },
  { name: "bq_table_get", description: "Get full table metadata: schema, partitioning, clustering, last modified, num rows, num bytes.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" } }, required: ["dataset_id", "table_id"] } },
  { name: "bq_table_schema", description: "Get just the schema of a table — fields, types, modes (NULLABLE/REQUIRED/REPEATED), descriptions.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" } }, required: ["dataset_id", "table_id"] } },
  { name: "bq_routines_list", description: "List stored routines (functions, procedures, table functions) in a dataset.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" } }, required: ["dataset_id"] } },
  { name: "bq_models_list", description: "List BQML models in a dataset.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" } }, required: ["dataset_id"] } },

  // query
  { name: "bq_dry_run", description: "Validate SQL and return bytes_processed, bytes_billed, statement_type, referenced_tables, and a USD cost estimate. ZERO cost. Run this before any unfamiliar query.", inputSchema: { type: "object", properties: {
    project_id: { type: "string" }, sql: { type: "string" },
    parameters: { type: "array", description: "BigQuery query parameters in API format ([{ name, parameterType, parameterValue }])." } },
    required: ["sql"] } },
  { name: "bq_query", description: "Dry-run THEN execute SQL. SELECT statements run automatically up to BQ_MAX_BYTES_BILLED. Statements above the cap, or any non-SELECT (INSERT/UPDATE/DELETE/MERGE/DDL), require { confirm: true } AND bytes_billed_acknowledged ≥ dry-run estimate.", inputSchema: { type: "object", properties: {
    project_id: { type: "string" }, sql: { type: "string" },
    parameters: { type: "array" },
    confirm: { type: "boolean" },
    bytes_billed_acknowledged: { type: "number", description: "Required if dry-run estimate exceeds BQ_MAX_BYTES_BILLED OR statement is non-SELECT. Must be ≥ dry-run bytes_billed." },
    maximum_bytes_billed: { type: "number", description: "Override per-call cap. Defaults to BQ_MAX_BYTES_BILLED." } },
    required: ["sql"] } },

  // jobs
  { name: "bq_jobs_list", description: "List recent jobs in a project (filtered by state, time range).", inputSchema: { type: "object", properties: { project_id: { type: "string" }, all_users: { type: "boolean" }, state_filter: { type: "string", enum: ["pending", "running", "done"] }, max_results: { type: "number", default: 50 }, min_creation_time: { type: "number" }, max_creation_time: { type: "number" } } } },
  { name: "bq_job_get", description: "Get a single job's status, statistics, and configuration.", inputSchema: { type: "object", properties: { project_id: { type: "string" }, job_id: { type: "string" } }, required: ["job_id"] } },
  { name: "bq_job_query_results", description: "Fetch query results for a completed query job (paginated).", inputSchema: { type: "object", properties: { project_id: { type: "string" }, job_id: { type: "string" }, max_results: { type: "number", default: 1000 }, page_token: { type: "string" } }, required: ["job_id"] } },
  { name: "bq_job_cancel", description: "Cancel a running job.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" }, job_id: { type: "string" } },
    required: ["confirm", "job_id"] } },

  // storage
  { name: "bq_table_preview", description: "Read first N rows of a table via tabledata.list (NOT a query — zero query cost).", inputSchema: { type: "object", properties: { project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" }, max_results: { type: "number", default: 50 } }, required: ["dataset_id", "table_id"] } },

  // DDL
  { name: "bq_dataset_create", description: "Create a dataset with location and optional default table expiration.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" }, dataset_id: { type: "string" },
    description: { type: "string" }, default_table_expiration_ms: { type: "number" }, labels: { type: "object" } },
    required: ["confirm", "dataset_id"] } },
  { name: "bq_dataset_delete", description: "Delete a dataset. Requires confirm AND confirm_target = 'project.dataset'. Set delete_contents=true to drop non-empty datasets.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" },
    project_id: { type: "string" }, dataset_id: { type: "string" }, delete_contents: { type: "boolean" } },
    required: ["confirm", "confirm_target", "dataset_id"] } },
  { name: "bq_table_create_from_select", description: "Materialize a SELECT into a new table. Idiomatic way to capture large results that exceed the 10MB MCP response cap. Optional partitioning + clustering.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" },
    sql: { type: "string" }, write_disposition: { type: "string", enum: ["WRITE_TRUNCATE", "WRITE_APPEND", "WRITE_EMPTY"], default: "WRITE_EMPTY" },
    partition_by: { type: "string" }, cluster_by: { type: "array", items: { type: "string" } },
    expiration_ms: { type: "number" } },
    required: ["confirm", "dataset_id", "table_id", "sql"] } },
  { name: "bq_table_drop", description: "Drop a table. Requires confirm AND confirm_target = 'project.dataset.table'. Snapshot first via bq_table_snapshot if you might want it back.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" },
    project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" } },
    required: ["confirm", "confirm_target", "dataset_id", "table_id"] } },
  { name: "bq_table_truncate", description: "Truncate a table (DELETE all rows, preserve schema). Effectively `DELETE FROM ... WHERE TRUE`.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" } },
    required: ["confirm", "dataset_id", "table_id"] } },

  // data
  { name: "bq_insert_rows", description: "Streaming-insert rows into a table. skipInvalidRows=false; row-level errors returned. Each row is an object matching the table schema.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" }, dataset_id: { type: "string" }, table_id: { type: "string" },
    rows: { type: "array", items: { type: "object" } },
    template_suffix: { type: "string" },
    insert_id_field: { type: "string", description: "Field in each row to use as insertId for dedup." } },
    required: ["confirm", "dataset_id", "table_id", "rows"] } },

  // snapshots
  { name: "bq_table_snapshot", description: "Create an immutable point-in-time snapshot of a table at the current timestamp. Snapshots are billed only for the bytes that diverge from the source.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" },
    source_dataset: { type: "string" }, source_table: { type: "string" },
    target_dataset: { type: "string" }, target_table: { type: "string" }, expiration_ms: { type: "number" } },
    required: ["confirm", "source_dataset", "source_table", "target_dataset", "target_table"] } },
  { name: "bq_table_clone", description: "Create a writable clone of a table — independent copy that diverges on writes.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" },
    source_dataset: { type: "string" }, source_table: { type: "string" },
    target_dataset: { type: "string" }, target_table: { type: "string" } },
    required: ["confirm", "source_dataset", "source_table", "target_dataset", "target_table"] } },

  // scheduled queries (Data Transfer Service)
  { name: "bq_scheduled_query_create", description: "Create a scheduled query via BigQuery Data Transfer Service. Schedule format is the BQ scheduled-query DSL ('every 24 hours', 'first sunday of quarter 09:00').", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" },
    display_name: { type: "string" }, sql: { type: "string" },
    destination_dataset: { type: "string" }, destination_table: { type: "string" },
    schedule: { type: "string" }, write_disposition: { type: "string", enum: ["WRITE_TRUNCATE", "WRITE_APPEND"] },
    notification_email: { type: "string" } },
    required: ["confirm", "display_name", "sql", "schedule"] } },
  { name: "bq_scheduled_query_pause", description: "Pause a scheduled query (transferConfig.disabled=true).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id: { type: "string" }, transfer_config_name: { type: "string", description: "Full resource name returned by create." } },
    required: ["confirm", "transfer_config_name"] } },
  { name: "bq_scheduled_query_delete", description: "Delete a scheduled query. Requires confirm_target = display_name typo guard.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" },
    project_id: { type: "string" }, transfer_config_name: { type: "string" }, display_name: { type: "string" } },
    required: ["confirm", "confirm_target", "transfer_config_name", "display_name"] } },
];

// -------- handlers --------

const server = new Server(
  { name: "bigquery-warehouse-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    let result;
    switch (name) {
      case "bq_projects_list_accessible":
        result = await bq("/bigquery/v2/projects", { query: { maxResults: 50 } });
        break;
      case "bq_datasets_list": {
        const proj = resolveProject(args);
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/datasets`, { query: { all: args.all } });
        break;
      }
      case "bq_dataset_get":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}`);
        break;
      case "bq_tables_list":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}/tables`, { query: { maxResults: args.max_results || 50 } });
        break;
      case "bq_table_get":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}/tables/${encodeURIComponent(ensureString(args.table_id, "table_id"))}`);
        break;
      case "bq_table_schema": {
        const t = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}/tables/${encodeURIComponent(ensureString(args.table_id, "table_id"))}`);
        result = { tableId: t.tableReference, schema: t.schema, partitioning: t.timePartitioning || t.rangePartitioning, clustering: t.clustering, description: t.description };
        break;
      }
      case "bq_routines_list":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}/routines`);
        break;
      case "bq_models_list":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}/models`);
        break;

      // dry run
      case "bq_dry_run": {
        const proj = resolveProject(args);
        ensureString(args.sql, "sql");
        const dr = await dryRunQuery(proj, args.sql, args.parameters);
        result = {
          ...dr,
          bytes_processed_human: formatBytes(dr.bytes_processed),
          bytes_billed_human: formatBytes(dr.bytes_billed),
          cost_estimate_usd: estimateCostUsd(dr.bytes_billed),
          price_per_tib_usd: PRICE_PER_TIB,
        };
        break;
      }

      case "bq_query": {
        const proj = resolveProject(args);
        ensureString(args.sql, "sql");
        const dr = await dryRunQuery(proj, args.sql, args.parameters);
        const cap = args.maximum_bytes_billed || MAX_BYTES_BILLED_DEFAULT;
        const isSelect = dr.statement_type === "SELECT";
        const overCap = dr.bytes_billed > cap;
        const needsConfirm = !isSelect || overCap;
        if (needsConfirm) {
          if (args.confirm !== true) {
            throw new Error(
              `bq_query refuses to execute without confirm. Reason: ${!isSelect ? `statement_type=${dr.statement_type} (mutating)` : `bytes_billed=${formatBytes(dr.bytes_billed)} > cap ${formatBytes(cap)}`}. ` +
              `Cost estimate $${estimateCostUsd(dr.bytes_billed).toFixed(4)}. Re-run with confirm:true and bytes_billed_acknowledged=${dr.bytes_billed}.`
            );
          }
          if (typeof args.bytes_billed_acknowledged !== "number" || args.bytes_billed_acknowledged < dr.bytes_billed) {
            throw new Error(
              `bq_query confirm requires bytes_billed_acknowledged ≥ dry-run estimate (${dr.bytes_billed}). Got ${args.bytes_billed_acknowledged}.`
            );
          }
        }
        const exec = await executeQuery(proj, args.sql, {
          params: args.parameters,
          maximumBytesBilled: cap,
        });
        result = {
          job_complete: exec.jobComplete,
          job_reference: exec.jobReference,
          schema: exec.schema,
          rows: exec.rows || [],
          total_rows: exec.totalRows,
          page_token: exec.pageToken || null,
          dry_run: {
            bytes_billed: dr.bytes_billed,
            bytes_billed_human: formatBytes(dr.bytes_billed),
            cost_estimate_usd: estimateCostUsd(dr.bytes_billed),
            statement_type: dr.statement_type,
          },
          maximum_bytes_billed_cap: cap,
        };
        break;
      }

      // jobs
      case "bq_jobs_list":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/jobs`, {
          query: {
            allUsers: args.all_users, stateFilter: args.state_filter,
            maxResults: args.max_results || 50,
            minCreationTime: args.min_creation_time, maxCreationTime: args.max_creation_time,
            projection: "full",
          },
        });
        break;
      case "bq_job_get":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/jobs/${encodeURIComponent(ensureString(args.job_id, "job_id"))}`, { query: { location: LOCATION } });
        break;
      case "bq_job_query_results":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/queries/${encodeURIComponent(ensureString(args.job_id, "job_id"))}`, { query: { location: LOCATION, maxResults: args.max_results || 1000, pageToken: args.page_token } });
        break;
      case "bq_job_cancel":
        requireConfirm(args, name);
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/jobs/${encodeURIComponent(ensureString(args.job_id, "job_id"))}/cancel`, { method: "POST", query: { location: LOCATION } });
        break;

      // storage preview
      case "bq_table_preview":
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(resolveProject(args))}/datasets/${encodeURIComponent(ensureString(args.dataset_id, "dataset_id"))}/tables/${encodeURIComponent(ensureString(args.table_id, "table_id"))}/data`, { query: { maxResults: args.max_results || 50 } });
        break;

      // DDL
      case "bq_dataset_create": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const dataset_id = ensureString(args.dataset_id, "dataset_id");
        const body = {
          datasetReference: { projectId: proj, datasetId: dataset_id },
          location: LOCATION,
          ...(args.description ? { description: args.description } : {}),
          ...(args.default_table_expiration_ms ? { defaultTableExpirationMs: String(args.default_table_expiration_ms) } : {}),
          ...(args.labels ? { labels: args.labels } : {}),
        };
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/datasets`, { method: "POST", body });
        break;
      }
      case "bq_dataset_delete": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const dataset_id = ensureString(args.dataset_id, "dataset_id");
        requireConfirmTarget(args, `${proj}.${dataset_id}`, name);
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/datasets/${encodeURIComponent(dataset_id)}`, { method: "DELETE", query: { deleteContents: !!args.delete_contents } });
        result = { deleted: true, dataset: `${proj}.${dataset_id}` };
        break;
      }
      case "bq_table_create_from_select": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const dataset_id = ensureString(args.dataset_id, "dataset_id");
        const table_id = ensureString(args.table_id, "table_id");
        const sql = ensureString(args.sql, "sql");
        const dr = await dryRunQuery(proj, sql);
        const body = {
          configuration: {
            query: {
              query: sql,
              useLegacySql: false,
              destinationTable: { projectId: proj, datasetId: dataset_id, tableId: table_id },
              writeDisposition: args.write_disposition || "WRITE_EMPTY",
              ...(args.partition_by ? { timePartitioning: { type: "DAY", field: args.partition_by } } : {}),
              ...(args.cluster_by ? { clustering: { fields: args.cluster_by } } : {}),
            },
          },
          jobReference: { projectId: proj, location: LOCATION },
        };
        const job = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/jobs`, { method: "POST", body, timeout: QUERY_TIMEOUT_MS });
        result = { job, dry_run: { bytes_billed: dr.bytes_billed, cost_estimate_usd: estimateCostUsd(dr.bytes_billed) } };
        break;
      }
      case "bq_table_drop": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const dataset_id = ensureString(args.dataset_id, "dataset_id");
        const table_id = ensureString(args.table_id, "table_id");
        requireConfirmTarget(args, `${proj}.${dataset_id}.${table_id}`, name);
        await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/datasets/${encodeURIComponent(dataset_id)}/tables/${encodeURIComponent(table_id)}`, { method: "DELETE" });
        result = { deleted: true, table: `${proj}.${dataset_id}.${table_id}` };
        break;
      }
      case "bq_table_truncate": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const dataset_id = ensureString(args.dataset_id, "dataset_id");
        const table_id = ensureString(args.table_id, "table_id");
        const sql = `TRUNCATE TABLE \`${proj}.${dataset_id}.${table_id}\``;
        result = await executeQuery(proj, sql, { maximumBytesBilled: MAX_BYTES_BILLED_DEFAULT });
        break;
      }

      // data
      case "bq_insert_rows": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const dataset_id = ensureString(args.dataset_id, "dataset_id");
        const table_id = ensureString(args.table_id, "table_id");
        if (!Array.isArray(args.rows) || !args.rows.length) throw new Error("rows must be a non-empty array");
        const rows = args.rows.map((row) => {
          const o = { json: row };
          if (args.insert_id_field && row[args.insert_id_field] !== undefined) o.insertId = String(row[args.insert_id_field]);
          return o;
        });
        const body = { rows, skipInvalidRows: false, ignoreUnknownValues: false, ...(args.template_suffix ? { templateSuffix: args.template_suffix } : {}) };
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/datasets/${encodeURIComponent(dataset_id)}/tables/${encodeURIComponent(table_id)}/insertAll`, { method: "POST", body });
        if (result && result.insertErrors && result.insertErrors.length) {
          // Surface row-level errors as a non-throwing result so the agent can see exactly which rows failed.
          result = { partial_success: true, ...result };
        }
        break;
      }

      // snapshots / clones
      case "bq_table_snapshot": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const body = {
          configuration: {
            copy: {
              sourceTable: { projectId: proj, datasetId: ensureString(args.source_dataset, "source_dataset"), tableId: ensureString(args.source_table, "source_table") },
              destinationTable: { projectId: proj, datasetId: ensureString(args.target_dataset, "target_dataset"), tableId: ensureString(args.target_table, "target_table") },
              operationType: "SNAPSHOT",
              ...(args.expiration_ms ? { destinationExpirationTime: new Date(Date.now() + args.expiration_ms).toISOString() } : {}),
            },
          },
          jobReference: { projectId: proj, location: LOCATION },
        };
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/jobs`, { method: "POST", body, timeout: QUERY_TIMEOUT_MS });
        break;
      }
      case "bq_table_clone": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const body = {
          configuration: {
            copy: {
              sourceTable: { projectId: proj, datasetId: ensureString(args.source_dataset, "source_dataset"), tableId: ensureString(args.source_table, "source_table") },
              destinationTable: { projectId: proj, datasetId: ensureString(args.target_dataset, "target_dataset"), tableId: ensureString(args.target_table, "target_table") },
              operationType: "CLONE",
            },
          },
          jobReference: { projectId: proj, location: LOCATION },
        };
        result = await bq(`/bigquery/v2/projects/${encodeURIComponent(proj)}/jobs`, { method: "POST", body, timeout: QUERY_TIMEOUT_MS });
        break;
      }

      // scheduled queries (BigQuery DTS API)
      case "bq_scheduled_query_create": {
        requireConfirm(args, name);
        const proj = resolveProject(args);
        const body = {
          displayName: ensureString(args.display_name, "display_name"),
          dataSourceId: "scheduled_query",
          destinationDatasetId: args.destination_dataset || undefined,
          schedule: ensureString(args.schedule, "schedule"),
          params: {
            query: ensureString(args.sql, "sql"),
            ...(args.destination_table ? { destination_table_name_template: args.destination_table } : {}),
            ...(args.write_disposition ? { write_disposition: args.write_disposition } : {}),
          },
          ...(args.notification_email ? { emailPreferences: { enableFailureEmail: true } } : {}),
        };
        result = await fetch(
          `https://bigquerydatatransfer.googleapis.com/v1/projects/${encodeURIComponent(proj)}/locations/${encodeURIComponent(LOCATION)}/transferConfigs`,
          {
            method: "POST",
            headers: { Authorization: `Bearer ${await mintToken()}`, "Content-Type": "application/json" },
            body: JSON.stringify(body),
          }
        ).then(async (r) => {
          const t = await r.text();
          if (!r.ok) throw new Error(`scheduled_query_create ${r.status}: ${t.slice(0, 400)}`);
          return JSON.parse(t);
        });
        break;
      }
      case "bq_scheduled_query_pause": {
        requireConfirm(args, name);
        const tok = await mintToken();
        const r = await fetch(`https://bigquerydatatransfer.googleapis.com/v1/${encodeURIComponent(ensureString(args.transfer_config_name, "transfer_config_name"))}?updateMask=disabled`, {
          method: "PATCH",
          headers: { Authorization: `Bearer ${tok}`, "Content-Type": "application/json" },
          body: JSON.stringify({ disabled: true }),
        });
        const t = await r.text();
        if (!r.ok) throw new Error(`scheduled_query_pause ${r.status}: ${t.slice(0, 400)}`);
        result = JSON.parse(t);
        break;
      }
      case "bq_scheduled_query_delete": {
        requireConfirm(args, name);
        ensureString(args.transfer_config_name, "transfer_config_name");
        ensureString(args.display_name, "display_name");
        requireConfirmTarget(args, args.display_name, name);
        const tok = await mintToken();
        const r = await fetch(`https://bigquerydatatransfer.googleapis.com/v1/${encodeURIComponent(args.transfer_config_name)}`, {
          method: "DELETE",
          headers: { Authorization: `Bearer ${tok}` },
        });
        if (!r.ok) {
          const t = await r.text();
          throw new Error(`scheduled_query_delete ${r.status}: ${t.slice(0, 400)}`);
        }
        result = { deleted: true, name: args.transfer_config_name };
        break;
      }

      default:
        throw new Error(`Unknown tool: ${name}`);
    }
    return { content: [{ type: "text", text: JSON.stringify(result, null, 2) }] };
  } catch (e) {
    return { isError: true, content: [{ type: "text", text: `ERROR: ${scrubError(e)}` }] };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
process.stderr.write("bigquery-warehouse-mcp ready\n");
