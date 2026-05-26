#!/usr/bin/env node
// algolia-search-mcp — Algolia Search/Analytics/Insights MCP server.
// Auth: ALGOLIA_APP_ID + ALGOLIA_ADMIN_API_KEY (writes), ALGOLIA_SEARCH_API_KEY optional for reads.
// Region-aware (us | de) for Analytics/Insights. Search hosts use round-robin -1 / -2 / -3 retry.
// Mutations require confirm; clears/deletes additionally require confirm_target.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

const APP_ID = process.env.ALGOLIA_APP_ID;
const ADMIN_KEY = process.env.ALGOLIA_ADMIN_API_KEY;
const SEARCH_KEY = process.env.ALGOLIA_SEARCH_API_KEY || ADMIN_KEY;
const REGION = (process.env.ALGOLIA_REGION || "us").toLowerCase();
const DEFAULT_INDEX = process.env.ALGOLIA_DEFAULT_INDEX || null;
const REQUEST_TIMEOUT_MS = 30_000;
const MAX_RESPONSE_BYTES = 10 * 1024 * 1024;

const SEARCH_HOSTS = [
  `${APP_ID}.algolia.net`,
  `${APP_ID}-1.algolianet.com`,
  `${APP_ID}-2.algolianet.com`,
  `${APP_ID}-3.algolianet.com`,
];
const ANALYTICS_HOST = `analytics.${REGION === "de" ? "de" : "us"}.algolia.com`;
const INSIGHTS_HOST = `insights.${REGION === "de" ? "de" : "us"}.algolia.io`;

// -------- helpers --------

function scrubError(err) {
  let msg = err && err.message ? String(err.message) : String(err);
  msg = msg.replace(/X-Algolia-API-Key:\s*[^\s,]+/gi, "X-Algolia-API-Key: [redacted]");
  if (ADMIN_KEY) msg = msg.split(ADMIN_KEY).join("[redacted-admin-key]");
  if (SEARCH_KEY && SEARCH_KEY !== ADMIN_KEY) msg = msg.split(SEARCH_KEY).join("[redacted-search-key]");
  return msg.slice(0, 2000);
}
function requireAlgoliaConfig(isWrite = false) {
  if (!APP_ID) throw new Error("Algolia is not configured: set ALGOLIA_APP_ID.");
  if (isWrite && !ADMIN_KEY) throw new Error("Algolia write/admin tools require ALGOLIA_ADMIN_API_KEY.");
  if (!isWrite && !SEARCH_KEY) throw new Error("Algolia read/search tools require ALGOLIA_SEARCH_API_KEY or ALGOLIA_ADMIN_API_KEY.");
  if (!["us", "de"].includes(REGION)) throw new Error("ALGOLIA_REGION must be 'us' or 'de'.");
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
function resolveIndex(args) {
  return ensureString(args.index_name || DEFAULT_INDEX, "index_name");
}

async function fetchOne(host, path, { method = "GET", body, query, key } = {}) {
  let url = `https://${host}${path}`;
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
  const timer = setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(url, {
      method,
      headers: {
        "X-Algolia-Application-Id": APP_ID,
        "X-Algolia-API-Key": key,
        Accept: "application/json",
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    if (e.name === "AbortError") throw new Error(`Algolia request timed out after ${REQUEST_TIMEOUT_MS}ms (${method} ${host}${path})`);
    throw new Error(`Algolia network error (${method} ${host}${path}): ${scrubError(e)}`);
  }
  clearTimeout(timer);

  if (res.status === 429) {
    const ra = parseInt(res.headers.get("retry-after") || "1", 10);
    await new Promise((r) => setTimeout(r, Math.min(Math.max(ra, 1), 30) * 1000));
    return fetchOne(host, path, { method, body, query, key });
  }

  const text = await res.text();
  if (text.length > MAX_RESPONSE_BYTES) throw new Error(`Algolia response exceeded ${MAX_RESPONSE_BYTES} bytes — refine query or use algolia_browse`);
  let parsed;
  try { parsed = text ? JSON.parse(text) : {}; } catch (_) { parsed = { raw: text.slice(0, 4000) }; }
  if (!res.ok) {
    const err = (parsed && (parsed.message || parsed.error)) || text.slice(0, 500);
    const e = new Error(`Algolia API ${res.status} ${res.statusText} (${method} ${path}): ${scrubError({ message: typeof err === "string" ? err : JSON.stringify(err) })}`);
    e.statusCode = res.status;
    throw e;
  }
  return parsed;
}

async function alg(path, opts = {}, { isWrite = false, hosts = SEARCH_HOSTS } = {}) {
  requireAlgoliaConfig(isWrite);
  const key = isWrite ? ADMIN_KEY : SEARCH_KEY;
  let lastErr;
  for (const host of hosts) {
    try {
      return await fetchOne(host, path, { ...opts, key });
    } catch (e) {
      lastErr = e;
      const code = e.statusCode || 0;
      // Only retry hosts on 5xx / network errors, not on 4xx.
      if (code && code >= 400 && code < 500) throw e;
    }
  }
  throw lastErr;
}

// -------- tool definitions --------

const TOOLS = [
  // -- discovery --
  { name: "algolia_indices_list", description: "List all indices in the Algolia application with name, entries count, last build, primary, replicas.", inputSchema: { type: "object", properties: {} } },
  { name: "algolia_index_settings_get", description: "Get the full settings object for an index (searchable attributes, ranking, custom ranking, faceting, typo tolerance, etc.).", inputSchema: { type: "object", properties: { index_name: { type: "string" } } } },
  { name: "algolia_index_log", description: "Get the recent operation log for an index (build runs, errors, slow operations).", inputSchema: { type: "object", properties: { index_name: { type: "string" }, type: { type: "string", enum: ["all", "build", "query", "error"], default: "all" }, length: { type: "number", default: 50 }, offset: { type: "number" } } } },
  { name: "algolia_keys_list", description: "List API keys in the application.", inputSchema: { type: "object", properties: {} } },

  // -- records (read) --
  { name: "algolia_record_get", description: "Fetch one record by objectID.", inputSchema: { type: "object", properties: { index_name: { type: "string" }, object_id: { type: "string" }, attributes: { type: "array", items: { type: "string" } } }, required: ["object_id"] } },
  { name: "algolia_records_get_many", description: "Fetch multiple records by objectID across one or more indices.", inputSchema: { type: "object", properties: { requests: { type: "array", items: { type: "object" }, description: "Array of { indexName, objectID, attributesToRetrieve? }." } }, required: ["requests"] } },

  // -- query --
  { name: "algolia_search", description: "Search an index with full Algolia search params (filters, facetFilters, attributesToRetrieve, hitsPerPage, etc.).", inputSchema: { type: "object", properties: {
    index_name: { type: "string" }, query: { type: "string" },
    params: { type: "object", description: "Any standard Algolia search params (filters, facetFilters, attributesToRetrieve, page, hitsPerPage, etc.)." } } } },
  { name: "algolia_browse", description: "Cursor-paged browse of all records in an index (no 1000-record limit). Returns hits + cursor for next page.", inputSchema: { type: "object", properties: { index_name: { type: "string" }, params: { type: "object" }, cursor: { type: "string" } } } },

  // -- analytics --
  { name: "algolia_search_top_searches", description: "Top searches in an index over a date window. Returns count, click-through rate, conversion rate per query.", inputSchema: { type: "object", properties: {
    index_name: { type: "string" }, start_date: { type: "string", description: "ISO date YYYY-MM-DD" }, end_date: { type: "string" },
    limit: { type: "number", default: 25 }, click_analytics: { type: "boolean" }, tags: { type: "string" } } } },
  { name: "algolia_search_no_results", description: "Top searches that returned ZERO results — the highest-leverage merchandising signal.", inputSchema: { type: "object", properties: {
    index_name: { type: "string" }, start_date: { type: "string" }, end_date: { type: "string" }, limit: { type: "number", default: 25 } } } },
  { name: "algolia_search_top_hits", description: "Top hit objects in an index over a date window.", inputSchema: { type: "object", properties: {
    index_name: { type: "string" }, search: { type: "string" }, start_date: { type: "string" }, end_date: { type: "string" },
    limit: { type: "number", default: 25 }, click_analytics: { type: "boolean" } } } },
  { name: "algolia_search_top_filters", description: "Top filter values used in the index over a date window — informs facet ordering.", inputSchema: { type: "object", properties: {
    index_name: { type: "string" }, search: { type: "string" }, start_date: { type: "string" }, end_date: { type: "string" }, limit: { type: "number", default: 25 } } } },
  { name: "algolia_search_count", description: "Total search count for an index over a date window.", inputSchema: { type: "object", properties: {
    index_name: { type: "string" }, start_date: { type: "string" }, end_date: { type: "string" } } } },

  // -- synonyms --
  { name: "algolia_synonyms_search", description: "Search synonyms in an index. Useful before adding to find existing duplicates.", inputSchema: { type: "object", properties: { index_name: { type: "string" }, query: { type: "string" }, type: { type: "string" }, page: { type: "number" }, hitsPerPage: { type: "number", default: 100 } } } },
  { name: "algolia_synonym_get", description: "Get a single synonym by objectID.", inputSchema: { type: "object", properties: { index_name: { type: "string" }, object_id: { type: "string" } }, required: ["object_id"] } },
  { name: "algolia_synonyms_save", description: "Save (upsert) one or more synonyms. Each is { objectID, type: 'synonym'|'oneWaySynonym'|'altCorrection1'|..., synonyms: [...] | input/word/corrections }.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, synonyms: { type: "array", items: { type: "object" } },
    forward_to_replicas: { type: "boolean", default: true }, replace_existing: { type: "boolean", default: false } },
    required: ["confirm", "synonyms"] } },
  { name: "algolia_synonym_delete", description: "Delete a single synonym by objectID.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, object_id: { type: "string" }, forward_to_replicas: { type: "boolean", default: true } },
    required: ["confirm", "object_id"] } },
  { name: "algolia_synonyms_clear", description: "Clear ALL synonyms from an index. Requires confirm_target = index_name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, index_name: { type: "string" }, forward_to_replicas: { type: "boolean", default: true } },
    required: ["confirm", "confirm_target"] } },

  // -- rules --
  { name: "algolia_rules_search", description: "Search query rules in an index.", inputSchema: { type: "object", properties: { index_name: { type: "string" }, query: { type: "string" }, anchoring: { type: "string" }, context: { type: "string" }, page: { type: "number" }, hitsPerPage: { type: "number", default: 100 } } } },
  { name: "algolia_rule_get", description: "Get a single rule by objectID.", inputSchema: { type: "object", properties: { index_name: { type: "string" }, object_id: { type: "string" } }, required: ["object_id"] } },
  { name: "algolia_rules_save", description: "Save (batch-upsert) one or more query rules. Each is the standard Algolia Rule object: { objectID, conditions, consequence, ... }.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, rules: { type: "array", items: { type: "object" } },
    forward_to_replicas: { type: "boolean", default: true }, clear_existing_rules: { type: "boolean", default: false } },
    required: ["confirm", "rules"] } },
  { name: "algolia_rule_delete", description: "Delete a single rule by objectID.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, object_id: { type: "string" }, forward_to_replicas: { type: "boolean", default: true } },
    required: ["confirm", "object_id"] } },
  { name: "algolia_rules_clear", description: "Clear ALL rules from an index. Requires confirm_target = index_name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, index_name: { type: "string" }, forward_to_replicas: { type: "boolean", default: true } },
    required: ["confirm", "confirm_target"] } },

  // -- A/B tests --
  { name: "algolia_abtests_list", description: "List all A/B tests in the application.", inputSchema: { type: "object", properties: { offset: { type: "number" }, limit: { type: "number" } } } },
  { name: "algolia_abtest_get", description: "Get a single A/B test (with current per-variant clicks, conversions, no-result rate).", inputSchema: { type: "object", properties: { ab_test_id: { type: "number" } }, required: ["ab_test_id"] } },
  { name: "algolia_abtest_create", description: "Create a new A/B test between two index variants. End date is required.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, name: { type: "string" }, end_at: { type: "string", description: "ISO 8601 timestamp." },
    variant_a: { type: "object", description: "{ index, trafficPercentage, description? }" },
    variant_b: { type: "object", description: "{ index, trafficPercentage, customSearchParameters?, description? }" } },
    required: ["confirm", "name", "end_at", "variant_a", "variant_b"] } },
  { name: "algolia_abtest_stop", description: "Stop a running A/B test (locks the result, no further data collected).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, ab_test_id: { type: "number" } },
    required: ["confirm", "ab_test_id"] } },
  { name: "algolia_abtest_delete", description: "Delete an A/B test record.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, ab_test_id: { type: "number" } },
    required: ["confirm", "ab_test_id"] } },

  // -- records (write) --
  { name: "algolia_record_save", description: "Upsert one record. Pass objectID for idempotent update; omit to auto-generate.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, record: { type: "object" } },
    required: ["confirm", "record"] } },
  { name: "algolia_record_partial_update", description: "Partial-update a record by objectID (merge attributes).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, object_id: { type: "string" }, attributes: { type: "object" }, create_if_not_exists: { type: "boolean", default: true } },
    required: ["confirm", "object_id", "attributes"] } },
  { name: "algolia_record_delete", description: "Delete one record by objectID.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, object_id: { type: "string" } },
    required: ["confirm", "object_id"] } },
  { name: "algolia_records_batch", description: "Batch operations on records: addObject, updateObject, partialUpdateObject, deleteObject. Up to 1000 ops per call.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" },
    requests: { type: "array", items: { type: "object" }, description: "Array of { action, body } per Algolia batch API." } },
    required: ["confirm", "requests"] } },

  // -- index lifecycle --
  { name: "algolia_index_settings_set", description: "Replace the settings of an index (full set; pass partial=false). Use settings_get first to round-trip.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, index_name: { type: "string" }, settings: { type: "object" }, forward_to_replicas: { type: "boolean", default: true } },
    required: ["confirm", "settings"] } },
  { name: "algolia_clear_index", description: "Clear ALL records from an index (preserves settings). Requires confirm_target = index_name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, index_name: { type: "string" } },
    required: ["confirm", "confirm_target"] } },
  { name: "algolia_index_delete", description: "Delete an index entirely. Requires confirm_target = index_name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, index_name: { type: "string" } },
    required: ["confirm", "confirm_target"] } },
  { name: "algolia_index_copy", description: "Copy an index to a new name (records + settings + synonyms + rules). Use scope to copy only some: ['settings'|'synonyms'|'rules'].", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, source: { type: "string" }, destination: { type: "string" }, scope: { type: "array", items: { type: "string", enum: ["settings", "synonyms", "rules"] } } },
    required: ["confirm", "source", "destination"] } },
  { name: "algolia_index_replicate", description: "Configure a primary index to replicate to a destination index name (Algolia maintains the destination as a synced replica).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, primary: { type: "string" }, replica: { type: "string" } },
    required: ["confirm", "primary", "replica"] } },
  { name: "algolia_move_index", description: "ATOMIC replace: move source index over destination. The destination becomes the new source; old destination contents are atomically replaced. The standard 'rebuild then swap' primitive.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, source: { type: "string" }, destination: { type: "string" } },
    required: ["confirm", "source", "destination"] } },

  // -- insights --
  { name: "algolia_insights_event", description: "Send a click / conversion / view event to Algolia Insights. Feeds personalization + ranking signals.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" },
    events: { type: "array", items: { type: "object" }, description: "Array of Insights events per the Algolia Insights spec." } },
    required: ["confirm", "events"] } },

  // -- API keys --
  { name: "algolia_key_create", description: "Create a new API key with explicit ACL + index restrictions.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, acl: { type: "array", items: { type: "string" } },
    description: { type: "string" }, indexes: { type: "array", items: { type: "string" } },
    validity: { type: "number", description: "Seconds until expiry. 0 = never." },
    queryParameters: { type: "string" }, referers: { type: "array", items: { type: "string" } },
    maxQueriesPerIPPerHour: { type: "number" }, maxHitsPerQuery: { type: "number" } },
    required: ["confirm", "acl"] } },
  { name: "algolia_key_update", description: "Update an existing API key.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, key: { type: "string" },
    acl: { type: "array", items: { type: "string" } },
    description: { type: "string" }, indexes: { type: "array", items: { type: "string" } },
    validity: { type: "number" }, queryParameters: { type: "string" }, referers: { type: "array", items: { type: "string" } } },
    required: ["confirm", "key"] } },
  { name: "algolia_key_delete", description: "Delete an API key. Requires confirm_target = the last 8 chars of the key (typo guard).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, key: { type: "string" } },
    required: ["confirm", "confirm_target", "key"] } },
];

// -------- handlers --------

const server = new Server(
  { name: "algolia-search-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    let result;
    switch (name) {
      case "algolia_indices_list":
        result = await alg("/1/indexes");
        break;
      case "algolia_index_settings_get":
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/settings`);
        break;
      case "algolia_index_log":
        result = await alg("/1/logs", { query: { length: args.length || 50, offset: args.offset, type: args.type, indexName: args.index_name || DEFAULT_INDEX } });
        break;
      case "algolia_keys_list":
        result = await alg("/1/keys", {}, { isWrite: true });
        break;

      case "algolia_record_get": {
        const idx = resolveIndex(args);
        const oid = ensureString(args.object_id, "object_id");
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/${encodeURIComponent(oid)}`, { query: args.attributes ? { attributesToRetrieve: args.attributes.join(",") } : {} });
        break;
      }
      case "algolia_records_get_many":
        result = await alg("/1/indexes/*/objects", { method: "POST", body: { requests: args.requests } });
        break;

      case "algolia_search": {
        const idx = resolveIndex(args);
        const params = { ...(args.params || {}) };
        if (args.query !== undefined) params.query = args.query;
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/query`, { method: "POST", body: { params: new URLSearchParams(params).toString() } });
        break;
      }
      case "algolia_browse": {
        const idx = resolveIndex(args);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/browse`, { method: "POST", body: { ...(args.params || {}), ...(args.cursor ? { cursor: args.cursor } : {}) } });
        break;
      }

      case "algolia_search_top_searches":
        result = await alg("/2/searches", { query: { index: resolveIndex(args), startDate: args.start_date, endDate: args.end_date, limit: args.limit || 25, clickAnalytics: args.click_analytics, tags: args.tags } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_search_no_results":
        result = await alg("/2/searches/noResults", { query: { index: resolveIndex(args), startDate: args.start_date, endDate: args.end_date, limit: args.limit || 25 } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_search_top_hits":
        result = await alg("/2/hits", { query: { index: resolveIndex(args), search: args.search, startDate: args.start_date, endDate: args.end_date, limit: args.limit || 25, clickAnalytics: args.click_analytics } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_search_top_filters":
        result = await alg("/2/filters", { query: { index: resolveIndex(args), search: args.search, startDate: args.start_date, endDate: args.end_date, limit: args.limit || 25 } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_search_count":
        result = await alg("/2/searches/count", { query: { index: resolveIndex(args), startDate: args.start_date, endDate: args.end_date } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;

      case "algolia_synonyms_search": {
        const idx = resolveIndex(args);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/synonyms/search`, { method: "POST", body: { query: args.query || "", type: args.type, page: args.page, hitsPerPage: args.hitsPerPage || 100 } });
        break;
      }
      case "algolia_synonym_get":
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/synonyms/${encodeURIComponent(ensureString(args.object_id, "object_id"))}`);
        break;
      case "algolia_synonyms_save": {
        requireConfirm(args, name);
        if (!Array.isArray(args.synonyms) || !args.synonyms.length) throw new Error("synonyms must be a non-empty array");
        const idx = resolveIndex(args);
        const fwd = args.forward_to_replicas !== false ? "true" : "false";
        const replace = args.replace_existing ? "true" : "false";
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/synonyms/batch`, { method: "POST", body: args.synonyms, query: { forwardToReplicas: fwd, replaceExistingSynonyms: replace } }, { isWrite: true });
        break;
      }
      case "algolia_synonym_delete":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/synonyms/${encodeURIComponent(ensureString(args.object_id, "object_id"))}`, { method: "DELETE", query: { forwardToReplicas: args.forward_to_replicas !== false ? "true" : "false" } }, { isWrite: true });
        break;
      case "algolia_synonyms_clear": {
        requireConfirm(args, name);
        const idx = resolveIndex(args);
        requireConfirmTarget(args, idx, name);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/synonyms/clear`, { method: "POST", query: { forwardToReplicas: args.forward_to_replicas !== false ? "true" : "false" } }, { isWrite: true });
        break;
      }

      case "algolia_rules_search": {
        const idx = resolveIndex(args);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/rules/search`, { method: "POST", body: { query: args.query, anchoring: args.anchoring, context: args.context, page: args.page, hitsPerPage: args.hitsPerPage || 100 } });
        break;
      }
      case "algolia_rule_get":
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/rules/${encodeURIComponent(ensureString(args.object_id, "object_id"))}`);
        break;
      case "algolia_rules_save":
        requireConfirm(args, name);
        if (!Array.isArray(args.rules) || !args.rules.length) throw new Error("rules must be a non-empty array");
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/rules/batch`, { method: "POST", body: args.rules, query: { forwardToReplicas: args.forward_to_replicas !== false ? "true" : "false", clearExistingRules: args.clear_existing_rules ? "true" : "false" } }, { isWrite: true });
        break;
      case "algolia_rule_delete":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/rules/${encodeURIComponent(ensureString(args.object_id, "object_id"))}`, { method: "DELETE", query: { forwardToReplicas: args.forward_to_replicas !== false ? "true" : "false" } }, { isWrite: true });
        break;
      case "algolia_rules_clear": {
        requireConfirm(args, name);
        const idx = resolveIndex(args);
        requireConfirmTarget(args, idx, name);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/rules/clear`, { method: "POST", query: { forwardToReplicas: args.forward_to_replicas !== false ? "true" : "false" } }, { isWrite: true });
        break;
      }

      case "algolia_abtests_list":
        result = await alg("/2/abtests", { query: { offset: args.offset, limit: args.limit } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_abtest_get":
        result = await alg(`/2/abtests/${args.ab_test_id}`, {}, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_abtest_create": {
        requireConfirm(args, name);
        if (!args.variant_a || !args.variant_b) throw new Error("variant_a and variant_b are required");
        result = await alg("/2/abtests", { method: "POST", body: { name: args.name, endAt: args.end_at, variants: [args.variant_a, args.variant_b] } }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      }
      case "algolia_abtest_stop":
        requireConfirm(args, name);
        result = await alg(`/2/abtests/${args.ab_test_id}/stop`, { method: "POST" }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;
      case "algolia_abtest_delete":
        requireConfirm(args, name);
        result = await alg(`/2/abtests/${args.ab_test_id}`, { method: "DELETE" }, { hosts: [ANALYTICS_HOST], isWrite: true });
        break;

      case "algolia_record_save": {
        requireConfirm(args, name);
        const idx = resolveIndex(args);
        const rec = args.record;
        if (!rec || typeof rec !== "object") throw new Error("record must be an object");
        if (rec.objectID) {
          result = await alg(`/1/indexes/${encodeURIComponent(idx)}/${encodeURIComponent(rec.objectID)}`, { method: "PUT", body: rec }, { isWrite: true });
        } else {
          result = await alg(`/1/indexes/${encodeURIComponent(idx)}`, { method: "POST", body: rec }, { isWrite: true });
        }
        break;
      }
      case "algolia_record_partial_update": {
        requireConfirm(args, name);
        const idx = resolveIndex(args);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/${encodeURIComponent(ensureString(args.object_id, "object_id"))}/partial`, {
          method: "POST", body: args.attributes,
          query: args.create_if_not_exists === false ? { createIfNotExists: "false" } : { createIfNotExists: "true" },
        }, { isWrite: true });
        break;
      }
      case "algolia_record_delete":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/${encodeURIComponent(ensureString(args.object_id, "object_id"))}`, { method: "DELETE" }, { isWrite: true });
        break;
      case "algolia_records_batch":
        requireConfirm(args, name);
        if (!Array.isArray(args.requests) || !args.requests.length) throw new Error("requests must be a non-empty array");
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/batch`, { method: "POST", body: { requests: args.requests } }, { isWrite: true });
        break;

      case "algolia_index_settings_set":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(resolveIndex(args))}/settings`, { method: "PUT", body: args.settings, query: { forwardToReplicas: args.forward_to_replicas !== false ? "true" : "false" } }, { isWrite: true });
        break;
      case "algolia_clear_index": {
        requireConfirm(args, name);
        const idx = resolveIndex(args);
        requireConfirmTarget(args, idx, name);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}/clear`, { method: "POST" }, { isWrite: true });
        break;
      }
      case "algolia_index_delete": {
        requireConfirm(args, name);
        const idx = resolveIndex(args);
        requireConfirmTarget(args, idx, name);
        result = await alg(`/1/indexes/${encodeURIComponent(idx)}`, { method: "DELETE" }, { isWrite: true });
        break;
      }
      case "algolia_index_copy":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(ensureString(args.source, "source"))}/operation`, {
          method: "POST",
          body: { operation: "copy", destination: ensureString(args.destination, "destination"), ...(args.scope ? { scope: args.scope } : {}) },
        }, { isWrite: true });
        break;
      case "algolia_index_replicate":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(ensureString(args.primary, "primary"))}/settings`, {
          method: "PUT", body: { replicas: [ensureString(args.replica, "replica")] },
          query: { forwardToReplicas: "false" },
        }, { isWrite: true });
        break;
      case "algolia_move_index":
        requireConfirm(args, name);
        result = await alg(`/1/indexes/${encodeURIComponent(ensureString(args.source, "source"))}/operation`, {
          method: "POST", body: { operation: "move", destination: ensureString(args.destination, "destination") },
        }, { isWrite: true });
        break;

      case "algolia_insights_event":
        requireConfirm(args, name);
        if (!Array.isArray(args.events) || !args.events.length) throw new Error("events must be a non-empty array");
        result = await alg("/1/events", { method: "POST", body: { events: args.events } }, { hosts: [INSIGHTS_HOST], isWrite: true });
        break;

      case "algolia_key_create": {
        requireConfirm(args, name);
        if (!Array.isArray(args.acl) || !args.acl.length) throw new Error("acl must be a non-empty array");
        const body = { acl: args.acl };
        for (const k of ["description", "indexes", "validity", "queryParameters", "referers", "maxQueriesPerIPPerHour", "maxHitsPerQuery"]) if (args[k] !== undefined) body[k] = args[k];
        result = await alg("/1/keys", { method: "POST", body }, { isWrite: true });
        break;
      }
      case "algolia_key_update": {
        requireConfirm(args, name);
        const key = ensureString(args.key, "key");
        const body = {};
        for (const k of ["acl", "description", "indexes", "validity", "queryParameters", "referers"]) if (args[k] !== undefined) body[k] = args[k];
        result = await alg(`/1/keys/${encodeURIComponent(key)}`, { method: "PUT", body }, { isWrite: true });
        break;
      }
      case "algolia_key_delete": {
        requireConfirm(args, name);
        const key = ensureString(args.key, "key");
        const tail = key.slice(-8);
        requireConfirmTarget(args, tail, name);
        result = await alg(`/1/keys/${encodeURIComponent(key)}`, { method: "DELETE" }, { isWrite: true });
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
process.stderr.write("algolia-search-mcp ready\n");
