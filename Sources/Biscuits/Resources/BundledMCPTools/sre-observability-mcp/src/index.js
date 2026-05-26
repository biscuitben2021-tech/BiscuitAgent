#!/usr/bin/env node
// sre-observability-mcp — SRE + observability toolkit over Prometheus / Loki / Grafana with
// SLO math, burn-rate alert generation, and correlation helpers.
// All operations are read-only. Credentials live in-memory for the process lifetime.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import dns from "node:dns/promises";
import net from "node:net";

// ----- Constants -----

const DEFAULT_TIMEOUT_MS = 30_000;
const MAX_RESPONSE_BYTES = 5 * 1024 * 1024; // 5 MB
const USER_AGENT = "sre-observability-mcp/1.0";

// Minimum SLO and maximum burn rate thresholds for sanity checks.
const MIN_SLO = 0.5; // 50% — below this, ask the user if they really mean it.
const MAX_SLO = 1 - 1e-6; // cap below 1 to avoid divide-by-zero in budget math.

// ----- Config (in-memory) -----

const config = {
  prometheus: null, // { url, bearer?, basic?, allowPrivate? }
  loki: null,
  grafana: null, // { url, apiKey?, basic?, allowPrivate? }
};

// ----- Small helpers -----

function argText(content) {
  return { content: [{ type: "text", text: typeof content === "string" ? content : JSON.stringify(content, null, 2) }] };
}
function errText(msg) {
  return { content: [{ type: "text", text: `error: ${msg}` }], isError: true };
}
function redact(obj) {
  if (!obj) return obj;
  const clone = { ...obj };
  for (const k of ["bearer", "apiKey", "basic", "password", "token"]) {
    if (clone[k]) clone[k] = "***";
  }
  return clone;
}
function isPrivateIP(host) {
  if (!net.isIP(host)) return false;
  if (net.isIPv4(host)) {
    const [a, b] = host.split(".").map(Number);
    if (a === 10) return true;
    if (a === 172 && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 127) return true;
    if (a === 169 && b === 254) return true;
    if (a === 0) return true;
    return false;
  }
  const lower = host.toLowerCase();
  if (lower === "::1") return true;
  if (lower.startsWith("fe80:")) return true;
  if (lower.startsWith("fc") || lower.startsWith("fd")) return true;
  return false;
}
async function validateEndpoint(rawUrl, allowPrivate) {
  let u;
  try { u = new URL(rawUrl); } catch { throw new Error(`invalid url: ${rawUrl}`); }
  if (u.protocol !== "http:" && u.protocol !== "https:") {
    throw new Error(`url must be http or https: ${rawUrl}`);
  }
  const host = u.hostname;
  if (!host) throw new Error(`url is missing hostname`);
  // Resolve hostname to check against private IP ranges.
  let ips = [];
  if (net.isIP(host)) {
    ips = [host];
  } else {
    try {
      const resolved = await dns.lookup(host, { all: true });
      ips = resolved.map((r) => r.address);
    } catch (e) {
      throw new Error(`dns resolution failed for ${host}: ${e.message}`);
    }
  }
  if (!allowPrivate) {
    for (const ip of ips) {
      if (isPrivateIP(ip)) {
        throw new Error(`refusing to connect to private address ${ip} for ${host}; pass allowPrivate:true for on-cluster use`);
      }
    }
  }
  return u.toString();
}

function buildAuthHeaders(target) {
  const h = { "User-Agent": USER_AGENT, Accept: "application/json" };
  if (!target) return h;
  if (target.bearer) h["Authorization"] = `Bearer ${target.bearer}`;
  if (target.apiKey) h["Authorization"] = `Bearer ${target.apiKey}`;
  if (target.basic) {
    const b64 = Buffer.from(target.basic).toString("base64");
    h["Authorization"] = `Basic ${b64}`;
  }
  return h;
}

async function httpGetJSON(baseUrl, pathAndQuery, target, opts = {}) {
  if (!baseUrl) throw new Error("endpoint not configured — call obs_configure first");
  const url = new URL(pathAndQuery, baseUrl).toString();
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), opts.timeoutMs ?? DEFAULT_TIMEOUT_MS);
  try {
    const resp = await fetch(url, {
      method: "GET",
      headers: buildAuthHeaders(target),
      signal: ctrl.signal,
      redirect: "follow",
    });
    if (!resp.ok) {
      const body = await resp.text().catch(() => "");
      throw new Error(`HTTP ${resp.status} ${resp.statusText}: ${body.slice(0, 500)}`);
    }
    const contentLength = resp.headers.get("content-length");
    if (contentLength && Number(contentLength) > MAX_RESPONSE_BYTES) {
      throw new Error(`response too large (${contentLength} bytes)`);
    }
    const text = await resp.text();
    if (text.length > MAX_RESPONSE_BYTES) {
      throw new Error(`response too large (${text.length} bytes)`);
    }
    try { return JSON.parse(text); } catch {
      throw new Error(`non-JSON response: ${text.slice(0, 500)}`);
    }
  } finally { clearTimeout(t); }
}

function nowSeconds() { return Math.floor(Date.now() / 1000); }

function parseTime(t) {
  if (t === undefined || t === null || t === "") return nowSeconds();
  if (typeof t === "number") return t;
  if (typeof t === "string") {
    const asNum = Number(t);
    if (Number.isFinite(asNum) && /^-?\d+(\.\d+)?$/.test(t)) return asNum;
    const parsed = Date.parse(t);
    if (Number.isFinite(parsed)) return Math.floor(parsed / 1000);
  }
  throw new Error(`invalid time: ${t}`);
}

function parseDurationToSeconds(d) {
  if (typeof d === "number") return d;
  if (typeof d !== "string") throw new Error(`invalid duration: ${d}`);
  const m = d.match(/^(\d+(?:\.\d+)?)(ms|s|m|h|d|w)$/);
  if (!m) throw new Error(`invalid duration (use e.g. 30s, 5m, 1h, 7d): ${d}`);
  const v = Number(m[1]);
  const unit = m[2];
  switch (unit) {
    case "ms": return v / 1000;
    case "s": return v;
    case "m": return v * 60;
    case "h": return v * 3600;
    case "d": return v * 86400;
    case "w": return v * 86400 * 7;
  }
  throw new Error(`unreachable`);
}

function sloValidate(target) {
  if (typeof target !== "number" || !Number.isFinite(target)) throw new Error("slo target must be a number");
  if (target <= 0 || target >= 1) throw new Error("slo target must be in (0, 1)");
  if (target < MIN_SLO) throw new Error(`slo target ${target} is below ${MIN_SLO} — unusual, confirm by passing explicit value`);
  if (target > MAX_SLO) throw new Error(`slo target ${target} is too close to 1.0 — burn-rate math becomes unstable`);
  return target;
}

// ----- Prometheus wrappers -----

async function promQueryInstant(query, time) {
  const q = new URLSearchParams();
  q.set("query", query);
  if (time !== undefined) q.set("time", String(time));
  return httpGetJSON(config.prometheus?.url, `/api/v1/query?${q}`, config.prometheus);
}
async function promQueryRange(query, start, end, step) {
  const q = new URLSearchParams();
  q.set("query", query);
  q.set("start", String(start));
  q.set("end", String(end));
  q.set("step", String(step));
  return httpGetJSON(config.prometheus?.url, `/api/v1/query_range?${q}`, config.prometheus);
}

// Extract a single scalar or the first sample value from a Prometheus response.
function firstValue(resp) {
  if (resp?.status !== "success") throw new Error(`prometheus: ${resp?.error ?? "unknown error"}`);
  const data = resp?.data;
  if (!data) return null;
  if (data.resultType === "scalar" || data.resultType === "string") {
    return Number(data.result?.[1]);
  }
  if (data.resultType === "vector") {
    const r = data.result?.[0];
    if (!r) return null;
    return Number(r.value?.[1]);
  }
  if (data.resultType === "matrix") {
    const r = data.result?.[0];
    if (!r) return null;
    const v = r.values?.[r.values.length - 1];
    if (!v) return null;
    return Number(v[1]);
  }
  return null;
}

// ----- SLO / burn-rate math -----

function burnRateFromRatio(errorRatio, target) {
  const allowed = 1 - target;
  if (allowed <= 0) return Infinity;
  return errorRatio / allowed;
}

function budgetRemaining(errorRatio, target) {
  const allowed = 1 - target;
  if (allowed <= 0) return 0;
  return 1 - errorRatio / allowed; // fraction of budget remaining
}

// Google SRE workbook multi-window, multi-burn-rate alert recommendations.
// Assumes a 30-day SLO window. The factors (14.4 / 6 / 3) and windows come from
// Chapter 5, Table 5-2 of the SRE Workbook.
function burnRateAlertRules({ sloName, goodSelector, totalSelector, target }) {
  const svc = sloName.replace(/[^a-zA-Z0-9_]/g, "_");
  const errExprFor = (win) =>
    `(1 - (sum(rate(${goodSelector}[${win}])) / sum(rate(${totalSelector}[${win}]))))`;
  const rules = [
    {
      alert: `${svc}_FastBurn`,
      expr: `${errExprFor("1h")} > ${(14.4 * (1 - target)).toFixed(10)} and ${errExprFor("5m")} > ${(14.4 * (1 - target)).toFixed(10)}`,
      for: "2m",
      labels: { severity: "page", slo: sloName },
      annotations: {
        summary: `SLO fast burn on ${sloName}`,
        description: "Error budget is burning >14.4x faster than allowed — at this rate the monthly budget will be exhausted in under 2 days.",
      },
    },
    {
      alert: `${svc}_SlowBurn`,
      expr: `${errExprFor("6h")} > ${(6 * (1 - target)).toFixed(10)} and ${errExprFor("30m")} > ${(6 * (1 - target)).toFixed(10)}`,
      for: "15m",
      labels: { severity: "ticket", slo: sloName },
      annotations: {
        summary: `SLO slow burn on ${sloName}`,
        description: "Error budget burning >6x faster than allowed over the last 6h.",
      },
    },
    {
      alert: `${svc}_LongBurn`,
      expr: `${errExprFor("3d")} > ${(3 * (1 - target)).toFixed(10)} and ${errExprFor("6h")} > ${(3 * (1 - target)).toFixed(10)}`,
      for: "1h",
      labels: { severity: "ticket", slo: sloName },
      annotations: {
        summary: `SLO long burn on ${sloName}`,
        description: "Error budget burning >3x faster than allowed over the last 3d — likely a slow regression.",
      },
    },
  ];
  return rules;
}

// ----- Golden-signal queries -----
// RED: Rate, Errors, Duration — one line per http-ish service.
// USE: Utilization, Saturation, Errors — one line per node/cgroup.

function redQueries(service) {
  const esc = service.replace(/"/g, '\\"');
  return {
    rate_rps: `sum(rate(http_requests_total{service="${esc}"}[5m]))`,
    errors_rps: `sum(rate(http_requests_total{service="${esc}",code=~"5.."}[5m]))`,
    error_ratio: `sum(rate(http_requests_total{service="${esc}",code=~"5.."}[5m])) / clamp_min(sum(rate(http_requests_total{service="${esc}"}[5m])), 1e-9)`,
    p50_s: `histogram_quantile(0.50, sum by (le) (rate(http_request_duration_seconds_bucket{service="${esc}"}[5m])))`,
    p95_s: `histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket{service="${esc}"}[5m])))`,
    p99_s: `histogram_quantile(0.99, sum by (le) (rate(http_request_duration_seconds_bucket{service="${esc}"}[5m])))`,
  };
}
function useQueries(host) {
  const esc = host.replace(/"/g, '\\"');
  return {
    cpu_utilization: `avg(1 - rate(node_cpu_seconds_total{mode="idle",instance="${esc}"}[5m]))`,
    mem_utilization: `1 - (node_memory_MemAvailable_bytes{instance="${esc}"} / node_memory_MemTotal_bytes{instance="${esc}"})`,
    disk_utilization: `max(1 - (node_filesystem_avail_bytes{instance="${esc}",fstype!~"tmpfs|overlay"} / node_filesystem_size_bytes{instance="${esc}",fstype!~"tmpfs|overlay"}))`,
    load1_per_cpu: `avg(node_load1{instance="${esc}"}) / count(count by (cpu) (node_cpu_seconds_total{instance="${esc}"}))`,
    cpu_saturation_runqueue: `avg(node_schedstat_waiting_seconds_total{instance="${esc}"})`,
    disk_io_saturation: `max(rate(node_disk_io_time_weighted_seconds_total{instance="${esc}"}[5m]))`,
    net_errors_rps: `sum(rate(node_network_receive_errs_total{instance="${esc}"}[5m])) + sum(rate(node_network_transmit_errs_total{instance="${esc}"}[5m]))`,
  };
}

// ----- Loki wrappers -----

async function lokiQueryInstant(query, limit, time) {
  const q = new URLSearchParams();
  q.set("query", query);
  if (limit !== undefined) q.set("limit", String(limit));
  if (time !== undefined) q.set("time", String(Math.floor(time * 1e9))); // Loki wants nanoseconds
  return httpGetJSON(config.loki?.url, `/loki/api/v1/query?${q}`, config.loki);
}
async function lokiQueryRange(query, start, end, limit, direction) {
  const q = new URLSearchParams();
  q.set("query", query);
  q.set("start", String(Math.floor(start * 1e9)));
  q.set("end", String(Math.floor(end * 1e9)));
  if (limit !== undefined) q.set("limit", String(limit));
  if (direction) q.set("direction", direction);
  return httpGetJSON(config.loki?.url, `/loki/api/v1/query_range?${q}`, config.loki);
}

// ----- Tool registry -----

const TOOLS = [
  {
    name: "obs_configure",
    description: "Set Prometheus / Loki / Grafana endpoints + credentials for this process lifetime. Credentials never persist to disk. Pass allowPrivate:true for on-cluster use of RFC1918 addresses.",
    inputSchema: {
      type: "object",
      properties: {
        prometheus: {
          type: "object",
          properties: {
            url: { type: "string" },
            bearer: { type: "string" },
            basic: { type: "string", description: "user:password for HTTP basic auth" },
            allowPrivate: { type: "boolean" },
          },
        },
        loki: {
          type: "object",
          properties: {
            url: { type: "string" },
            bearer: { type: "string" },
            basic: { type: "string" },
            allowPrivate: { type: "boolean" },
          },
        },
        grafana: {
          type: "object",
          properties: {
            url: { type: "string" },
            apiKey: { type: "string" },
            basic: { type: "string" },
            allowPrivate: { type: "boolean" },
          },
        },
      },
    },
  },
  {
    name: "obs_status",
    description: "Report configured endpoints (credentials redacted) and their reachability via a shallow API probe.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "prom_query",
    description: "Prometheus instant query. time defaults to now.",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        time: { type: ["string", "number"], description: "unix seconds or RFC3339" },
      },
    },
  },
  {
    name: "prom_range",
    description: "Prometheus range query. start/end accept unix seconds or RFC3339. step accepts '30s', '1m', etc. or seconds.",
    inputSchema: {
      type: "object",
      required: ["query", "start", "end", "step"],
      properties: {
        query: { type: "string" },
        start: { type: ["string", "number"] },
        end: { type: ["string", "number"] },
        step: { type: ["string", "number"] },
      },
    },
  },
  {
    name: "prom_series",
    description: "Discover series matching a list of matchers, e.g. ['up','http_requests_total{service=\"api\"}'].",
    inputSchema: {
      type: "object",
      required: ["match"],
      properties: {
        match: { type: "array", items: { type: "string" }, minItems: 1 },
        start: { type: ["string", "number"] },
        end: { type: ["string", "number"] },
      },
    },
  },
  {
    name: "prom_labels",
    description: "List all label names in the Prometheus TSDB.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "prom_label_values",
    description: "List the values for one label.",
    inputSchema: {
      type: "object",
      required: ["label"],
      properties: { label: { type: "string" } },
    },
  },
  {
    name: "prom_targets",
    description: "Scrape-target inventory with up/down state and last-scrape duration.",
    inputSchema: {
      type: "object",
      properties: {
        state: { type: "string", enum: ["active", "dropped", "any"] },
      },
    },
  },
  {
    name: "prom_rules",
    description: "Recording + alerting rule inventory.",
    inputSchema: {
      type: "object",
      properties: {
        type: { type: "string", enum: ["alert", "record"] },
      },
    },
  },
  {
    name: "prom_alerts_active",
    description: "Currently firing alerts.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "loki_query",
    description: "LogQL instant query at time T. Example: '{service=\"api\"} |= \"panic\"'.",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        limit: { type: "number" },
        time: { type: ["string", "number"] },
      },
    },
  },
  {
    name: "loki_range",
    description: "LogQL range query across a time window.",
    inputSchema: {
      type: "object",
      required: ["query", "start", "end"],
      properties: {
        query: { type: "string" },
        start: { type: ["string", "number"] },
        end: { type: ["string", "number"] },
        limit: { type: "number" },
        direction: { type: "string", enum: ["forward", "backward"] },
      },
    },
  },
  {
    name: "loki_tail_snapshot",
    description: "Snapshot of the last N log lines for a LogQL expression over the last window (e.g. '5m').",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        window: { type: "string", default: "5m" },
        limit: { type: "number", default: 200 },
      },
    },
  },
  {
    name: "loki_labels",
    description: "List label names known to Loki in a window.",
    inputSchema: {
      type: "object",
      properties: {
        start: { type: ["string", "number"] },
        end: { type: ["string", "number"] },
      },
    },
  },
  {
    name: "loki_label_values",
    description: "Values for one Loki label.",
    inputSchema: {
      type: "object",
      required: ["label"],
      properties: {
        label: { type: "string" },
        start: { type: ["string", "number"] },
        end: { type: ["string", "number"] },
      },
    },
  },
  {
    name: "grafana_list_dashboards",
    description: "Search Grafana dashboards by query / tag.",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string" },
        tag: { type: "string" },
        limit: { type: "number" },
      },
    },
  },
  {
    name: "grafana_get_dashboard",
    description: "Fetch a dashboard by UID (raw JSON model).",
    inputSchema: {
      type: "object",
      required: ["uid"],
      properties: { uid: { type: "string" } },
    },
  },
  {
    name: "grafana_list_alerts",
    description: "List Grafana unified alerting rules.",
    inputSchema: {
      type: "object",
      properties: {
        folder: { type: "string" },
        state: { type: "string", enum: ["ok", "firing", "pending", "normal", "alerting", "no_data", "error"] },
      },
    },
  },
  {
    name: "grafana_alert_history",
    description: "State-transition history for Grafana alerts in a time window (best-effort — requires state-history export endpoint).",
    inputSchema: {
      type: "object",
      required: ["start", "end"],
      properties: {
        start: { type: ["string", "number"] },
        end: { type: ["string", "number"] },
        ruleUid: { type: "string" },
      },
    },
  },
  {
    name: "slo_error_budget",
    description: "Compute SLO compliance + remaining error budget + current burn rate. good_query and total_query are PromQL expressions returning matching rate()-style counts (usually over the SLO window such as [30d]).",
    inputSchema: {
      type: "object",
      required: ["good_query", "total_query", "target"],
      properties: {
        good_query: { type: "string" },
        total_query: { type: "string" },
        target: { type: "number", description: "e.g. 0.999 for 99.9%" },
        window: { type: "string", description: "optional — ignored for math, kept in output for context" },
      },
    },
  },
  {
    name: "slo_burn_rate_alerts",
    description: "Generate Google-SRE-workbook multi-window burn-rate alerting rules for an SLO. Returns YAML-ready alert definitions and the ready-to-paste Prometheus rule group.",
    inputSchema: {
      type: "object",
      required: ["slo_name", "good_selector", "total_selector", "target"],
      properties: {
        slo_name: { type: "string" },
        good_selector: { type: "string", description: "Prometheus selector counting successful events, e.g. 'http_requests_total{service=\"api\",code!~\"5..\"}'" },
        total_selector: { type: "string", description: "Prometheus selector counting all events, e.g. 'http_requests_total{service=\"api\"}'" },
        target: { type: "number" },
      },
    },
  },
  {
    name: "slo_check_fast_burn",
    description: "Is the service currently in a fast-burn condition (>=14.4x burn rate over 1h AND 5m)?",
    inputSchema: {
      type: "object",
      required: ["good_selector", "total_selector", "target"],
      properties: {
        good_selector: { type: "string" },
        total_selector: { type: "string" },
        target: { type: "number" },
      },
    },
  },
  {
    name: "correlate_alerts",
    description: "Given a time window, fetch currently firing + historical alerts from Prometheus and Grafana and group them by shared labels (service, cluster, instance) to suggest likely root / cascade relations.",
    inputSchema: {
      type: "object",
      properties: {
        window: { type: "string", default: "1h" },
      },
    },
  },
  {
    name: "golden_signals",
    description: "RED (services) or USE (nodes) snapshot. kind='red' needs 'service', kind='use' needs 'host'.",
    inputSchema: {
      type: "object",
      required: ["kind"],
      properties: {
        kind: { type: "string", enum: ["red", "use"] },
        service: { type: "string" },
        host: { type: "string" },
      },
    },
  },
  {
    name: "red_snapshot",
    description: "Shortcut for kind='red' — rate / errors / p50/p95/p99 latency for a named service.",
    inputSchema: {
      type: "object",
      required: ["service"],
      properties: { service: { type: "string" } },
    },
  },
  {
    name: "use_snapshot",
    description: "Shortcut for kind='use' — utilization / saturation / errors for a host or instance label value.",
    inputSchema: {
      type: "object",
      required: ["host"],
      properties: { host: { type: "string" } },
    },
  },
  {
    name: "p50_p95_p99",
    description: "Compute p50 / p95 / p99 for a histogram metric over a window. Give the bucket metric name (e.g. 'http_request_duration_seconds_bucket') and an optional label filter.",
    inputSchema: {
      type: "object",
      required: ["bucket_metric"],
      properties: {
        bucket_metric: { type: "string" },
        label_filter: { type: "string", description: "optional, e.g. 'service=\"api\",route=\"/v1/search\"'" },
        window: { type: "string", default: "5m" },
      },
    },
  },
  {
    name: "top_k_offenders",
    description: "Top-K time series by a metric over a window.",
    inputSchema: {
      type: "object",
      required: ["metric"],
      properties: {
        metric: { type: "string" },
        window: { type: "string", default: "5m" },
        k: { type: "number", default: 10 },
        group_by: { type: "string", description: "label to group by, e.g. 'service' or 'instance'", default: "" },
        aggregator: { type: "string", enum: ["rate_sum", "rate_avg", "sum", "avg", "max"], default: "rate_sum" },
      },
    },
  },
  {
    name: "log_spike_analyzer",
    description: "Given a time T, compare log-line frequency by a selected label in [T-window, T] vs [T-2*window, T-window] and return labels with the largest frequency growth.",
    inputSchema: {
      type: "object",
      required: ["selector", "group_label"],
      properties: {
        selector: { type: "string", description: "LogQL selector e.g. '{service=\"api\"}'" },
        group_label: { type: "string", description: "label to group by (usually 'level' or a parsed field)" },
        t: { type: ["string", "number"], description: "spike time, defaults to now" },
        window: { type: "string", default: "5m" },
      },
    },
  },
];

// ----- Tool implementations -----

async function tool_obs_configure(args) {
  const out = {};
  if (args.prometheus) {
    const url = await validateEndpoint(args.prometheus.url, !!args.prometheus.allowPrivate);
    config.prometheus = { ...args.prometheus, url };
    out.prometheus = redact(config.prometheus);
  }
  if (args.loki) {
    const url = await validateEndpoint(args.loki.url, !!args.loki.allowPrivate);
    config.loki = { ...args.loki, url };
    out.loki = redact(config.loki);
  }
  if (args.grafana) {
    const url = await validateEndpoint(args.grafana.url, !!args.grafana.allowPrivate);
    config.grafana = { ...args.grafana, url };
    out.grafana = redact(config.grafana);
  }
  return argText({ ok: true, configured: out });
}

async function tool_obs_status() {
  const out = {
    prometheus: config.prometheus ? { ...redact(config.prometheus), reachable: null } : null,
    loki: config.loki ? { ...redact(config.loki), reachable: null } : null,
    grafana: config.grafana ? { ...redact(config.grafana), reachable: null } : null,
  };
  if (config.prometheus) {
    try { await httpGetJSON(config.prometheus.url, "/api/v1/status/buildinfo", config.prometheus, { timeoutMs: 5000 }); out.prometheus.reachable = true; }
    catch (e) { out.prometheus.reachable = false; out.prometheus.error = String(e.message).slice(0, 300); }
  }
  if (config.loki) {
    try { await httpGetJSON(config.loki.url, "/ready", config.loki, { timeoutMs: 5000 }); out.loki.reachable = true; }
    catch (e) { out.loki.reachable = false; out.loki.error = String(e.message).slice(0, 300); }
  }
  if (config.grafana) {
    try { await httpGetJSON(config.grafana.url, "/api/health", config.grafana, { timeoutMs: 5000 }); out.grafana.reachable = true; }
    catch (e) { out.grafana.reachable = false; out.grafana.error = String(e.message).slice(0, 300); }
  }
  return argText(out);
}

async function tool_prom_query(args) {
  const time = args.time !== undefined ? parseTime(args.time) : undefined;
  return argText(await promQueryInstant(args.query, time));
}
async function tool_prom_range(args) {
  const start = parseTime(args.start);
  const end = parseTime(args.end);
  if (end <= start) throw new Error("end must be after start");
  let step = args.step;
  if (typeof step === "string" && /^\d+(?:\.\d+)?$/.test(step)) step = Number(step);
  if (typeof step === "string") step = parseDurationToSeconds(step);
  if (typeof step !== "number" || step <= 0) throw new Error("invalid step");
  const points = (end - start) / step;
  if (points > 11_000) throw new Error(`step too small — would return ${Math.ceil(points)} points; prometheus max is 11000`);
  return argText(await promQueryRange(args.query, start, end, step));
}
async function tool_prom_series(args) {
  const q = new URLSearchParams();
  for (const m of args.match) q.append("match[]", m);
  if (args.start !== undefined) q.set("start", String(parseTime(args.start)));
  if (args.end !== undefined) q.set("end", String(parseTime(args.end)));
  return argText(await httpGetJSON(config.prometheus?.url, `/api/v1/series?${q}`, config.prometheus));
}
async function tool_prom_labels() {
  return argText(await httpGetJSON(config.prometheus?.url, "/api/v1/labels", config.prometheus));
}
async function tool_prom_label_values(args) {
  const label = encodeURIComponent(args.label);
  return argText(await httpGetJSON(config.prometheus?.url, `/api/v1/label/${label}/values`, config.prometheus));
}
async function tool_prom_targets(args) {
  const q = args.state && args.state !== "any" ? `?state=${encodeURIComponent(args.state)}` : "";
  return argText(await httpGetJSON(config.prometheus?.url, `/api/v1/targets${q}`, config.prometheus));
}
async function tool_prom_rules(args) {
  const q = args.type ? `?type=${encodeURIComponent(args.type)}` : "";
  return argText(await httpGetJSON(config.prometheus?.url, `/api/v1/rules${q}`, config.prometheus));
}
async function tool_prom_alerts_active() {
  return argText(await httpGetJSON(config.prometheus?.url, "/api/v1/alerts", config.prometheus));
}

async function tool_loki_query(args) {
  const time = args.time !== undefined ? parseTime(args.time) : undefined;
  return argText(await lokiQueryInstant(args.query, args.limit, time));
}
async function tool_loki_range(args) {
  const start = parseTime(args.start);
  const end = parseTime(args.end);
  if (end <= start) throw new Error("end must be after start");
  return argText(await lokiQueryRange(args.query, start, end, args.limit, args.direction));
}
async function tool_loki_tail_snapshot(args) {
  const windowSec = parseDurationToSeconds(args.window ?? "5m");
  const end = nowSeconds();
  const start = end - windowSec;
  return argText(await lokiQueryRange(args.query, start, end, args.limit ?? 200, "backward"));
}
async function tool_loki_labels(args) {
  const q = new URLSearchParams();
  if (args.start !== undefined) q.set("start", String(Math.floor(parseTime(args.start) * 1e9)));
  if (args.end !== undefined) q.set("end", String(Math.floor(parseTime(args.end) * 1e9)));
  const suffix = q.toString() ? `?${q}` : "";
  return argText(await httpGetJSON(config.loki?.url, `/loki/api/v1/labels${suffix}`, config.loki));
}
async function tool_loki_label_values(args) {
  const label = encodeURIComponent(args.label);
  const q = new URLSearchParams();
  if (args.start !== undefined) q.set("start", String(Math.floor(parseTime(args.start) * 1e9)));
  if (args.end !== undefined) q.set("end", String(Math.floor(parseTime(args.end) * 1e9)));
  const suffix = q.toString() ? `?${q}` : "";
  return argText(await httpGetJSON(config.loki?.url, `/loki/api/v1/label/${label}/values${suffix}`, config.loki));
}

async function tool_grafana_list_dashboards(args) {
  const q = new URLSearchParams();
  q.set("type", "dash-db");
  if (args.query) q.set("query", args.query);
  if (args.tag) q.set("tag", args.tag);
  if (args.limit) q.set("limit", String(args.limit));
  return argText(await httpGetJSON(config.grafana?.url, `/api/search?${q}`, config.grafana));
}
async function tool_grafana_get_dashboard(args) {
  const uid = encodeURIComponent(args.uid);
  return argText(await httpGetJSON(config.grafana?.url, `/api/dashboards/uid/${uid}`, config.grafana));
}
async function tool_grafana_list_alerts(args) {
  const resp = await httpGetJSON(config.grafana?.url, "/api/v1/provisioning/alert-rules", config.grafana);
  const all = Array.isArray(resp) ? resp : (resp?.alertRules ?? resp?.items ?? []);
  let rules = all;
  if (args.folder) rules = rules.filter((r) => r.folderUID === args.folder || r.folderTitle === args.folder);
  if (args.state) rules = rules.filter((r) => (r.state ?? r.currentState ?? "").toLowerCase() === args.state.toLowerCase());
  return argText({ count: rules.length, rules });
}
async function tool_grafana_alert_history(args) {
  const from = parseTime(args.start) * 1000;
  const to = parseTime(args.end) * 1000;
  const q = new URLSearchParams();
  q.set("from", String(from));
  q.set("to", String(to));
  if (args.ruleUid) q.set("ruleUID", args.ruleUid);
  q.set("limit", "1000");
  try {
    return argText(await httpGetJSON(config.grafana?.url, `/api/v1/rules/history?${q}`, config.grafana));
  } catch (e) {
    return argText({ note: "state-history endpoint unavailable on this Grafana version", error: String(e.message).slice(0, 300) });
  }
}

async function tool_slo_error_budget(args) {
  const target = sloValidate(args.target);
  const goodResp = await promQueryInstant(args.good_query);
  const totalResp = await promQueryInstant(args.total_query);
  const good = firstValue(goodResp);
  const total = firstValue(totalResp);
  if (total === null || total === 0) throw new Error("total_query returned zero or empty — no data");
  if (good === null) throw new Error("good_query returned empty");
  const errorRatio = Math.max(0, 1 - good / total);
  const burn = burnRateFromRatio(errorRatio, target);
  const remaining = budgetRemaining(errorRatio, target);
  const allowed = 1 - target;
  return argText({
    target, window: args.window ?? null,
    good_events: good, total_events: total,
    observed_success_ratio: good / total,
    observed_error_ratio: errorRatio,
    allowed_error_ratio: allowed,
    burn_rate: burn,
    error_budget_remaining_fraction: remaining,
    at_risk: burn >= 1.0,
    fast_burn_trigger: burn >= 14.4,
    interpretation:
      burn >= 14.4 ? "FAST BURN — paging severity. Monthly budget will be exhausted in <2 days at this rate."
      : burn >= 6 ? "SLOW BURN — ticket severity. Monthly budget exhausted in ~5 days at this rate."
      : burn >= 1 ? "Spending budget faster than allowed but not at paging severity."
      : "Within budget."
  });
}

async function tool_slo_burn_rate_alerts(args) {
  const target = sloValidate(args.target);
  const rules = burnRateAlertRules({
    sloName: args.slo_name,
    goodSelector: args.good_selector,
    totalSelector: args.total_selector,
    target,
  });
  const yaml = [
    `groups:`,
    `- name: slo-${args.slo_name}`,
    `  rules:`,
    ...rules.flatMap((r) => [
      `  - alert: ${r.alert}`,
      `    expr: |`,
      `      ${r.expr}`,
      `    for: ${r.for}`,
      `    labels:`,
      ...Object.entries(r.labels).map(([k, v]) => `      ${k}: "${v}"`),
      `    annotations:`,
      ...Object.entries(r.annotations).map(([k, v]) => `      ${k}: "${v}"`),
    ]),
  ].join("\n");
  return argText({ rules, yaml });
}

async function tool_slo_check_fast_burn(args) {
  const target = sloValidate(args.target);
  const ratioQuery = (win) =>
    `(1 - (sum(rate(${args.good_selector}[${win}])) / clamp_min(sum(rate(${args.total_selector}[${win}])), 1e-9)))`;
  const [r1h, r5m] = await Promise.all([
    promQueryInstant(ratioQuery("1h")),
    promQueryInstant(ratioQuery("5m")),
  ]);
  const errRatio1h = firstValue(r1h) ?? 0;
  const errRatio5m = firstValue(r5m) ?? 0;
  const burn1h = burnRateFromRatio(errRatio1h, target);
  const burn5m = burnRateFromRatio(errRatio5m, target);
  const fastBurn = burn1h >= 14.4 && burn5m >= 14.4;
  return argText({
    target,
    burn_1h: burn1h,
    burn_5m: burn5m,
    fast_burn_active: fastBurn,
    threshold: 14.4,
  });
}

async function tool_correlate_alerts(args) {
  const active = await httpGetJSON(config.prometheus?.url, "/api/v1/alerts", config.prometheus);
  const alerts = active?.data?.alerts ?? [];
  // Group by label sets
  const groupsByService = new Map();
  const groupsByCluster = new Map();
  const groupsByInstance = new Map();
  for (const a of alerts) {
    const lbl = a.labels ?? {};
    const svc = lbl.service ?? lbl.job ?? null;
    const cl = lbl.cluster ?? lbl.environment ?? null;
    const inst = lbl.instance ?? lbl.pod ?? null;
    if (svc) {
      if (!groupsByService.has(svc)) groupsByService.set(svc, []);
      groupsByService.get(svc).push(a);
    }
    if (cl) {
      if (!groupsByCluster.has(cl)) groupsByCluster.set(cl, []);
      groupsByCluster.get(cl).push(a);
    }
    if (inst) {
      if (!groupsByInstance.has(inst)) groupsByInstance.set(inst, []);
      groupsByInstance.get(inst).push(a);
    }
  }
  const multi = (m) => Array.from(m.entries()).filter(([, v]) => v.length >= 2).map(([k, v]) => ({ key: k, count: v.length, alerts: v.map((a) => a.labels?.alertname).filter(Boolean) }));
  return argText({
    total_active: alerts.length,
    correlated_by_service: multi(groupsByService),
    correlated_by_cluster: multi(groupsByCluster),
    correlated_by_instance: multi(groupsByInstance),
    interpretation: "Groups of >=2 alerts sharing a label. A service-level cluster usually indicates a single failing component; an instance-level cluster means a single node is sick; a cluster-level cluster indicates a whole-env / infra event.",
  });
}

async function tool_golden_signals(args) {
  if (args.kind === "red") {
    if (!args.service) throw new Error("kind=red requires 'service'");
    const qs = redQueries(args.service);
    const entries = await Promise.all(
      Object.entries(qs).map(async ([k, q]) => {
        try {
          const resp = await promQueryInstant(q);
          return [k, firstValue(resp)];
        } catch (e) {
          return [k, { error: String(e.message).slice(0, 200) }];
        }
      })
    );
    return argText({ kind: "red", service: args.service, values: Object.fromEntries(entries), queries: qs });
  }
  if (args.kind === "use") {
    if (!args.host) throw new Error("kind=use requires 'host'");
    const qs = useQueries(args.host);
    const entries = await Promise.all(
      Object.entries(qs).map(async ([k, q]) => {
        try {
          const resp = await promQueryInstant(q);
          return [k, firstValue(resp)];
        } catch (e) {
          return [k, { error: String(e.message).slice(0, 200) }];
        }
      })
    );
    return argText({ kind: "use", host: args.host, values: Object.fromEntries(entries), queries: qs });
  }
  throw new Error(`unknown kind: ${args.kind}`);
}

async function tool_red_snapshot(args) { return tool_golden_signals({ kind: "red", service: args.service }); }
async function tool_use_snapshot(args) { return tool_golden_signals({ kind: "use", host: args.host }); }

async function tool_p50_p95_p99(args) {
  const win = args.window ?? "5m";
  const filter = args.label_filter ? `{${args.label_filter}}` : "";
  const base = (q) => `histogram_quantile(${q}, sum by (le) (rate(${args.bucket_metric}${filter}[${win}])))`;
  const [r50, r95, r99] = await Promise.all([
    promQueryInstant(base("0.50")),
    promQueryInstant(base("0.95")),
    promQueryInstant(base("0.99")),
  ]);
  return argText({
    metric: args.bucket_metric, window: win, label_filter: args.label_filter ?? null,
    p50: firstValue(r50), p95: firstValue(r95), p99: firstValue(r99),
  });
}

async function tool_top_k_offenders(args) {
  const win = args.window ?? "5m";
  const k = args.k ?? 10;
  const group = args.group_by?.trim() ? ` by (${args.group_by.trim()})` : "";
  let expr;
  switch (args.aggregator) {
    case "rate_avg": expr = `topk(${k}, avg${group} (rate(${args.metric}[${win}])))`; break;
    case "sum":     expr = `topk(${k}, sum${group} (${args.metric}))`; break;
    case "avg":     expr = `topk(${k}, avg${group} (${args.metric}))`; break;
    case "max":     expr = `topk(${k}, max${group} (${args.metric}))`; break;
    case "rate_sum":
    default:        expr = `topk(${k}, sum${group} (rate(${args.metric}[${win}])))`;
  }
  const resp = await promQueryInstant(expr);
  return argText({ query: expr, response: resp });
}

async function tool_log_spike_analyzer(args) {
  const windowSec = parseDurationToSeconds(args.window ?? "5m");
  const t = args.t !== undefined ? parseTime(args.t) : nowSeconds();
  const a_end = t;
  const a_start = t - windowSec;
  const b_end = a_start;
  const b_start = a_start - windowSec;
  // Count lines per group_label via LogQL: `count_over_time(... [w])`
  const labelExpr = args.group_label;
  const pipelineA = `${args.selector} | ${labelExpr} != ""`;
  const exprA = `sum by (${labelExpr}) (count_over_time(${pipelineA} [${args.window ?? "5m"}]))`;
  // For range-based comparison we use instant queries at the two endpoints.
  const qBefore = `sum by (${labelExpr}) (count_over_time(${pipelineA} [${args.window ?? "5m"}] offset ${args.window ?? "5m"}))`;
  const [now, before] = await Promise.all([
    lokiQueryInstant(exprA, 500, a_end),
    lokiQueryInstant(qBefore, 500, a_end),
  ]);
  const buildMap = (resp) => {
    const out = new Map();
    const res = resp?.data?.result ?? [];
    for (const r of res) {
      const v = Number(r.value?.[1] ?? r.values?.[r.values?.length - 1]?.[1] ?? 0);
      const key = r.metric?.[labelExpr] ?? JSON.stringify(r.metric);
      out.set(key, v);
    }
    return out;
  };
  const n = buildMap(now), p = buildMap(before);
  const keys = new Set([...n.keys(), ...p.keys()]);
  const deltas = [];
  for (const k of keys) {
    const cur = n.get(k) ?? 0;
    const prev = p.get(k) ?? 0;
    const growth = prev === 0 ? (cur > 0 ? Infinity : 0) : cur / prev;
    deltas.push({ label: k, current: cur, previous: prev, growth_multiplier: growth });
  }
  deltas.sort((x, y) => (y.growth_multiplier === Infinity ? Infinity : y.growth_multiplier) - (x.growth_multiplier === Infinity ? Infinity : x.growth_multiplier));
  return argText({
    t, window: args.window ?? "5m",
    analysis_window: { start: a_start, end: a_end },
    baseline_window: { start: b_start, end: b_end },
    top_growth: deltas.slice(0, 15),
  });
}

// ----- Dispatcher -----

const HANDLERS = {
  obs_configure: tool_obs_configure,
  obs_status: tool_obs_status,
  prom_query: tool_prom_query,
  prom_range: tool_prom_range,
  prom_series: tool_prom_series,
  prom_labels: tool_prom_labels,
  prom_label_values: tool_prom_label_values,
  prom_targets: tool_prom_targets,
  prom_rules: tool_prom_rules,
  prom_alerts_active: tool_prom_alerts_active,
  loki_query: tool_loki_query,
  loki_range: tool_loki_range,
  loki_tail_snapshot: tool_loki_tail_snapshot,
  loki_labels: tool_loki_labels,
  loki_label_values: tool_loki_label_values,
  grafana_list_dashboards: tool_grafana_list_dashboards,
  grafana_get_dashboard: tool_grafana_get_dashboard,
  grafana_list_alerts: tool_grafana_list_alerts,
  grafana_alert_history: tool_grafana_alert_history,
  slo_error_budget: tool_slo_error_budget,
  slo_burn_rate_alerts: tool_slo_burn_rate_alerts,
  slo_check_fast_burn: tool_slo_check_fast_burn,
  correlate_alerts: tool_correlate_alerts,
  golden_signals: tool_golden_signals,
  red_snapshot: tool_red_snapshot,
  use_snapshot: tool_use_snapshot,
  p50_p95_p99: tool_p50_p95_p99,
  top_k_offenders: tool_top_k_offenders,
  log_spike_analyzer: tool_log_spike_analyzer,
};

// ----- Server -----

const server = new Server(
  { name: "sre-observability-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (request) => {
  const name = request.params?.name;
  const args = request.params?.arguments ?? {};
  const handler = HANDLERS[name];
  if (!handler) return errText(`unknown tool: ${name}`);
  try {
    return await handler(args);
  } catch (e) {
    const msg = (e && e.message) ? String(e.message) : String(e);
    // Strip any value that looks like a credential
    const safe = msg.replace(/Bearer [^\s]+/g, "Bearer ***").replace(/Basic [^\s]+/g, "Basic ***");
    return errText(safe.slice(0, 1500));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
