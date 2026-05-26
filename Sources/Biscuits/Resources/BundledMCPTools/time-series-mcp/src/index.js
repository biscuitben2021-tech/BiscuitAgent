#!/usr/bin/env node
// time-series-mcp — Dual-backend MCP server for InfluxDB v2 + Prometheus.
// Auth: INFLUXDB_URL+INFLUXDB_TOKEN+INFLUXDB_ORG and/or PROMETHEUS_URL.
// At least one backend must be configured. Tools whose backend is missing surface a clear error.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

const INFLUX_URL = (process.env.INFLUXDB_URL || "").replace(/\/+$/, "") || null;
const INFLUX_TOKEN = process.env.INFLUXDB_TOKEN || null;
const INFLUX_READ_TOKEN = process.env.INFLUXDB_READ_TOKEN || INFLUX_TOKEN;
const INFLUX_ORG = process.env.INFLUXDB_ORG || null;
const INFLUX_BUCKET = process.env.INFLUXDB_BUCKET || null;
const INFLUX_QUERY_TIMEOUT_MS = parseInt(process.env.INFLUXDB_QUERY_TIMEOUT_MS || "60000", 10);

const PROM_URL = (process.env.PROMETHEUS_URL || "").replace(/\/+$/, "") || null;
const PROM_BEARER = process.env.PROMETHEUS_BEARER_TOKEN || null;
const PROM_BASIC = process.env.PROMETHEUS_BASIC_AUTH || null;
const PROM_QUERY_TIMEOUT_MS = parseInt(process.env.PROMETHEUS_QUERY_TIMEOUT_MS || "30000", 10);

const MAX_RESPONSE_BYTES = 10 * 1024 * 1024;
const REQUEST_TIMEOUT_MS = 30_000;

const HAS_INFLUX = !!(INFLUX_URL && INFLUX_TOKEN);
const HAS_PROM = !!PROM_URL;

// -------- helpers --------

function scrubError(err) {
  let msg = err && err.message ? String(err.message) : String(err);
  msg = msg.replace(/Authorization:\s*[^\s,]+/gi, "Authorization: [redacted]");
  msg = msg.replace(/Token\s+[^\s,]+/gi, "Token [redacted]");
  if (INFLUX_TOKEN) msg = msg.split(INFLUX_TOKEN).join("[redacted-influx-token]");
  if (INFLUX_READ_TOKEN && INFLUX_READ_TOKEN !== INFLUX_TOKEN) msg = msg.split(INFLUX_READ_TOKEN).join("[redacted-influx-read-token]");
  if (PROM_BEARER) msg = msg.split(PROM_BEARER).join("[redacted-prom-bearer]");
  if (PROM_BASIC) msg = msg.split(PROM_BASIC).join("[redacted-prom-basic]");
  return msg.slice(0, 2000);
}

function requireConfirm(args, name) {
  if (!args || args.confirm !== true) throw new Error(`${name} is a mutating call. Re-run with { "confirm": true } to proceed.`);
}
function requireConfirmTarget(args, expected, name) {
  if (!args.confirm_target || args.confirm_target !== expected) {
    throw new Error(`${name} requires confirm_target to exactly equal '${expected}' (typo guard).`);
  }
}
function ensureString(v, name) {
  if (typeof v !== "string" || !v.trim()) throw new Error(`Argument '${name}' must be a non-empty string`);
  return v;
}
function requireInflux() {
  if (!HAS_INFLUX) throw new Error("InfluxDB tools are unavailable: set INFLUXDB_URL + INFLUXDB_TOKEN + INFLUXDB_ORG to enable them.");
  if (!INFLUX_ORG) throw new Error("InfluxDB tools are unavailable: INFLUXDB_ORG is required when INFLUXDB_URL is set.");
}
function requireProm() {
  if (!HAS_PROM) throw new Error("Prometheus tools are unavailable: set PROMETHEUS_URL to enable them.");
}

// -------- HTTP --------

async function httpRequest(url, { method = "GET", headers = {}, body, timeout = REQUEST_TIMEOUT_MS, accept = "application/json" } = {}) {
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), timeout);
  let res;
  try {
    res = await fetch(url, {
      method,
      headers: {
        Accept: accept,
        ...(body ? { "Content-Type": headers["Content-Type"] || "application/json" } : {}),
        ...headers,
      },
      body: body === undefined ? undefined : (typeof body === "string" ? body : JSON.stringify(body)),
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    if (e.name === "AbortError") throw new Error(`Request timed out after ${timeout}ms (${method} ${url})`);
    throw new Error(`Network error (${method} ${url}): ${scrubError(e)}`);
  }
  clearTimeout(timer);

  // Streaming read with size cap
  const reader = res.body && res.body.getReader ? res.body.getReader() : null;
  let text = "";
  if (reader) {
    let total = 0;
    const dec = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_RESPONSE_BYTES) {
        try { reader.cancel(); } catch (_) {}
        throw new Error(`Response exceeded ${MAX_RESPONSE_BYTES} bytes — narrow your time window or add a filter`);
      }
      text += dec.decode(value, { stream: true });
    }
    text += dec.decode();
  } else {
    text = await res.text();
  }

  return { status: res.status, statusText: res.statusText, headers: res.headers, text };
}

// -------- InfluxDB --------

function influxHeaders(useReadToken = false) {
  return {
    Authorization: `Token ${useReadToken ? INFLUX_READ_TOKEN : INFLUX_TOKEN}`,
  };
}

async function influxFetch(path, { method = "GET", body, query, accept = "application/json", contentType, useReadToken = false, timeout = REQUEST_TIMEOUT_MS } = {}) {
  let url = `${INFLUX_URL}${path}`;
  if (query && Object.keys(query).length) {
    const usp = new URLSearchParams();
    for (const [k, v] of Object.entries(query)) {
      if (v === undefined || v === null) continue;
      usp.append(k, String(v));
    }
    const qs = usp.toString();
    if (qs) url += (url.includes("?") ? "&" : "?") + qs;
  }
  const headers = { ...influxHeaders(useReadToken) };
  if (contentType) headers["Content-Type"] = contentType;
  const res = await httpRequest(url, { method, headers, body, accept, timeout });
  if (res.status === 429) {
    const ra = parseInt(res.headers.get("retry-after") || "1", 10);
    await new Promise((r) => setTimeout(r, Math.min(Math.max(ra, 1), 30) * 1000));
    return influxFetch(path, { method, body, query, accept, contentType, useReadToken, timeout });
  }
  if (!res.ok && res.status >= 400) {
    let msg = res.text.slice(0, 500);
    try { const j = JSON.parse(res.text); msg = j.message || j.error || msg; } catch (_) {}
    throw new Error(`InfluxDB API ${res.status} ${res.statusText} (${method} ${path}): ${scrubError({ message: msg })}`);
  }
  if (accept === "application/json" || (res.headers.get("content-type") || "").includes("application/json")) {
    try { return res.text ? JSON.parse(res.text) : {}; } catch (_) { return { raw: res.text.slice(0, 4000) }; }
  }
  return res.text;
}

// shape compatibility with httpRequest's res shape
function shimRes(r) {
  return { ...r, ok: r.status >= 200 && r.status < 300 };
}
async function influxFetchOk(path, opts) {
  const url = `${INFLUX_URL}${path}`;
  let qstr = "";
  if (opts && opts.query) {
    const usp = new URLSearchParams();
    for (const [k, v] of Object.entries(opts.query)) {
      if (v === undefined || v === null) continue;
      usp.append(k, String(v));
    }
    const s = usp.toString();
    if (s) qstr = (url.includes("?") ? "&" : "?") + s;
  }
  const headers = { ...influxHeaders((opts && opts.useReadToken) || false) };
  if (opts && opts.contentType) headers["Content-Type"] = opts.contentType;
  const r = await httpRequest(`${url}${qstr}`, {
    method: opts && opts.method ? opts.method : "GET",
    headers,
    body: opts && opts.body,
    accept: opts && opts.accept ? opts.accept : "application/json",
    timeout: opts && opts.timeout ? opts.timeout : REQUEST_TIMEOUT_MS,
  });
  return shimRes(r);
}

// Parse InfluxDB annotated CSV (Flux response).
// Format: lines beginning with `#` are annotations; first non-# line is the header; remaining are data rows.
// Multiple tables can appear separated by an empty line; we return an array of {table, rows} groups.
function parseAnnotatedCSV(text) {
  if (!text) return [];
  const lines = text.replace(/\r/g, "").split("\n");
  const groups = [];
  let header = null;
  let rows = [];
  let groupId = 0;
  function pushGroup() {
    if (header && rows.length) {
      groups.push({ table: groupId++, rows });
    }
    header = null;
    rows = [];
  }
  function splitCSV(line) {
    // Minimal CSV split — Flux output is well-formed and rarely contains quoted commas;
    // for full safety, support double-quoted fields.
    const out = [];
    let cur = "";
    let inQ = false;
    for (let i = 0; i < line.length; i++) {
      const c = line[i];
      if (inQ) {
        if (c === '"') {
          if (line[i + 1] === '"') { cur += '"'; i++; }
          else { inQ = false; }
        } else cur += c;
      } else {
        if (c === ",") { out.push(cur); cur = ""; }
        else if (c === '"') { inQ = true; }
        else cur += c;
      }
    }
    out.push(cur);
    return out;
  }
  for (const raw of lines) {
    if (raw === "") {
      pushGroup();
      continue;
    }
    if (raw.startsWith("#")) {
      // Annotation line; flush current group then start anew on new headers.
      // (Data rows have already been collected.)
      continue;
    }
    if (!header) {
      header = splitCSV(raw);
      continue;
    }
    const fields = splitCSV(raw);
    const row = {};
    for (let i = 0; i < header.length; i++) {
      const k = header[i];
      if (!k || k === "") continue;
      row[k] = fields[i];
    }
    rows.push(row);
  }
  pushGroup();
  return groups;
}

// -------- Prometheus --------

function promHeaders() {
  const h = {};
  if (PROM_BEARER) h.Authorization = `Bearer ${PROM_BEARER}`;
  else if (PROM_BASIC) h.Authorization = `Basic ${Buffer.from(PROM_BASIC).toString("base64")}`;
  return h;
}

async function promFetch(path, { method = "GET", query, body } = {}) {
  let url = `${PROM_URL}${path}`;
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
  const headers = { ...promHeaders() };
  let bodyToSend;
  if (body && method !== "GET") {
    headers["Content-Type"] = "application/x-www-form-urlencoded";
    const usp = new URLSearchParams();
    for (const [k, v] of Object.entries(body)) {
      if (v === undefined || v === null) continue;
      if (Array.isArray(v)) for (const item of v) usp.append(k, String(item));
      else usp.append(k, String(v));
    }
    bodyToSend = usp.toString();
  }
  const res = await httpRequest(url, {
    method,
    headers,
    body: bodyToSend,
    accept: "application/json",
    timeout: PROM_QUERY_TIMEOUT_MS,
  });
  let parsed;
  try { parsed = res.text ? JSON.parse(res.text) : {}; }
  catch (_) { parsed = { raw: res.text.slice(0, 4000) }; }
  if (res.status < 200 || res.status >= 300) {
    const msg = (parsed && (parsed.error || parsed.errorType)) || res.text.slice(0, 500);
    throw new Error(`Prometheus API ${res.status} ${res.statusText} (${method} ${path}): ${scrubError({ message: msg })}`);
  }
  if (parsed.status === "error") {
    throw new Error(`Prometheus error (${parsed.errorType || "unknown"}): ${parsed.error || "unspecified"}`);
  }
  return parsed;
}

// -------- tool definitions --------

const INFLUX_TOOLS = [
  { name: "influxdb_health", description: "InfluxDB v2 health check (ping + status).", inputSchema: { type: "object", properties: {} } },
  { name: "influxdb_orgs_list", description: "List organizations the token can see.", inputSchema: { type: "object", properties: { limit: { type: "number", default: 20 } } } },
  { name: "influxdb_buckets_list", description: "List buckets in the configured org. Returns name, retention rules, schema type, type (user/system).", inputSchema: { type: "object", properties: { name: { type: "string" }, limit: { type: "number", default: 50 } } } },
  { name: "influxdb_bucket_get", description: "Get a single bucket by id or name.", inputSchema: { type: "object", properties: { id: { type: "string" }, name: { type: "string" } } } },
  { name: "influxdb_measurements_list", description: "List measurement names in a bucket over a time range. Wraps `import \"influxdata/influxdb/schema\" schema.measurements()`.", inputSchema: { type: "object", properties: { bucket: { type: "string" }, start: { type: "string", default: "-30d", description: "Flux duration (-30d, -1h) or RFC3339 timestamp." }, stop: { type: "string", default: "now()" } } } },
  { name: "influxdb_tag_keys", description: "List tag keys for a measurement in a bucket over a time range.", inputSchema: { type: "object", properties: { bucket: { type: "string" }, measurement: { type: "string" }, start: { type: "string", default: "-30d" }, stop: { type: "string", default: "now()" } }, required: ["measurement"] } },
  { name: "influxdb_tag_values", description: "List values for a tag key on a measurement in a bucket over a time range.", inputSchema: { type: "object", properties: { bucket: { type: "string" }, measurement: { type: "string" }, tag: { type: "string" }, start: { type: "string", default: "-30d" }, stop: { type: "string", default: "now()" } }, required: ["measurement", "tag"] } },
  { name: "influxdb_field_keys", description: "List field keys (numeric or string columns) for a measurement.", inputSchema: { type: "object", properties: { bucket: { type: "string" }, measurement: { type: "string" }, start: { type: "string", default: "-30d" }, stop: { type: "string", default: "now()" } }, required: ["measurement"] } },
  { name: "influxdb_flux_query", description: "Execute a Flux query. Returns annotated-CSV parsed into JSON rows grouped by table.", inputSchema: { type: "object", properties: {
    query: { type: "string" }, org: { type: "string" }, dialect: { type: "object", description: "Optional Flux dialect overrides (annotations, header)." } },
    required: ["query"] } },
  { name: "influxdb_influxql_query", description: "Execute an InfluxQL (1.x compatibility) query. Useful for users migrating from 1.x. Pass `db` (bucket-mapped database) and the query.", inputSchema: { type: "object", properties: {
    db: { type: "string" }, query: { type: "string" }, epoch: { type: "string", enum: ["ns", "u", "ms", "s", "m", "h"] } },
    required: ["db", "query"] } },
  { name: "influxdb_tasks_list", description: "List Flux tasks (scheduled queries — downsampling, alerting, materialized aggregates).", inputSchema: { type: "object", properties: { limit: { type: "number", default: 50 }, name: { type: "string" } } } },
  { name: "influxdb_task_get", description: "Get a single task by id.", inputSchema: { type: "object", properties: { task_id: { type: "string" } }, required: ["task_id"] } },
  { name: "influxdb_task_runs", description: "List recent runs for a task (status, scheduledFor, startedAt, finishedAt, log).", inputSchema: { type: "object", properties: { task_id: { type: "string" }, limit: { type: "number", default: 20 } }, required: ["task_id"] } },

  { name: "influxdb_write_line_protocol", description: "Append rows in line-protocol format. Example: 'cpu,host=server01 usage=23.5 1700000000000000000'. precision is one of ns/us/ms/s.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, bucket: { type: "string" }, lines: { type: "string", description: "Newline-separated line-protocol rows." }, precision: { type: "string", enum: ["ns", "us", "ms", "s"], default: "ns" } },
    required: ["confirm", "lines"] } },
  { name: "influxdb_bucket_create", description: "Create a bucket with optional retention rules.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, name: { type: "string" }, description: { type: "string" },
    retention_seconds: { type: "number", description: "0 = infinite (default). Otherwise seconds before data expires." },
    schema_type: { type: "string", enum: ["implicit", "explicit"], default: "implicit" } },
    required: ["confirm", "name"] } },
  { name: "influxdb_bucket_delete", description: "Delete a bucket. Requires confirm AND confirm_target = bucket name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, id: { type: "string" }, name: { type: "string" } },
    required: ["confirm", "confirm_target"] } },
  { name: "influxdb_task_create", description: "Create a Flux task (scheduled query). Provide the FULL Flux script including the `option task = {...}` block.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, flux: { type: "string", description: "Full Flux script with option task block (name, every/cron, offset)." },
    description: { type: "string" }, status: { type: "string", enum: ["active", "inactive"], default: "active" } },
    required: ["confirm", "flux"] } },
  { name: "influxdb_task_update", description: "Update a task's flux script, status, or description.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, task_id: { type: "string" },
    flux: { type: "string" }, description: { type: "string" }, status: { type: "string", enum: ["active", "inactive"] } },
    required: ["confirm", "task_id"] } },
  { name: "influxdb_task_delete", description: "Delete a task. Requires confirm_target = task name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, task_id: { type: "string" } },
    required: ["confirm", "confirm_target", "task_id"] } },
  { name: "influxdb_task_run_now", description: "Trigger a task to run immediately (separate from its schedule).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, task_id: { type: "string" } },
    required: ["confirm", "task_id"] } },
];

const PROM_TOOLS = [
  { name: "prom_query", description: "Instant Prometheus query at a single point in time.", inputSchema: { type: "object", properties: {
    query: { type: "string" }, time: { type: "string", description: "RFC3339 timestamp or unix seconds. Defaults to server-side now()." },
    timeout: { type: "string", description: "Server-side timeout (e.g. '30s'). Defaults to PROMETHEUS_QUERY_TIMEOUT_MS." } },
    required: ["query"] } },
  { name: "prom_query_range", description: "Range Prometheus query over [start, end] with a step.", inputSchema: { type: "object", properties: {
    query: { type: "string" }, start: { type: "string" }, end: { type: "string" },
    step: { type: "string", description: "Resolution step e.g. '15s', '1m', '1h'." },
    timeout: { type: "string" } },
    required: ["query", "start", "end", "step"] } },
  { name: "prom_series", description: "Find series matching one or more selectors. Each selector is a {label=value, label=~regex} matcher.", inputSchema: { type: "object", properties: {
    match: { type: "array", items: { type: "string" }, description: "Array of selector strings, e.g. ['up', '{job=\"node\"}']." },
    start: { type: "string" }, end: { type: "string" } },
    required: ["match"] } },
  { name: "prom_label_names", description: "List all label names present (optionally restricted by selector + time range).", inputSchema: { type: "object", properties: {
    match: { type: "array", items: { type: "string" } }, start: { type: "string" }, end: { type: "string" } } } },
  { name: "prom_label_values", description: "List values for a single label.", inputSchema: { type: "object", properties: {
    label: { type: "string" }, match: { type: "array", items: { type: "string" } }, start: { type: "string" }, end: { type: "string" } },
    required: ["label"] } },
  { name: "prom_targets", description: "Active scrape targets with health, lastScrape time, lastError. Filter by state: active|dropped|any.", inputSchema: { type: "object", properties: {
    state: { type: "string", enum: ["active", "dropped", "any"], default: "active" }, scrape_pool: { type: "string" } } } },
  { name: "prom_rules", description: "Configured alerting + recording rules with current state.", inputSchema: { type: "object", properties: {
    type: { type: "string", enum: ["alert", "record"], description: "Filter to alert or record rules." } } } },
  { name: "prom_alerts", description: "Currently firing alerts (the ones that are sending to Alertmanager).", inputSchema: { type: "object", properties: {} } },
  { name: "prom_metadata", description: "Metric metadata — type (counter/gauge/histogram/summary), help text, unit. Filter by metric name.", inputSchema: { type: "object", properties: { metric: { type: "string" }, limit: { type: "number" } } } },
  { name: "prom_status_buildinfo", description: "Prometheus build version, commit, branch, build user/date.", inputSchema: { type: "object", properties: {} } },
  { name: "prom_status_runtimeinfo", description: "Runtime info: start time, last config reload, GC duration, goroutines.", inputSchema: { type: "object", properties: {} } },
  { name: "prom_status_flags", description: "Server runtime flags (the values of every CLI flag).", inputSchema: { type: "object", properties: {} } },
  { name: "prom_status_tsdb", description: "TSDB stats: head series, head chunks, top label-value pairs by series count.", inputSchema: { type: "object", properties: {} } },
];

const TOOLS = [...INFLUX_TOOLS, ...PROM_TOOLS];

// -------- handlers --------

const server = new Server(
  { name: "time-series-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

function influxBucket(args) {
  return ensureString(args.bucket || INFLUX_BUCKET, "bucket");
}

function escapeFluxString(s) {
  return String(s).replace(/\\/g, "\\\\").replace(/"/g, '\\"');
}

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    let result;
    switch (name) {
      // -------- InfluxDB --------
      case "influxdb_health":
        requireInflux();
        result = await influxFetch("/health");
        break;
      case "influxdb_orgs_list":
        requireInflux();
        result = await influxFetch("/api/v2/orgs", { query: { limit: args.limit || 20 } });
        break;
      case "influxdb_buckets_list":
        requireInflux();
        result = await influxFetch("/api/v2/buckets", { query: { org: INFLUX_ORG, name: args.name, limit: args.limit || 50 } });
        break;
      case "influxdb_bucket_get":
        requireInflux();
        if (args.id) result = await influxFetch(`/api/v2/buckets/${encodeURIComponent(args.id)}`);
        else if (args.name) {
          const list = await influxFetch("/api/v2/buckets", { query: { org: INFLUX_ORG, name: args.name } });
          result = (list.buckets || [])[0] || { not_found: args.name };
        } else throw new Error("provide id or name");
        break;
      case "influxdb_measurements_list": {
        requireInflux();
        const bucket = influxBucket(args);
        const flux = `import "influxdata/influxdb/schema"
schema.measurements(bucket: "${escapeFluxString(bucket)}", start: ${args.start || "-30d"}, stop: ${args.stop || "now()"})`;
        const csv = await influxFetch(`/api/v2/query?org=${encodeURIComponent(INFLUX_ORG)}`, {
          method: "POST", body: { query: flux, type: "flux" }, accept: "application/csv",
          contentType: "application/json", useReadToken: true, timeout: INFLUX_QUERY_TIMEOUT_MS,
        });
        result = parseAnnotatedCSV(csv);
        break;
      }
      case "influxdb_tag_keys": {
        requireInflux();
        const bucket = influxBucket(args);
        ensureString(args.measurement, "measurement");
        const flux = `import "influxdata/influxdb/schema"
schema.measurementTagKeys(bucket: "${escapeFluxString(bucket)}", measurement: "${escapeFluxString(args.measurement)}", start: ${args.start || "-30d"}, stop: ${args.stop || "now()"})`;
        const csv = await influxFetch(`/api/v2/query?org=${encodeURIComponent(INFLUX_ORG)}`, {
          method: "POST", body: { query: flux, type: "flux" }, accept: "application/csv",
          contentType: "application/json", useReadToken: true, timeout: INFLUX_QUERY_TIMEOUT_MS,
        });
        result = parseAnnotatedCSV(csv);
        break;
      }
      case "influxdb_tag_values": {
        requireInflux();
        const bucket = influxBucket(args);
        ensureString(args.measurement, "measurement");
        ensureString(args.tag, "tag");
        const flux = `import "influxdata/influxdb/schema"
schema.measurementTagValues(bucket: "${escapeFluxString(bucket)}", measurement: "${escapeFluxString(args.measurement)}", tag: "${escapeFluxString(args.tag)}", start: ${args.start || "-30d"}, stop: ${args.stop || "now()"})`;
        const csv = await influxFetch(`/api/v2/query?org=${encodeURIComponent(INFLUX_ORG)}`, {
          method: "POST", body: { query: flux, type: "flux" }, accept: "application/csv",
          contentType: "application/json", useReadToken: true, timeout: INFLUX_QUERY_TIMEOUT_MS,
        });
        result = parseAnnotatedCSV(csv);
        break;
      }
      case "influxdb_field_keys": {
        requireInflux();
        const bucket = influxBucket(args);
        ensureString(args.measurement, "measurement");
        const flux = `import "influxdata/influxdb/schema"
schema.measurementFieldKeys(bucket: "${escapeFluxString(bucket)}", measurement: "${escapeFluxString(args.measurement)}", start: ${args.start || "-30d"}, stop: ${args.stop || "now()"})`;
        const csv = await influxFetch(`/api/v2/query?org=${encodeURIComponent(INFLUX_ORG)}`, {
          method: "POST", body: { query: flux, type: "flux" }, accept: "application/csv",
          contentType: "application/json", useReadToken: true, timeout: INFLUX_QUERY_TIMEOUT_MS,
        });
        result = parseAnnotatedCSV(csv);
        break;
      }
      case "influxdb_flux_query": {
        requireInflux();
        ensureString(args.query, "query");
        const org = args.org || INFLUX_ORG;
        const csv = await influxFetch(`/api/v2/query?org=${encodeURIComponent(org)}`, {
          method: "POST",
          body: { query: args.query, type: "flux", ...(args.dialect ? { dialect: args.dialect } : {}) },
          accept: "application/csv",
          contentType: "application/json",
          useReadToken: true,
          timeout: INFLUX_QUERY_TIMEOUT_MS,
        });
        result = parseAnnotatedCSV(csv);
        break;
      }
      case "influxdb_influxql_query": {
        requireInflux();
        ensureString(args.db, "db");
        ensureString(args.query, "query");
        result = await influxFetch("/query", {
          query: { db: args.db, q: args.query, ...(args.epoch ? { epoch: args.epoch } : {}) },
          useReadToken: true, timeout: INFLUX_QUERY_TIMEOUT_MS,
        });
        break;
      }
      case "influxdb_tasks_list":
        requireInflux();
        result = await influxFetch("/api/v2/tasks", { query: { org: INFLUX_ORG, limit: args.limit || 50, name: args.name } });
        break;
      case "influxdb_task_get":
        requireInflux();
        ensureString(args.task_id, "task_id");
        result = await influxFetch(`/api/v2/tasks/${encodeURIComponent(args.task_id)}`);
        break;
      case "influxdb_task_runs":
        requireInflux();
        ensureString(args.task_id, "task_id");
        result = await influxFetch(`/api/v2/tasks/${encodeURIComponent(args.task_id)}/runs`, { query: { limit: args.limit || 20 } });
        break;

      case "influxdb_write_line_protocol": {
        requireInflux();
        requireConfirm(args, name);
        const bucket = influxBucket(args);
        ensureString(args.lines, "lines");
        const precision = args.precision || "ns";
        const path = `/api/v2/write?org=${encodeURIComponent(INFLUX_ORG)}&bucket=${encodeURIComponent(bucket)}&precision=${encodeURIComponent(precision)}`;
        await influxFetch(path, {
          method: "POST",
          body: args.lines,
          contentType: "text/plain; charset=utf-8",
          accept: "application/json",
        });
        result = { written: true, bucket, lines_count: args.lines.split(/\r?\n/).filter((l) => l.trim()).length };
        break;
      }
      case "influxdb_bucket_create": {
        requireInflux();
        requireConfirm(args, name);
        ensureString(args.name, "name");
        // Resolve org id from configured org name.
        const orgs = await influxFetch("/api/v2/orgs", { query: { org: INFLUX_ORG } });
        const orgID = (orgs.orgs || []).find((o) => o.name === INFLUX_ORG)?.id;
        if (!orgID) throw new Error(`Could not resolve orgID for INFLUXDB_ORG='${INFLUX_ORG}'`);
        const body = {
          orgID,
          name: args.name,
          ...(args.description ? { description: args.description } : {}),
          schemaType: args.schema_type || "implicit",
          retentionRules: args.retention_seconds && args.retention_seconds > 0
            ? [{ type: "expire", everySeconds: args.retention_seconds }]
            : [],
        };
        result = await influxFetch("/api/v2/buckets", { method: "POST", body });
        break;
      }
      case "influxdb_bucket_delete": {
        requireInflux();
        requireConfirm(args, name);
        let bucketID = args.id;
        let bucketName = args.name;
        if (!bucketID) {
          const list = await influxFetch("/api/v2/buckets", { query: { org: INFLUX_ORG, name: bucketName } });
          const b = (list.buckets || [])[0];
          if (!b) throw new Error(`bucket '${bucketName}' not found in org '${INFLUX_ORG}'`);
          bucketID = b.id;
          bucketName = b.name;
        } else if (!bucketName) {
          const b = await influxFetch(`/api/v2/buckets/${encodeURIComponent(bucketID)}`);
          bucketName = b.name;
        }
        requireConfirmTarget(args, bucketName, name);
        const r = await influxFetchOk(`/api/v2/buckets/${encodeURIComponent(bucketID)}`, { method: "DELETE" });
        if (!r.ok) throw new Error(`Bucket delete failed ${r.status}: ${r.text.slice(0, 300)}`);
        result = { deleted: true, id: bucketID, name: bucketName };
        break;
      }
      case "influxdb_task_create": {
        requireInflux();
        requireConfirm(args, name);
        ensureString(args.flux, "flux");
        const body = {
          flux: args.flux, org: INFLUX_ORG,
          ...(args.description ? { description: args.description } : {}),
          status: args.status || "active",
        };
        result = await influxFetch("/api/v2/tasks", { method: "POST", body });
        break;
      }
      case "influxdb_task_update": {
        requireInflux();
        requireConfirm(args, name);
        ensureString(args.task_id, "task_id");
        const body = {};
        for (const k of ["flux", "description", "status"]) if (args[k] !== undefined) body[k] = args[k];
        result = await influxFetch(`/api/v2/tasks/${encodeURIComponent(args.task_id)}`, { method: "PATCH", body });
        break;
      }
      case "influxdb_task_delete": {
        requireInflux();
        requireConfirm(args, name);
        ensureString(args.task_id, "task_id");
        const t = await influxFetch(`/api/v2/tasks/${encodeURIComponent(args.task_id)}`);
        const taskName = t.name || "";
        requireConfirmTarget(args, taskName, name);
        const r = await influxFetchOk(`/api/v2/tasks/${encodeURIComponent(args.task_id)}`, { method: "DELETE" });
        if (!r.ok) throw new Error(`Task delete failed ${r.status}: ${r.text.slice(0, 300)}`);
        result = { deleted: true, id: args.task_id, name: taskName };
        break;
      }
      case "influxdb_task_run_now": {
        requireInflux();
        requireConfirm(args, name);
        ensureString(args.task_id, "task_id");
        result = await influxFetch(`/api/v2/tasks/${encodeURIComponent(args.task_id)}/runs`, { method: "POST", body: {} });
        break;
      }

      // -------- Prometheus --------
      case "prom_query":
        requireProm();
        ensureString(args.query, "query");
        result = await promFetch("/api/v1/query", { method: "POST", body: { query: args.query, time: args.time, timeout: args.timeout } });
        break;
      case "prom_query_range":
        requireProm();
        ensureString(args.query, "query");
        ensureString(args.start, "start");
        ensureString(args.end, "end");
        ensureString(args.step, "step");
        result = await promFetch("/api/v1/query_range", { method: "POST", body: { query: args.query, start: args.start, end: args.end, step: args.step, timeout: args.timeout } });
        break;
      case "prom_series":
        requireProm();
        if (!Array.isArray(args.match) || !args.match.length) throw new Error("match must be a non-empty array of selector strings");
        result = await promFetch("/api/v1/series", { method: "POST", body: { "match[]": args.match, start: args.start, end: args.end } });
        break;
      case "prom_label_names":
        requireProm();
        result = await promFetch("/api/v1/labels", { method: "POST", body: { "match[]": args.match || [], start: args.start, end: args.end } });
        break;
      case "prom_label_values":
        requireProm();
        ensureString(args.label, "label");
        result = await promFetch(`/api/v1/label/${encodeURIComponent(args.label)}/values`, { query: { "match[]": args.match || [], start: args.start, end: args.end } });
        break;
      case "prom_targets":
        requireProm();
        result = await promFetch("/api/v1/targets", { query: { state: args.state || "active", scrapePool: args.scrape_pool } });
        break;
      case "prom_rules":
        requireProm();
        result = await promFetch("/api/v1/rules", { query: { type: args.type } });
        break;
      case "prom_alerts":
        requireProm();
        result = await promFetch("/api/v1/alerts");
        break;
      case "prom_metadata":
        requireProm();
        result = await promFetch("/api/v1/metadata", { query: { metric: args.metric, limit: args.limit } });
        break;
      case "prom_status_buildinfo":
        requireProm();
        result = await promFetch("/api/v1/status/buildinfo");
        break;
      case "prom_status_runtimeinfo":
        requireProm();
        result = await promFetch("/api/v1/status/runtimeinfo");
        break;
      case "prom_status_flags":
        requireProm();
        result = await promFetch("/api/v1/status/flags");
        break;
      case "prom_status_tsdb":
        requireProm();
        result = await promFetch("/api/v1/status/tsdb");
        break;

      default:
        throw new Error(`Unknown tool: ${name}`);
    }
    return { content: [{ type: "text", text: typeof result === "string" ? result : JSON.stringify(result, null, 2) }] };
  } catch (e) {
    return { isError: true, content: [{ type: "text", text: `ERROR: ${scrubError(e)}` }] };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
process.stderr.write(`time-series-mcp ready (influx=${HAS_INFLUX} prom=${HAS_PROM})\n`);
