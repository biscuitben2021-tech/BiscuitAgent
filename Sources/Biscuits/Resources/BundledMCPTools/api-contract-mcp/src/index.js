#!/usr/bin/env node
// api-contract-mcp — OpenAPI-driven API testing, schema validation, mock server,
// contract diff, and replay harness. No external HTTP libs; Node built-in fetch + http.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import { readFile, writeFile, mkdir, readdir } from "node:fs/promises";
import { existsSync, realpathSync, statSync } from "node:fs";
import { createServer } from "node:http";
import { resolve as pathResolve, join as pathJoin } from "node:path";

const MAX_BODY = 2 * 1024 * 1024;         // 2 MB response cap
const DEFAULT_TIMEOUT_MS = 30_000;
const STORE_DIR_DEFAULT = pathJoin(process.env.HOME || "/tmp", ".biscuits-api-contract");

// ---------- helpers ----------

function ok(obj) {
  return { content: [{ type: "text", text: JSON.stringify(obj, null, 2) }] };
}
function err(message, extra = {}) {
  return {
    isError: true,
    content: [{ type: "text", text: JSON.stringify({ error: message, ...extra }, null, 2) }],
  };
}

function isSafeMethod(m) {
  return typeof m === "string" && /^(GET|HEAD|OPTIONS|POST|PUT|PATCH|DELETE)$/i.test(m);
}

// URL safety: reject non-http(s), reject credentials in URL, reject obvious SSRF targets.
function validateURL(raw) {
  let u;
  try { u = new URL(raw); } catch { throw new Error("invalid URL"); }
  if (!/^https?:$/.test(u.protocol)) throw new Error("only http/https URLs allowed");
  if (u.username || u.password) throw new Error("credentials in URL not allowed");
  const host = u.hostname.toLowerCase();
  const blocked = [
    "metadata.google.internal",
    "169.254.169.254",
    "metadata.azure.com",
  ];
  if (blocked.includes(host)) throw new Error("blocked metadata host");
  return u;
}

function safeStorePath(storeDir, name) {
  if (typeof name !== "string" || !/^[A-Za-z0-9._\-]{1,128}$/.test(name)) {
    throw new Error("invalid name (alphanumeric + . _ -, max 128 chars)");
  }
  const full = pathJoin(storeDir, name + ".json");
  const resolved = pathResolve(full);
  if (!resolved.startsWith(pathResolve(storeDir) + "/")) {
    throw new Error("path escape refused");
  }
  return resolved;
}

async function ensureStoreDir(dir) {
  if (!existsSync(dir)) await mkdir(dir, { recursive: true, mode: 0o700 });
}

// ---------- minimal JSON Schema validator (draft-07 subset) ----------
// Supports: type, properties, required, items, enum, pattern, minLength, maxLength,
// minimum, maximum, exclusiveMinimum, exclusiveMaximum, additionalProperties, $ref,
// oneOf/anyOf/allOf, const, nullable. No remote $ref resolution.

function validate(schema, value, root = schema, path = "$") {
  const errs = [];
  if (!schema || typeof schema !== "object") return errs;

  if (schema.$ref && typeof schema.$ref === "string") {
    const resolved = resolveRef(root, schema.$ref);
    if (!resolved) {
      errs.push({ path, msg: `unresolved $ref: ${schema.$ref}` });
      return errs;
    }
    return validate(resolved, value, root, path);
  }

  if (schema.nullable && value === null) return errs;
  if (schema.const !== undefined && !deepEq(schema.const, value)) {
    errs.push({ path, msg: `expected const ${JSON.stringify(schema.const)}` });
  }
  if (Array.isArray(schema.enum) && !schema.enum.some(v => deepEq(v, value))) {
    errs.push({ path, msg: `not in enum` });
  }

  if (schema.type) {
    const types = Array.isArray(schema.type) ? schema.type : [schema.type];
    if (!types.some(t => matchType(t, value))) {
      errs.push({ path, msg: `expected type ${types.join("|")}, got ${actualType(value)}` });
      return errs;
    }
  }

  if (typeof value === "string") {
    if (schema.minLength != null && value.length < schema.minLength) errs.push({ path, msg: `minLength ${schema.minLength}` });
    if (schema.maxLength != null && value.length > schema.maxLength) errs.push({ path, msg: `maxLength ${schema.maxLength}` });
    if (schema.pattern != null) {
      try { if (!new RegExp(schema.pattern).test(value)) errs.push({ path, msg: `pattern mismatch` }); }
      catch { errs.push({ path, msg: `invalid pattern in schema` }); }
    }
    if (schema.format === "date-time" && isNaN(Date.parse(value))) errs.push({ path, msg: `invalid date-time` });
    if (schema.format === "email" && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value)) errs.push({ path, msg: `invalid email` });
    if (schema.format === "uuid" && !/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/.test(value)) errs.push({ path, msg: `invalid uuid` });
  }
  if (typeof value === "number") {
    if (schema.minimum != null && value < schema.minimum) errs.push({ path, msg: `minimum ${schema.minimum}` });
    if (schema.maximum != null && value > schema.maximum) errs.push({ path, msg: `maximum ${schema.maximum}` });
    if (schema.exclusiveMinimum != null && !(value > schema.exclusiveMinimum)) errs.push({ path, msg: `exclusiveMinimum ${schema.exclusiveMinimum}` });
    if (schema.exclusiveMaximum != null && !(value < schema.exclusiveMaximum)) errs.push({ path, msg: `exclusiveMaximum ${schema.exclusiveMaximum}` });
  }
  if (Array.isArray(value) && schema.items) {
    if (schema.minItems != null && value.length < schema.minItems) errs.push({ path, msg: `minItems ${schema.minItems}` });
    if (schema.maxItems != null && value.length > schema.maxItems) errs.push({ path, msg: `maxItems ${schema.maxItems}` });
    for (let i = 0; i < value.length; i++) {
      errs.push(...validate(schema.items, value[i], root, `${path}[${i}]`));
    }
  }
  if (value && typeof value === "object" && !Array.isArray(value)) {
    if (Array.isArray(schema.required)) {
      for (const k of schema.required) {
        if (!(k in value)) errs.push({ path: `${path}.${k}`, msg: `required` });
      }
    }
    if (schema.properties) {
      for (const [k, sub] of Object.entries(schema.properties)) {
        if (k in value) errs.push(...validate(sub, value[k], root, `${path}.${k}`));
      }
    }
    if (schema.additionalProperties === false && schema.properties) {
      const allowed = new Set(Object.keys(schema.properties));
      for (const k of Object.keys(value)) {
        if (!allowed.has(k)) errs.push({ path: `${path}.${k}`, msg: `additional property not allowed` });
      }
    }
  }

  if (Array.isArray(schema.oneOf)) {
    const matches = schema.oneOf.filter(s => validate(s, value, root, path).length === 0);
    if (matches.length !== 1) errs.push({ path, msg: `oneOf matched ${matches.length} schemas (expected 1)` });
  }
  if (Array.isArray(schema.anyOf)) {
    if (!schema.anyOf.some(s => validate(s, value, root, path).length === 0)) {
      errs.push({ path, msg: `anyOf matched no schema` });
    }
  }
  if (Array.isArray(schema.allOf)) {
    for (const s of schema.allOf) errs.push(...validate(s, value, root, path));
  }

  return errs;
}
function matchType(t, v) {
  switch (t) {
    case "string": return typeof v === "string";
    case "number": return typeof v === "number";
    case "integer": return typeof v === "number" && Number.isInteger(v);
    case "boolean": return typeof v === "boolean";
    case "null": return v === null;
    case "array": return Array.isArray(v);
    case "object": return v !== null && typeof v === "object" && !Array.isArray(v);
    default: return false;
  }
}
function actualType(v) {
  if (v === null) return "null";
  if (Array.isArray(v)) return "array";
  if (Number.isInteger(v)) return "integer";
  return typeof v;
}
function deepEq(a, b) {
  if (a === b) return true;
  if (typeof a !== typeof b) return false;
  if (a && b && typeof a === "object") {
    if (Array.isArray(a) !== Array.isArray(b)) return false;
    const ka = Object.keys(a), kb = Object.keys(b);
    if (ka.length !== kb.length) return false;
    return ka.every(k => deepEq(a[k], b[k]));
  }
  return false;
}
function resolveRef(root, ref) {
  if (!ref.startsWith("#/")) return null;
  const parts = ref.slice(2).split("/").map(p => p.replace(/~1/g, "/").replace(/~0/g, "~"));
  let cur = root;
  for (const p of parts) {
    if (cur == null || typeof cur !== "object") return null;
    cur = cur[p];
  }
  return cur || null;
}

// ---------- tool implementations ----------

async function httpRequest({ url, method = "GET", headers = {}, body = null, timeout_ms = DEFAULT_TIMEOUT_MS }) {
  const u = validateURL(url);
  if (!isSafeMethod(method)) throw new Error("unsupported method");
  const controller = new AbortController();
  const t = setTimeout(() => controller.abort(), Math.min(timeout_ms, 120_000));
  const init = { method: method.toUpperCase(), headers, signal: controller.signal };
  if (body != null && !["GET", "HEAD"].includes(init.method)) {
    init.body = typeof body === "string" ? body : JSON.stringify(body);
    if (!Object.keys(headers).some(h => h.toLowerCase() === "content-type")) {
      init.headers["content-type"] = typeof body === "string" ? "text/plain" : "application/json";
    }
  }
  const started = Date.now();
  let resp;
  try { resp = await fetch(u.toString(), init); }
  finally { clearTimeout(t); }
  const elapsed = Date.now() - started;

  const respHeaders = {};
  resp.headers.forEach((v, k) => { respHeaders[k] = v; });

  const reader = resp.body ? resp.body.getReader() : null;
  let received = 0;
  const chunks = [];
  let truncated = false;
  if (reader) {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      received += value.byteLength;
      if (received > MAX_BODY) { truncated = true; break; }
      chunks.push(value);
    }
  }
  const bodyBuf = Buffer.concat(chunks.map(c => Buffer.from(c)));
  let bodyOut, bodyKind = "text";
  const ct = (respHeaders["content-type"] || "").toLowerCase();
  if (ct.includes("application/json")) {
    try { bodyOut = JSON.parse(bodyBuf.toString("utf8")); bodyKind = "json"; }
    catch { bodyOut = bodyBuf.toString("utf8"); bodyKind = "text"; }
  } else {
    bodyOut = bodyBuf.toString("utf8");
  }
  return {
    status: resp.status,
    status_text: resp.statusText,
    elapsed_ms: elapsed,
    headers: respHeaders,
    body: bodyOut,
    body_kind: bodyKind,
    body_bytes: received,
    truncated,
  };
}

// Schema diff — compares two JSON Schemas for breaking/non-breaking changes.
function diffSchemas(a, b, path = "$") {
  const changes = [];
  if (!a || !b) {
    if (!a && b) changes.push({ kind: "added", severity: "minor", path });
    if (a && !b) changes.push({ kind: "removed", severity: "BREAKING", path });
    return changes;
  }
  if (a.type !== b.type && a.type && b.type) {
    changes.push({ kind: "type-changed", severity: "BREAKING", path, from: a.type, to: b.type });
  }
  const reqA = new Set(a.required || []);
  const reqB = new Set(b.required || []);
  for (const k of reqB) if (!reqA.has(k)) changes.push({ kind: "required-added", severity: "BREAKING", path: `${path}.${k}` });
  for (const k of reqA) if (!reqB.has(k)) changes.push({ kind: "required-removed", severity: "minor", path: `${path}.${k}` });

  const propsA = a.properties || {};
  const propsB = b.properties || {};
  const keys = new Set([...Object.keys(propsA), ...Object.keys(propsB)]);
  for (const k of keys) {
    changes.push(...diffSchemas(propsA[k], propsB[k], `${path}.${k}`));
  }

  if (a.items && b.items) changes.push(...diffSchemas(a.items, b.items, `${path}[]`));

  if (Array.isArray(a.enum) && Array.isArray(b.enum)) {
    const setA = new Set(a.enum.map(JSON.stringify));
    const setB = new Set(b.enum.map(JSON.stringify));
    for (const v of setA) if (!setB.has(v)) changes.push({ kind: "enum-value-removed", severity: "BREAKING", path, value: JSON.parse(v) });
    for (const v of setB) if (!setA.has(v)) changes.push({ kind: "enum-value-added", severity: "minor", path, value: JSON.parse(v) });
  }
  return changes;
}

// Mock server state
let mockServerInstance = null;

async function startMockServer({ port, routes }) {
  if (mockServerInstance) throw new Error("mock server already running; stop it first");
  if (typeof port !== "number" || port < 1024 || port > 65535) throw new Error("port must be 1024-65535");
  if (!Array.isArray(routes) || routes.length === 0) throw new Error("routes must be non-empty array");

  const handler = async (req, res) => {
    const reqURL = new URL(req.url, `http://localhost:${port}`);
    const match = routes.find(r =>
      r.method.toUpperCase() === req.method &&
      new RegExp("^" + r.path.replace(/\{[^}]+\}/g, "([^/]+)") + "$").test(reqURL.pathname)
    );
    if (!match) {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "no matching route" }));
      return;
    }
    const status = match.status || 200;
    const headers = match.headers || { "content-type": "application/json" };
    const body = typeof match.body === "string" ? match.body : JSON.stringify(match.body || {});
    if (match.delay_ms) await new Promise(r => setTimeout(r, Math.min(match.delay_ms, 5000)));
    res.writeHead(status, headers);
    res.end(body);
  };

  const server = createServer(handler);
  await new Promise((resolveP, rejectP) => {
    server.listen(port, "127.0.0.1", resolveP);
    server.on("error", rejectP);
  });
  mockServerInstance = { server, port, routes };
  return { listening_on: `http://127.0.0.1:${port}`, route_count: routes.length };
}

async function stopMockServer() {
  if (!mockServerInstance) return { stopped: false, reason: "not running" };
  await new Promise(r => mockServerInstance.server.close(r));
  const { port, routes } = mockServerInstance;
  mockServerInstance = null;
  return { stopped: true, was_on_port: port, had_routes: routes.length };
}

// ---------- MCP server wiring ----------

const server = new Server({ name: "api-contract-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });

const TOOLS = [
  {
    name: "api_request",
    description: "Perform an HTTP request. Returns parsed JSON or text body, response headers, elapsed ms, status. 2 MB response cap.",
    inputSchema: {
      type: "object",
      properties: {
        url: { type: "string" },
        method: { type: "string", enum: ["GET","HEAD","OPTIONS","POST","PUT","PATCH","DELETE"] },
        headers: { type: "object" },
        body: {},
        timeout_ms: { type: "number" },
      },
      required: ["url"],
    },
  },
  {
    name: "api_validate_response",
    description: "Validate a response body against a JSON Schema (draft-07 subset). Returns list of violations with JSON-path.",
    inputSchema: {
      type: "object",
      properties: { body: {}, schema: { type: "object" } },
      required: ["body", "schema"],
    },
  },
  {
    name: "api_validate_openapi_response",
    description: "Given an OpenAPI 3.x spec, a path, method, and status, validate a response body against the spec's schema for that operation.",
    inputSchema: {
      type: "object",
      properties: {
        openapi: { type: "object" },
        path: { type: "string" },
        method: { type: "string" },
        status: { type: "number" },
        body: {},
      },
      required: ["openapi", "path", "method", "status", "body"],
    },
  },
  {
    name: "api_contract_diff",
    description: "Diff two JSON Schemas (or two OpenAPI response schemas). Labels each change BREAKING or minor. Use before merging API changes.",
    inputSchema: {
      type: "object",
      properties: { before: { type: "object" }, after: { type: "object" } },
      required: ["before", "after"],
    },
  },
  {
    name: "api_openapi_inspect",
    description: "Summarize an OpenAPI spec — paths, operations, auth schemes, server URLs, component schema count.",
    inputSchema: {
      type: "object",
      properties: { openapi: { type: "object" } },
      required: ["openapi"],
    },
  },
  {
    name: "api_mock_start",
    description: "Start a local mock HTTP server on 127.0.0.1:<port>. Takes a route list with path / method / status / body / optional delay_ms. Single instance at a time.",
    inputSchema: {
      type: "object",
      properties: {
        port: { type: "number" },
        routes: {
          type: "array",
          items: {
            type: "object",
            properties: {
              path: { type: "string" },
              method: { type: "string" },
              status: { type: "number" },
              headers: { type: "object" },
              body: {},
              delay_ms: { type: "number" },
            },
            required: ["path", "method"],
          },
        },
      },
      required: ["port", "routes"],
    },
  },
  {
    name: "api_mock_stop",
    description: "Stop the running mock HTTP server.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "api_request_save",
    description: "Save a request recipe (url, method, headers, body) to a named file for replay. Store dir defaults to ~/.biscuits-api-contract.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string" },
        url: { type: "string" },
        method: { type: "string" },
        headers: { type: "object" },
        body: {},
        store_dir: { type: "string" },
      },
      required: ["name", "url"],
    },
  },
  {
    name: "api_request_replay",
    description: "Replay a saved request by name. Returns the response via the same shape as api_request.",
    inputSchema: {
      type: "object",
      properties: {
        name: { type: "string" },
        store_dir: { type: "string" },
      },
      required: ["name"],
    },
  },
  {
    name: "api_request_list",
    description: "List every saved request in the store. Returns names + last-modified timestamps.",
    inputSchema: {
      type: "object",
      properties: { store_dir: { type: "string" } },
    },
  },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "api_request":
        return ok(await httpRequest(args));
      case "api_validate_response": {
        const errs = validate(args.schema, args.body);
        return ok({ valid: errs.length === 0, error_count: errs.length, errors: errs });
      }
      case "api_validate_openapi_response": {
        const { openapi, path, method, status, body } = args;
        const op = openapi?.paths?.[path]?.[method.toLowerCase()];
        if (!op) return err("path+method not found in spec");
        const resp = op.responses?.[String(status)] || op.responses?.default;
        if (!resp) return err(`no response defined for status ${status}`);
        const schema = resp.content?.["application/json"]?.schema;
        if (!schema) return err("no JSON schema for this response");
        const errs = validate(schema, body, openapi);
        return ok({ valid: errs.length === 0, error_count: errs.length, errors: errs });
      }
      case "api_contract_diff": {
        const changes = diffSchemas(args.before, args.after);
        const breaking = changes.filter(c => c.severity === "BREAKING");
        return ok({
          total: changes.length,
          breaking_count: breaking.length,
          safe_to_ship: breaking.length === 0,
          changes,
        });
      }
      case "api_openapi_inspect": {
        const spec = args.openapi;
        const paths = spec.paths || {};
        const ops = [];
        for (const [p, methods] of Object.entries(paths)) {
          for (const m of ["get","post","put","patch","delete","head","options"]) {
            if (methods[m]) ops.push({ path: p, method: m.toUpperCase(), operationId: methods[m].operationId, summary: methods[m].summary });
          }
        }
        return ok({
          openapi_version: spec.openapi || spec.swagger,
          title: spec.info?.title,
          version: spec.info?.version,
          servers: spec.servers || [],
          path_count: Object.keys(paths).length,
          operation_count: ops.length,
          operations: ops,
          component_schemas: Object.keys(spec.components?.schemas || {}).length,
          security_schemes: Object.keys(spec.components?.securitySchemes || {}),
        });
      }
      case "api_mock_start":
        return ok(await startMockServer(args));
      case "api_mock_stop":
        return ok(await stopMockServer());
      case "api_request_save": {
        const dir = args.store_dir || STORE_DIR_DEFAULT;
        await ensureStoreDir(dir);
        const path = safeStorePath(dir, args.name);
        const recipe = {
          name: args.name,
          url: args.url,
          method: args.method || "GET",
          headers: args.headers || {},
          body: args.body ?? null,
          saved_at: new Date().toISOString(),
        };
        validateURL(recipe.url);
        await writeFile(path, JSON.stringify(recipe, null, 2), { mode: 0o600 });
        return ok({ saved: true, path, name: args.name });
      }
      case "api_request_replay": {
        const dir = args.store_dir || STORE_DIR_DEFAULT;
        const path = safeStorePath(dir, args.name);
        if (!existsSync(path)) return err(`no such saved request: ${args.name}`);
        const recipe = JSON.parse(await readFile(path, "utf8"));
        return ok(await httpRequest(recipe));
      }
      case "api_request_list": {
        const dir = args.store_dir || STORE_DIR_DEFAULT;
        if (!existsSync(dir)) return ok({ store_dir: dir, requests: [] });
        const items = await readdir(dir);
        const requests = [];
        for (const f of items) {
          if (!f.endsWith(".json")) continue;
          const full = pathJoin(dir, f);
          const s = statSync(full);
          requests.push({ name: f.replace(/\.json$/, ""), modified: s.mtime.toISOString(), bytes: s.size });
        }
        return ok({ store_dir: dir, count: requests.length, requests });
      }
      default:
        return err(`unknown tool: ${name}`);
    }
  } catch (e) {
    return err(e.message || String(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
