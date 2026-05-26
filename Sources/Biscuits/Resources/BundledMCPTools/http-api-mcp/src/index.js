#!/usr/bin/env node
// http-api-mcp -- universal HTTP / REST / GraphQL client.
// Agent's Postman: arbitrary requests, saved-request library, replay,
// contract assertions, rate-limit profiling, OAuth2 client-credentials helper.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { randomUUID, createHash } from "node:crypto";

// ---------- configuration ----------

function expandPath(p) {
  if (!p) return p;
  if (p.startsWith("~")) return path.join(os.homedir(), p.slice(1));
  return p;
}
const LIBRARY_DIR = expandPath(process.env.HTTP_API_LIBRARY_PATH || "~/Library/Application Support/http-api-mcp");
const LIBRARY_FILE = path.join(LIBRARY_DIR, "library.json");
const TOKEN_FILE = path.join(LIBRARY_DIR, "oauth_tokens.json");
const ALLOW_PRIVATE = process.env.HTTP_API_ALLOW_PRIVATE === "1";

const MAX_REQ_BODY = 10 * 1024 * 1024;
const MAX_RES_BODY = 25 * 1024 * 1024;
const DEFAULT_TIMEOUT_MS = 30000;
const MAX_TIMEOUT_MS = 5 * 60 * 1000;
const MAX_REDIRECTS = 5;
const REDACT_HEADER_NAMES = new Set([
  "authorization", "cookie", "set-cookie", "x-api-key", "x-auth-token",
  "x-access-token", "x-csrf-token", "proxy-authorization",
]);

const SENSITIVE_BODY_KEYS = /(password|secret|token|api[_-]?key|client[_-]?secret|access[_-]?key|private[_-]?key)/i;

// ---------- helpers ----------

function ensureDir() {
  fs.mkdirSync(LIBRARY_DIR, { recursive: true, mode: 0o700 });
}

function loadJSON(file, fallback) {
  try { return JSON.parse(fs.readFileSync(file, "utf8")); }
  catch { return fallback; }
}
function saveJSON(file, data) {
  ensureDir();
  const tmp = file + ".tmp";
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2), { mode: 0o600 });
  fs.renameSync(tmp, file);
}

function redactHeaders(headers, redact = true) {
  if (!headers) return {};
  if (!redact) return { ...headers };
  const out = {};
  for (const [k, v] of Object.entries(headers)) {
    out[k] = REDACT_HEADER_NAMES.has(k.toLowerCase()) ? "[REDACTED]" : v;
  }
  return out;
}
function redactBody(body, redact = true) {
  if (!redact || !body) return body;
  if (typeof body === "string") {
    try {
      const obj = JSON.parse(body);
      return JSON.stringify(redactObject(obj));
    } catch { return body; }
  }
  if (typeof body === "object") return redactObject(body);
  return body;
}
function redactObject(obj) {
  if (!obj || typeof obj !== "object") return obj;
  if (Array.isArray(obj)) return obj.map(redactObject);
  const out = {};
  for (const [k, v] of Object.entries(obj)) {
    if (SENSITIVE_BODY_KEYS.test(k)) out[k] = "[REDACTED]";
    else if (v && typeof v === "object") out[k] = redactObject(v);
    else out[k] = v;
  }
  return out;
}

// SSRF guard. Resolves DNS via Node's `dns.lookup`, then checks address class.
import dns from "node:dns/promises";
function isPrivateIPv4(ip) {
  const parts = ip.split(".").map(Number);
  if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) return true;
  const [a, b] = parts;
  return a === 0 || a === 10 || a === 127
      || (a === 169 && b === 254)
      || (a === 172 && b >= 16 && b <= 31)
      || (a === 192 && b === 168)
      || a >= 224;
}
function isPrivateIPv6(ip) {
  const lower = ip.toLowerCase();
  if (lower === "::1" || lower === "::") return true;
  if (lower.startsWith("fc") || lower.startsWith("fd")) return true; // ULA
  if (lower.startsWith("fe8") || lower.startsWith("fe9") || lower.startsWith("fea") || lower.startsWith("feb")) return true;
  if (lower.startsWith("ff")) return true; // multicast
  return false;
}
async function ssrfGuard(urlStr) {
  if (ALLOW_PRIVATE) return;
  let u;
  try { u = new URL(urlStr); } catch { throw new Error(`invalid URL: ${urlStr}`); }
  if (!/^https?:$/.test(u.protocol)) throw new Error(`only http(s) allowed; got ${u.protocol}`);
  let addrs;
  try { addrs = await dns.lookup(u.hostname, { all: true, verbatim: true }); }
  catch { throw new Error(`DNS lookup failed for ${u.hostname}`); }
  for (const a of addrs) {
    if (a.family === 4 && isPrivateIPv4(a.address)) throw new Error(`SSRF guard: ${u.hostname} resolves to private IPv4 ${a.address}`);
    if (a.family === 6 && isPrivateIPv6(a.address)) throw new Error(`SSRF guard: ${u.hostname} resolves to private IPv6 ${a.address}`);
  }
}

function buildURL(urlStr, query) {
  const u = new URL(urlStr);
  if (query && typeof query === "object") {
    for (const [k, v] of Object.entries(query)) {
      if (v == null) continue;
      if (Array.isArray(v)) v.forEach((vv) => u.searchParams.append(k, String(vv)));
      else u.searchParams.append(k, String(v));
    }
  }
  return u.toString();
}

function applyVariables(template, vars) {
  if (typeof template !== "string" || !vars) return template;
  return template.replace(/\{\{(\w+)\}\}/g, (_, k) => (vars[k] != null ? String(vars[k]) : `{{${k}}}`));
}
function deepApplyVariables(value, vars) {
  if (typeof value === "string") return applyVariables(value, vars);
  if (Array.isArray(value)) return value.map((v) => deepApplyVariables(v, vars));
  if (value && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) out[applyVariables(k, vars)] = deepApplyVariables(v, vars);
    return out;
  }
  return value;
}

async function performRequest(spec) {
  const method = String(spec.method || "GET").toUpperCase();
  const validMethods = new Set(["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]);
  if (!validMethods.has(method)) throw new Error(`invalid method: ${method}`);
  const finalURL = buildURL(spec.url, spec.query);
  await ssrfGuard(finalURL);
  const timeoutMs = Math.max(1000, Math.min(MAX_TIMEOUT_MS, Number(spec.timeout_ms || DEFAULT_TIMEOUT_MS)));

  let bodyToSend = undefined;
  const headers = { ...(spec.headers || {}) };
  if (spec.body != null && method !== "GET" && method !== "HEAD") {
    if (spec.json) {
      bodyToSend = JSON.stringify(spec.body);
      if (!Object.keys(headers).some((h) => h.toLowerCase() === "content-type")) {
        headers["content-type"] = "application/json";
      }
    } else if (typeof spec.body === "string") {
      bodyToSend = spec.body;
    } else {
      bodyToSend = JSON.stringify(spec.body);
      if (!Object.keys(headers).some((h) => h.toLowerCase() === "content-type")) headers["content-type"] = "application/json";
    }
    if (Buffer.byteLength(bodyToSend, "utf8") > MAX_REQ_BODY) throw new Error("request body exceeds 10 MB cap");
  }

  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  const start = Date.now();

  try {
    let res;
    let url = finalURL;
    let redirects = 0;
    while (true) {
      res = await fetch(url, {
        method,
        headers,
        body: bodyToSend,
        redirect: "manual",
        signal: ctrl.signal,
      });
      const loc = res.headers.get("location");
      if (res.status >= 300 && res.status < 400 && loc && spec.follow_redirects !== false) {
        if (++redirects > MAX_REDIRECTS) throw new Error(`exceeded max redirects (${MAX_REDIRECTS})`);
        url = new URL(loc, url).toString();
        await ssrfGuard(url);
        continue;
      }
      break;
    }
    const duration_ms = Date.now() - start;
    const reader = res.body?.getReader();
    let chunks = [];
    let total = 0;
    if (reader) {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        total += value.byteLength;
        if (total > MAX_RES_BODY) throw new Error("response body exceeds 25 MB cap");
        chunks.push(value);
      }
    }
    const buf = Buffer.concat(chunks.map((c) => Buffer.from(c)));
    const contentType = res.headers.get("content-type") || "";
    let bodyParsed = null;
    let bodyText = null;
    const isText = /^(text\/|application\/(json|xml|graphql|x-www-form-urlencoded|javascript))/i.test(contentType);
    if (isText) {
      bodyText = buf.toString("utf8");
      if (/json/i.test(contentType)) {
        try { bodyParsed = JSON.parse(bodyText); } catch { /* leave as text */ }
      }
    }
    const responseHeaders = {};
    res.headers.forEach((v, k) => { responseHeaders[k] = v; });
    return {
      url: res.url || url,
      status: res.status,
      status_text: res.statusText,
      duration_ms,
      ok: res.ok,
      headers: responseHeaders,
      content_type: contentType,
      body_size_bytes: total,
      body: bodyParsed != null ? bodyParsed : bodyText != null ? bodyText : `[${total} bytes binary]`,
    };
  } finally {
    clearTimeout(timer);
  }
}

// ---------- library ----------

function loadLibrary() { return loadJSON(LIBRARY_FILE, { requests: {} }); }
function saveLibrary(lib) { saveJSON(LIBRARY_FILE, lib); }

function http_save_request(args) {
  if (!args?.name) throw new Error("name is required");
  if (!args?.url) throw new Error("url is required");
  const lib = loadLibrary();
  const id = lib.requests[args.name]?.id || randomUUID();
  lib.requests[args.name] = {
    id,
    name: args.name,
    description: args.description || "",
    tags: Array.isArray(args.tags) ? args.tags : [],
    method: String(args.method || "GET").toUpperCase(),
    url: args.url,
    headers: args.headers || {},
    query: args.query || {},
    body: args.body ?? null,
    json: args.json !== false,
    timeout_ms: args.timeout_ms,
    variables: args.variables || {},
    saved_at: new Date().toISOString(),
  };
  saveLibrary(lib);
  return { saved: args.name, total_requests: Object.keys(lib.requests).length };
}

function http_list_requests(args) {
  const lib = loadLibrary();
  const tagFilter = args?.tag;
  const out = [];
  for (const r of Object.values(lib.requests)) {
    if (tagFilter && !(r.tags || []).includes(tagFilter)) continue;
    out.push({
      name: r.name, description: r.description, tags: r.tags,
      method: r.method, url: r.url,
      headers: redactHeaders(r.headers, true),
      saved_at: r.saved_at,
    });
  }
  out.sort((a, b) => a.name.localeCompare(b.name));
  return { count: out.length, requests: out };
}

async function http_replay(args) {
  if (!args?.name) throw new Error("name is required");
  const lib = loadLibrary();
  const saved = lib.requests[args.name];
  if (!saved) throw new Error(`no saved request named '${args.name}'`);
  const vars = { ...(saved.variables || {}), ...(args.variables || {}) };
  const spec = {
    method: saved.method,
    url: applyVariables(saved.url, vars),
    headers: deepApplyVariables(saved.headers, vars),
    query: { ...deepApplyVariables(saved.query || {}, vars), ...(args.query_overrides || {}) },
    body: saved.body != null ? deepApplyVariables(saved.body, vars) : args.body ?? null,
    json: saved.json,
    timeout_ms: args.timeout_ms || saved.timeout_ms,
    follow_redirects: args.follow_redirects,
  };
  const res = await performRequest(spec);
  return {
    request: { name: saved.name, method: spec.method, url: res.url, headers: redactHeaders(spec.headers, args.redact !== false) },
    response: res,
  };
}

// ---------- assertions ----------

function getJSONPath(obj, path) {
  if (!path) return obj;
  const parts = path.replace(/^\$\.?/, "").split(/\.(?![^[]*\])/).flatMap((s) => s.split(/(?=\[)/));
  let cur = obj;
  for (const p of parts) {
    if (cur == null) return undefined;
    const m = p.match(/^\[(\d+)\]$/);
    if (m) cur = cur[Number(m[1])];
    else cur = cur[p];
  }
  return cur;
}

async function http_test_endpoint(args) {
  const spec = args?.request || {};
  const assertions = args?.assertions || [];
  const repeat = Math.max(1, Math.min(20, Number(args?.repeat || 1)));
  const results = [];
  for (let i = 0; i < repeat; i++) {
    const t0 = Date.now();
    let res, err;
    try { res = await performRequest(spec); } catch (e) { err = e; }
    const checks = [];
    if (err) {
      checks.push({ name: "request_succeeded", passed: false, detail: err.message });
    } else {
      for (const a of assertions) {
        if (a.type === "status_eq") checks.push({ name: `status==${a.value}`, passed: res.status === Number(a.value), actual: res.status });
        else if (a.type === "status_lt") checks.push({ name: `status<${a.value}`, passed: res.status < Number(a.value), actual: res.status });
        else if (a.type === "duration_lt_ms") checks.push({ name: `duration<${a.value}ms`, passed: res.duration_ms < Number(a.value), actual: res.duration_ms });
        else if (a.type === "json_path_equals") {
          const v = getJSONPath(res.body, a.path);
          checks.push({ name: `${a.path}==${JSON.stringify(a.value)}`, passed: v === a.value, actual: v });
        } else if (a.type === "json_path_contains") {
          const v = getJSONPath(res.body, a.path);
          const s = typeof v === "string" ? v : JSON.stringify(v);
          checks.push({ name: `${a.path} contains ${a.value}`, passed: s != null && s.includes(String(a.value)), actual: v });
        } else if (a.type === "json_path_exists") {
          const v = getJSONPath(res.body, a.path);
          checks.push({ name: `${a.path} exists`, passed: v !== undefined, actual: v });
        } else if (a.type === "header_eq") {
          const v = res.headers[String(a.name).toLowerCase()];
          checks.push({ name: `header ${a.name}==${a.value}`, passed: v === a.value, actual: v });
        } else if (a.type === "body_contains") {
          const s = typeof res.body === "string" ? res.body : JSON.stringify(res.body);
          checks.push({ name: `body contains ${a.value}`, passed: s.includes(String(a.value)) });
        } else {
          checks.push({ name: `unknown ${a.type}`, passed: false });
        }
      }
    }
    results.push({ iteration: i + 1, total_ms: Date.now() - t0, error: err?.message, status: res?.status, checks });
  }
  const totalChecks = results.flatMap((r) => r.checks).length;
  const passed = results.flatMap((r) => r.checks).filter((c) => c.passed).length;
  return { iterations: repeat, total_checks: totalChecks, passed, failed: totalChecks - passed, pass_rate: totalChecks ? +(passed / totalChecks).toFixed(3) : 1, results };
}

// ---------- rate limit profiler ----------

async function http_rate_limit_test(args) {
  const spec = args?.request;
  if (!spec?.url) throw new Error("request.url is required");
  const startRPS = Math.max(0.5, Math.min(50, Number(args?.start_rps || 1)));
  const maxRPS = Math.max(startRPS, Math.min(200, Number(args?.max_rps || 25)));
  const durationSec = Math.max(5, Math.min(120, Number(args?.duration_seconds || 30)));
  const stopOn429 = args?.stop_on_429 !== false;
  const tally = [];
  const tStart = Date.now();
  let stop = false;
  let firstThrottleMs = null;
  while ((Date.now() - tStart) < durationSec * 1000 && !stop) {
    const elapsed = (Date.now() - tStart) / 1000 / durationSec;
    const rps = startRPS + (maxRPS - startRPS) * elapsed;
    const interval = 1000 / rps;
    const t0 = Date.now();
    let status = null, errMsg = null;
    try {
      const res = await performRequest({ ...spec, timeout_ms: 8000 });
      status = res.status;
    } catch (e) { errMsg = e.message; }
    tally.push({ at_ms: t0 - tStart, rps_target: +rps.toFixed(2), status, error: errMsg });
    if (status === 429 || status === 503) {
      if (firstThrottleMs == null) firstThrottleMs = t0 - tStart;
      if (stopOn429) stop = true;
    }
    const wait = interval - (Date.now() - t0);
    if (wait > 0) await new Promise((r) => setTimeout(r, wait));
  }
  const counts = tally.reduce((acc, r) => {
    const key = r.error ? "error" : `s${r.status}`;
    acc[key] = (acc[key] || 0) + 1;
    return acc;
  }, {});
  return {
    duration_actual_ms: Date.now() - tStart,
    requests_sent: tally.length,
    first_throttle_at_ms: firstThrottleMs,
    status_counts: counts,
    samples: tally,
  };
}

// ---------- OAuth2 client-credentials ----------

function loadTokens() { return loadJSON(TOKEN_FILE, {}); }
function saveTokens(t) { saveJSON(TOKEN_FILE, t); }

async function http_oauth2_token(args) {
  const tokenURL = args?.token_url;
  const clientID = args?.client_id;
  const clientSecret = args?.client_secret;
  const scope = args?.scope || "";
  const audience = args?.audience || "";
  if (!tokenURL || !clientID || !clientSecret) throw new Error("token_url, client_id, client_secret required");
  const cacheKey = createHash("sha256").update(`${tokenURL}|${clientID}|${scope}|${audience}`).digest("hex");
  if (args.no_cache !== true) {
    const cache = loadTokens();
    const hit = cache[cacheKey];
    if (hit && hit.expires_at_ms > Date.now() + 30000) {
      return { ...hit, cached: true };
    }
  }
  await ssrfGuard(tokenURL);
  const params = new URLSearchParams();
  params.set("grant_type", "client_credentials");
  params.set("client_id", clientID);
  params.set("client_secret", clientSecret);
  if (scope) params.set("scope", scope);
  if (audience) params.set("audience", audience);
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), 20000);
  try {
    const res = await fetch(tokenURL, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded", "Accept": "application/json" },
      body: params.toString(),
      signal: ctrl.signal,
    });
    if (!res.ok) {
      const t = await res.text().catch(() => "");
      throw new Error(`OAuth2 token endpoint returned ${res.status} :: ${t.slice(0, 400)}`);
    }
    const data = await res.json();
    const expiresIn = Number(data.expires_in || 3600);
    const out = {
      access_token: data.access_token,
      token_type: data.token_type || "Bearer",
      expires_in: expiresIn,
      expires_at_ms: Date.now() + expiresIn * 1000,
      scope: data.scope || scope,
      cached: false,
    };
    const cache = loadTokens();
    cache[cacheKey] = out;
    saveTokens(cache);
    return out;
  } finally {
    clearTimeout(timer);
  }
}

// ---------- GraphQL helper ----------

async function http_graphql(args) {
  if (!args?.url) throw new Error("url is required");
  if (!args?.query) throw new Error("query is required");
  const headers = { ...(args.headers || {}), "content-type": "application/json", "accept": "application/json" };
  if (args.bearer_token) headers["authorization"] = `Bearer ${args.bearer_token}`;
  const body = { query: args.query, variables: args.variables || {} };
  if (args.operation_name) body.operationName = args.operation_name;
  const res = await performRequest({
    method: "POST", url: args.url, headers, body, json: true,
    timeout_ms: args.timeout_ms,
  });
  return res;
}

async function http_request(args) {
  const res = await performRequest(args);
  return {
    request: {
      method: String(args.method || "GET").toUpperCase(),
      url: buildURL(args.url, args.query),
      headers: redactHeaders(args.headers, args.redact !== false),
    },
    response: res,
  };
}

// ---------- MCP wiring ----------

const server = new Server({ name: "http-api-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });

const TOOLS = [
  {
    name: "http_request",
    description: "Send an arbitrary HTTP request (GET/POST/PUT/PATCH/DELETE/HEAD/OPTIONS) and return the response. SSRF-guarded against private/loopback addresses by default.",
    inputSchema: {
      type: "object",
      properties: {
        method: { type: "string", enum: ["GET","POST","PUT","PATCH","DELETE","HEAD","OPTIONS"], default: "GET" },
        url: { type: "string", description: "Full URL including scheme" },
        headers: { type: "object", description: "Header name/value map" },
        query: { type: "object", description: "Query string parameters (values may be strings or arrays)" },
        body: { description: "Request body. If json=true (default) it's serialized as JSON." },
        json: { type: "boolean", default: true },
        timeout_ms: { type: "number", default: 30000 },
        follow_redirects: { type: "boolean", default: true },
        redact: { type: "boolean", default: true, description: "Redact sensitive headers in echoed request" },
      },
      required: ["url"],
    },
  },
  {
    name: "http_graphql",
    description: "Send a GraphQL query/mutation to a GraphQL endpoint with optional variables and bearer token.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string" },
        query: { type: "string", description: "GraphQL query/mutation document" },
        variables: { type: "object" },
        operation_name: { type: "string" },
        bearer_token: { type: "string", description: "If set, sent as Authorization: Bearer ..." },
        headers: { type: "object" },
        timeout_ms: { type: "number" },
      },
      required: ["url", "query"],
    },
  },
  {
    name: "http_save_request",
    description: "Save an HTTP request to the named library for later replay. Supports {{variable}} substitution in URL/headers/body.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string", description: "Unique name (overwrites if exists)" },
        description: { type: "string" },
        tags: { type: "array", items: { type: "string" } },
        method: { type: "string", default: "GET" },
        url: { type: "string" },
        headers: { type: "object" },
        query: { type: "object" },
        body: {},
        json: { type: "boolean", default: true },
        timeout_ms: { type: "number" },
        variables: { type: "object", description: "Default variable values for {{name}} substitution" },
      },
      required: ["name", "url"],
    },
  },
  {
    name: "http_list_requests",
    description: "List all saved requests, optionally filtered by tag. Sensitive headers are redacted.",
    inputSchema: { type: "object", properties: { tag: { type: "string" } } },
  },
  {
    name: "http_replay",
    description: "Replay a saved request, optionally overriding variables, query params, body, or timeout.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string" },
        variables: { type: "object", description: "Override variable values for {{name}} substitution" },
        query_overrides: { type: "object" },
        body: { description: "Override request body" },
        timeout_ms: { type: "number" },
        follow_redirects: { type: "boolean" },
        redact: { type: "boolean", default: true },
      },
      required: ["name"],
    },
  },
  {
    name: "http_test_endpoint",
    description: "Send an HTTP request and assert against the response. Assertions: status_eq, status_lt, duration_lt_ms, json_path_equals, json_path_contains, json_path_exists, header_eq, body_contains.",
    inputSchema: {
      type: "object",
      properties: {
        request: { type: "object", description: "Same shape as http_request args" },
        assertions: {
          type: "array",
          items: {
            type: "object",
            properties: {
              type: { type: "string", enum: ["status_eq","status_lt","duration_lt_ms","json_path_equals","json_path_contains","json_path_exists","header_eq","body_contains"] },
              value: { description: "Expected value" },
              path: { type: "string", description: "JSONPath for json_path_* (e.g. 'data.users[0].id')" },
              name: { type: "string", description: "Header name for header_eq" },
            },
            required: ["type"],
          },
        },
        repeat: { type: "number", default: 1, description: "Run N times (max 20) — useful for flake-checking" },
      },
      required: ["request"],
    },
  },
  {
    name: "http_rate_limit_test",
    description: "Send requests at increasing RPS to find the API's rate limit. Stops on first 429/503 by default.",
    inputSchema: {
      type: "object",
      properties: {
        request: { type: "object", description: "Request to send repeatedly" },
        start_rps: { type: "number", default: 1 },
        max_rps: { type: "number", default: 25 },
        duration_seconds: { type: "number", default: 30 },
        stop_on_429: { type: "boolean", default: true },
      },
      required: ["request"],
    },
  },
  {
    name: "http_oauth2_token",
    description: "Run OAuth2 client-credentials grant and return an access token. Tokens are cached locally until expiry minus 30s.",
    inputSchema: {
      type: "object",
      properties: {
        token_url: { type: "string" },
        client_id: { type: "string" },
        client_secret: { type: "string" },
        scope: { type: "string" },
        audience: { type: "string", description: "Auth0-style audience claim" },
        no_cache: { type: "boolean", default: false },
      },
      required: ["token_url", "client_id", "client_secret"],
    },
  },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    let result;
    switch (name) {
      case "http_request": result = await http_request(args); break;
      case "http_graphql": result = await http_graphql(args); break;
      case "http_save_request": result = http_save_request(args); break;
      case "http_list_requests": result = http_list_requests(args); break;
      case "http_replay": result = await http_replay(args); break;
      case "http_test_endpoint": result = await http_test_endpoint(args); break;
      case "http_rate_limit_test": result = await http_rate_limit_test(args); break;
      case "http_oauth2_token": result = await http_oauth2_token(args); break;
      default: throw new Error(`unknown tool: ${name}`);
    }
    return { content: [{ type: "text", text: JSON.stringify(result, null, 2) }] };
  } catch (err) {
    return { content: [{ type: "text", text: `Error: ${err?.message || String(err)}` }], isError: true };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
