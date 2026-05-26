#!/usr/bin/env node
// web-research-mcp: Production meta web research toolkit.
// Multi-source search (DDG/Wikipedia/HN/arXiv/GitHub/StackExchange), readability
// page fetch, canonical-URL dedup, tiered source grading, persistent SQLite
// cache, SSRF-safe outbound fetch, per-origin rate limiting.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { Readability } from "@mozilla/readability";
import { JSDOM } from "jsdom";
import * as cheerio from "cheerio";
import Database from "better-sqlite3";
import dns from "node:dns/promises";
import net from "node:net";
import { mkdirSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// ---------- Constants ----------

const USER_AGENT =
  "Mozilla/5.0 (compatible; WebResearchMCP/1.0; +https://example.com/bot)";

const CACHE_TTL_SEARCH_MS = 60 * 60 * 1000;        // 1 hr
const CACHE_TTL_PAGE_MS = 24 * 60 * 60 * 1000;      // 24 hr
const CACHE_TTL_ROBOTS_MS = 60 * 60 * 1000;         // 1 hr
const PER_ORIGIN_THROTTLE_MS = 500;
const FETCH_TIMEOUT_MS = 20_000;
const MAX_RESPONSE_BYTES = 5 * 1024 * 1024;         // 5 MB
const FETCH_BATCH_CONCURRENCY = 5;

const CACHE_DIR = join(homedir(), ".web-research-mcp");
const CACHE_DB_PATH = join(CACHE_DIR, "cache.db");

// Hostname blocklist — obvious metadata / loopback aliases.
const HOST_BLOCKLIST = new Set([
  "localhost",
  "ip6-localhost",
  "ip6-loopback",
  "metadata.google.internal",
  "metadata",
  "169.254.169.254",
]);

// Trusted publishers for T2 source grading.
const TRUSTED_T2_PUBLISHERS = new Set([
  "nytimes.com",
  "washingtonpost.com",
  "theguardian.com",
  "reuters.com",
  "apnews.com",
  "bloomberg.com",
  "theverge.com",
  "arstechnica.com",
  "wired.com",
  "techcrunch.com",
  "stackoverflow.com",
  "stackexchange.com",
  "ft.com",
  "economist.com",
  "bbc.com",
  "bbc.co.uk",
  "npr.org",
  "nature.com",
  "sciencemag.org",
  "ieee.org",
  "acm.org",
  "mozilla.org",
  "google.com",
  "microsoft.com",
  "apple.com",
  "amazon.com",
  "openai.com",
  "anthropic.com",
  "huggingface.co",
]);

// Well-known T1 domain suffixes / exact matches.
const T1_SUFFIXES = [".edu", ".gov", ".gov.uk", ".ac.uk", ".ac.jp"];
const T1_EXACT = new Set([
  "wikipedia.org",
  "arxiv.org",
  "rfc-editor.org",
  "ietf.org",
  "w3.org",
  "whatwg.org",
  "python.org",
  "nodejs.org",
  "docs.python.org",
  "developer.mozilla.org",
  "kernel.org",
]);

// ---------- Infra: cache + rate limiter ----------

mkdirSync(CACHE_DIR, { recursive: true });
const db = new Database(CACHE_DB_PATH);
db.pragma("journal_mode = WAL");
db.pragma("synchronous = NORMAL");
db.exec(`
  CREATE TABLE IF NOT EXISTS cache (
    key TEXT PRIMARY KEY,
    kind TEXT NOT NULL,
    body TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    expires_at INTEGER NOT NULL
  );
  CREATE INDEX IF NOT EXISTS idx_cache_expires ON cache(expires_at);
  CREATE INDEX IF NOT EXISTS idx_cache_kind ON cache(kind);
  CREATE TABLE IF NOT EXISTS cache_stats (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    hits INTEGER NOT NULL DEFAULT 0,
    misses INTEGER NOT NULL DEFAULT 0
  );
  INSERT OR IGNORE INTO cache_stats(id, hits, misses) VALUES (1, 0, 0);
`);

const stmtGet = db.prepare(
  "SELECT body, expires_at FROM cache WHERE key = ?"
);
const stmtPut = db.prepare(
  "INSERT OR REPLACE INTO cache(key, kind, body, created_at, expires_at) VALUES (?, ?, ?, ?, ?)"
);
const stmtDel = db.prepare("DELETE FROM cache WHERE key = ?");
const stmtDelByAge = db.prepare("DELETE FROM cache WHERE created_at < ?");
const stmtDelAll = db.prepare("DELETE FROM cache");
const stmtHit = db.prepare("UPDATE cache_stats SET hits = hits + 1 WHERE id = 1");
const stmtMiss = db.prepare(
  "UPDATE cache_stats SET misses = misses + 1 WHERE id = 1"
);
const stmtStats = db.prepare(
  "SELECT hits, misses FROM cache_stats WHERE id = 1"
);
const stmtSize = db.prepare("SELECT COUNT(*) AS n FROM cache");
const stmtOldest = db.prepare(
  "SELECT MIN(created_at) AS oldest FROM cache"
);

function cacheGet(key) {
  const row = stmtGet.get(key);
  if (!row) {
    stmtMiss.run();
    return null;
  }
  if (row.expires_at < Date.now()) {
    stmtDel.run(key);
    stmtMiss.run();
    return null;
  }
  stmtHit.run();
  try {
    return JSON.parse(row.body);
  } catch {
    stmtDel.run(key);
    return null;
  }
}

function cachePut(key, kind, value, ttlMs) {
  const now = Date.now();
  stmtPut.run(key, kind, JSON.stringify(value), now, now + ttlMs);
}

// Per-origin throttle: a Map<origin, nextAllowedTimestampMs>.
const originNextAllowed = new Map();
async function throttleOrigin(origin) {
  const now = Date.now();
  const next = originNextAllowed.get(origin) ?? 0;
  if (now < next) {
    await new Promise((r) => setTimeout(r, next - now));
  }
  originNextAllowed.set(origin, Math.max(now, next) + PER_ORIGIN_THROTTLE_MS);
}

// ---------- SSRF + URL helpers ----------

function isPrivateIPv4(ip) {
  const parts = ip.split(".").map(Number);
  if (parts.length !== 4 || parts.some((n) => Number.isNaN(n))) return false;
  const [a, b] = parts;
  if (a === 10) return true;
  if (a === 127) return true;
  if (a === 169 && b === 254) return true;
  if (a === 172 && b >= 16 && b <= 31) return true;
  if (a === 192 && b === 168) return true;
  if (a === 0) return true;
  if (a >= 224) return true; // multicast / reserved
  return false;
}

function isPrivateIPv6(ip) {
  const lower = ip.toLowerCase();
  if (lower === "::1" || lower === "::") return true;
  if (lower.startsWith("fe80:") || lower.startsWith("fe80::")) return true;
  // fc00::/7 unique-local
  if (/^f[cd][0-9a-f]{2}:/.test(lower)) return true;
  // ::ffff:a.b.c.d — IPv4-mapped, fall through to v4 check
  const m = lower.match(/^::ffff:(\d+\.\d+\.\d+\.\d+)$/);
  if (m) return isPrivateIPv4(m[1]);
  return false;
}

function validateParsedURL(urlStr) {
  let u;
  try {
    u = new URL(urlStr);
  } catch {
    throw new Error(`Invalid URL: ${urlStr}`);
  }
  if (u.protocol !== "http:" && u.protocol !== "https:") {
    throw new Error(`Rejected non-http(s) scheme: ${u.protocol}`);
  }
  const host = u.hostname.toLowerCase();
  if (!host) throw new Error(`Rejected empty hostname`);
  if (HOST_BLOCKLIST.has(host)) {
    throw new Error(`Blocked hostname: ${host}`);
  }
  if (host.endsWith(".localhost")) {
    throw new Error(`Blocked hostname: *.localhost`);
  }
  return u;
}

async function assertHostIsPublic(hostname) {
  // If literal IP, validate directly.
  if (net.isIP(hostname)) {
    if (net.isIPv4(hostname) && isPrivateIPv4(hostname)) {
      throw new Error(`Rejected private IPv4 literal: ${hostname}`);
    }
    if (net.isIPv6(hostname) && isPrivateIPv6(hostname)) {
      throw new Error(`Rejected private IPv6 literal: ${hostname}`);
    }
    return;
  }
  let addrs;
  try {
    addrs = await dns.lookup(hostname, { all: true });
  } catch (e) {
    throw new Error(`DNS lookup failed for ${hostname}: ${e.message ?? e}`);
  }
  for (const a of addrs) {
    if (a.family === 4 && isPrivateIPv4(a.address)) {
      throw new Error(
        `Rejected: ${hostname} resolves to private IPv4 ${a.address}`
      );
    }
    if (a.family === 6 && isPrivateIPv6(a.address)) {
      throw new Error(
        `Rejected: ${hostname} resolves to private IPv6 ${a.address}`
      );
    }
  }
}

function canonicalizeURL(urlStr) {
  let u;
  try {
    u = new URL(urlStr);
  } catch {
    return urlStr;
  }
  // Strip utm_*, gclid, fbclid.
  const toDrop = [];
  for (const k of u.searchParams.keys()) {
    if (
      k.toLowerCase().startsWith("utm_") ||
      k === "gclid" ||
      k === "fbclid" ||
      k === "mc_cid" ||
      k === "mc_eid" ||
      k === "ref" ||
      k === "ref_src"
    ) {
      toDrop.push(k);
    }
  }
  for (const k of toDrop) u.searchParams.delete(k);
  // Lowercase host.
  u.hostname = u.hostname.toLowerCase();
  // Drop fragment unless it's the only disambiguator (rare; skip keeping).
  u.hash = "";
  // Remove trailing slash for non-root paths.
  if (u.pathname.length > 1 && u.pathname.endsWith("/")) {
    u.pathname = u.pathname.replace(/\/+$/, "");
  }
  // Sort query params for stability.
  const sorted = [...u.searchParams.entries()].sort(([a], [b]) =>
    a.localeCompare(b)
  );
  u.search = "";
  for (const [k, v] of sorted) u.searchParams.append(k, v);
  return u.toString();
}

// ---------- Safe fetch (SSRF-guarded, throttled, size-capped) ----------

async function safeFetch(urlStr, { method = "GET", headers = {}, honorRobots = true } = {}) {
  const u = validateParsedURL(urlStr);
  await assertHostIsPublic(u.hostname);

  if (honorRobots && method === "GET") {
    const allowed = await robotsAllows(u);
    if (!allowed) {
      throw new Error(`Blocked by robots.txt: ${urlStr}`);
    }
  }

  await throttleOrigin(u.origin);

  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), FETCH_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(u.toString(), {
      method,
      redirect: "follow",
      headers: {
        "User-Agent": USER_AGENT,
        Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,application/json;q=0.8,*/*;q=0.5",
        "Accept-Language": "en-US,en;q=0.9",
        ...headers,
      },
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    throw new Error(`fetch(${urlStr}) failed: ${e.message ?? e}`);
  }
  clearTimeout(timer);

  // Post-redirect: re-validate final URL's host (SSRF via redirect).
  if (res.url && res.url !== u.toString()) {
    try {
      const finalU = validateParsedURL(res.url);
      await assertHostIsPublic(finalU.hostname);
    } catch (e) {
      throw new Error(`Post-redirect SSRF check failed: ${e.message ?? e}`);
    }
  }

  return res;
}

async function safeFetchText(urlStr, opts = {}) {
  const res = await safeFetch(urlStr, opts);
  if (!res.ok) {
    throw new Error(`HTTP ${res.status} for ${urlStr}`);
  }
  // Bounded read.
  const reader = res.body?.getReader();
  if (!reader) return await res.text();
  const chunks = [];
  let total = 0;
  while (true) {
    const { value, done } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > MAX_RESPONSE_BYTES) {
      try {
        reader.cancel();
      } catch {
        /* ignore */
      }
      throw new Error(
        `Response body exceeded ${MAX_RESPONSE_BYTES} bytes for ${urlStr}`
      );
    }
    chunks.push(value);
  }
  const buf = Buffer.concat(chunks.map((c) => Buffer.from(c)));
  return buf.toString("utf8");
}

// ---------- robots.txt ----------

async function robotsAllows(u) {
  const robotsUrl = `${u.origin}/robots.txt`;
  const cacheKey = `robots:${u.origin}`;
  let rules = cacheGet(cacheKey);
  if (!rules) {
    try {
      // Fetch robots WITHOUT recursing through robotsAllows.
      await throttleOrigin(u.origin);
      const ctl = new AbortController();
      const timer = setTimeout(() => ctl.abort(), FETCH_TIMEOUT_MS);
      let txt = "";
      try {
        const res = await fetch(robotsUrl, {
          headers: { "User-Agent": USER_AGENT },
          signal: ctl.signal,
        });
        if (res.ok) {
          txt = await res.text();
          if (txt.length > 256 * 1024) txt = txt.slice(0, 256 * 1024);
        }
      } catch {
        txt = "";
      } finally {
        clearTimeout(timer);
      }
      rules = parseRobotsForUserAgent(txt, "WebResearchMCP");
    } catch {
      rules = { disallow: [], allow: [] };
    }
    cachePut(cacheKey, "robots", rules, CACHE_TTL_ROBOTS_MS);
  }
  return !matchesAny(rules.disallow, u.pathname + u.search);
}

// Simple robots.txt parser: honour the most specific matching UA block,
// falling back to '*'. Only Disallow / Allow directives are interpreted.
function parseRobotsForUserAgent(text, ua) {
  if (!text) return { disallow: [], allow: [] };
  const lines = text.split(/\r?\n/).map((l) => l.replace(/#.*$/, "").trim());
  const blocks = []; // [{ uas: [...], disallow: [...], allow: [...] }]
  let current = null;
  let expectingUA = true;
  for (const line of lines) {
    if (!line) {
      if (current) {
        blocks.push(current);
        current = null;
      }
      expectingUA = true;
      continue;
    }
    const idx = line.indexOf(":");
    if (idx < 0) continue;
    const field = line.slice(0, idx).trim().toLowerCase();
    const value = line.slice(idx + 1).trim();
    if (field === "user-agent") {
      if (!current || !expectingUA) {
        current = { uas: [], disallow: [], allow: [] };
      }
      current.uas.push(value.toLowerCase());
      expectingUA = true;
    } else if (field === "disallow" || field === "allow") {
      if (!current) current = { uas: ["*"], disallow: [], allow: [] };
      expectingUA = false;
      if (value) current[field].push(value);
      else if (field === "disallow") {
        // Empty disallow means "allow all" — no rule added.
      }
    }
  }
  if (current) blocks.push(current);

  const uaLower = ua.toLowerCase();
  // Prefer an exact-or-substring UA match, else '*'.
  let chosen = blocks.find((b) =>
    b.uas.some((u) => u !== "*" && (uaLower.includes(u) || u.includes(uaLower)))
  );
  if (!chosen) chosen = blocks.find((b) => b.uas.includes("*"));
  return chosen ?? { disallow: [], allow: [] };
}

function matchesAny(patterns, path) {
  for (const p of patterns) {
    if (!p) continue;
    if (robotsPatternMatches(p, path)) return true;
  }
  return false;
}

// robots.txt path matching: '*' is wildcard, '$' anchors end-of-path.
function robotsPatternMatches(pattern, path) {
  const anchored = pattern.endsWith("$");
  const core = anchored ? pattern.slice(0, -1) : pattern;
  const parts = core.split("*").map((s) =>
    s.replace(/[.+?^${}()|[\]\\]/g, "\\$&")
  );
  const rx = new RegExp("^" + parts.join(".*") + (anchored ? "$" : ""));
  return rx.test(path);
}

// ---------- Readability ----------

function extractReadable(html, urlStr) {
  const dom = new JSDOM(html, { url: urlStr });
  const reader = new Readability(dom.window.document);
  const article = reader.parse();
  if (!article) return null;
  const md = htmlToMarkdown(article.content ?? "");
  const metaCanonical =
    dom.window.document.querySelector("link[rel='canonical']")?.href ?? null;
  const ogPublished =
    dom.window.document
      .querySelector("meta[property='article:published_time']")
      ?.getAttribute("content") ?? null;
  const lang = dom.window.document.documentElement?.lang ?? null;
  const wordCount = (article.textContent ?? "").split(/\s+/).filter(Boolean).length;
  return {
    title: article.title ?? null,
    byline: article.byline ?? null,
    excerpt: article.excerpt ?? null,
    siteName: article.siteName ?? null,
    lang: lang || null,
    content: md,
    publishedTime: ogPublished,
    canonicalUrl: metaCanonical ? canonicalizeURL(metaCanonical) : canonicalizeURL(urlStr),
    wordCount,
  };
}

// Minimal HTML -> Markdown for Readability output. Not a general converter.
function htmlToMarkdown(html) {
  const $ = cheerio.load(html, { decodeEntities: true });
  // Remove script/style.
  $("script, style, noscript, iframe").remove();
  const out = [];
  function walk(node) {
    for (const el of node) {
      if (el.type === "text") {
        out.push(el.data.replace(/\s+/g, " "));
        continue;
      }
      if (el.type !== "tag") continue;
      const tag = el.name;
      const inner = () => {
        const kids = $(el).contents().toArray();
        const buf = out.length;
        walk(kids);
        return out.splice(buf).join("");
      };
      switch (tag) {
        case "h1": out.push(`\n\n# ${inner().trim()}\n\n`); break;
        case "h2": out.push(`\n\n## ${inner().trim()}\n\n`); break;
        case "h3": out.push(`\n\n### ${inner().trim()}\n\n`); break;
        case "h4": out.push(`\n\n#### ${inner().trim()}\n\n`); break;
        case "h5": case "h6": out.push(`\n\n##### ${inner().trim()}\n\n`); break;
        case "p": out.push(`\n\n${inner().trim()}\n\n`); break;
        case "br": out.push("\n"); break;
        case "hr": out.push("\n\n---\n\n"); break;
        case "strong": case "b": out.push(`**${inner()}**`); break;
        case "em": case "i": out.push(`*${inner()}*`); break;
        case "code":
          if ($(el).parent().get(0)?.name === "pre") {
            out.push(inner());
          } else {
            out.push(`\`${inner()}\``);
          }
          break;
        case "pre": out.push(`\n\n\`\`\`\n${inner()}\n\`\`\`\n\n`); break;
        case "a": {
          const href = $(el).attr("href") ?? "";
          const text = inner().trim();
          if (href && text) out.push(`[${text}](${href})`);
          else out.push(text);
          break;
        }
        case "ul": case "ol": out.push(`\n${inner()}\n`); break;
        case "li": out.push(`- ${inner().trim()}\n`); break;
        case "blockquote": out.push(`\n> ${inner().trim()}\n`); break;
        case "img": {
          const src = $(el).attr("src") ?? "";
          const alt = $(el).attr("alt") ?? "";
          if (src) out.push(`![${alt}](${src})`);
          break;
        }
        default:
          out.push(inner());
      }
    }
  }
  walk($.root().contents().toArray());
  return out
    .join("")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

// ---------- Source grading ----------

function gradeHost(hostname, pathname = "") {
  const host = hostname.toLowerCase().replace(/^www\./, "");
  const reasons = [];

  // T1: arxiv, wikipedia, *.edu/*.gov, RFC-style, docs.*.
  if (T1_EXACT.has(host)) {
    reasons.push(`exact-match T1 domain: ${host}`);
    return { tier: "T1", reasons };
  }
  for (const suf of T1_SUFFIXES) {
    if (host.endsWith(suf)) {
      reasons.push(`suffix match T1: ${suf}`);
      return { tier: "T1", reasons };
    }
  }
  if (host === "github.com" && /\/(docs?|wiki)(\/|$)/i.test(pathname)) {
    reasons.push("github.com docs/wiki subpath");
    return { tier: "T1", reasons };
  }
  if (
    host.startsWith("docs.") ||
    host.includes(".docs.") ||
    host.endsWith(".readthedocs.io") ||
    /\/rfc\d+/.test(pathname) ||
    /\/specs?\//.test(pathname)
  ) {
    reasons.push("docs.* / readthedocs / RFC-style path");
    return { tier: "T1", reasons };
  }

  // T4: obvious SEO/listicle / AI-gen-looking.
  if (
    /top-\d+-.*-(in-)?20\d{2}/i.test(pathname) ||
    /\/best-\d+-/i.test(pathname) ||
    /ultimate-guide/i.test(pathname) ||
    /(?:^|-)seo(?:-|$)/i.test(host) ||
    /\/\d{4}\/\d{2}\/top-\d+/i.test(pathname)
  ) {
    reasons.push("SEO/listicle pattern in path");
    return { tier: "T4", reasons };
  }

  // T2: trusted publishers.
  if (TRUSTED_T2_PUBLISHERS.has(host)) {
    reasons.push(`trusted publisher: ${host}`);
    return { tier: "T2", reasons };
  }
  // Allow subdomains of trusted T2 publishers.
  for (const pub of TRUSTED_T2_PUBLISHERS) {
    if (host.endsWith("." + pub)) {
      reasons.push(`subdomain of trusted publisher: ${pub}`);
      return { tier: "T2", reasons };
    }
  }

  // T3: known user-gen platforms.
  if (
    host === "medium.com" ||
    host.endsWith(".medium.com") ||
    host.endsWith(".substack.com") ||
    host === "substack.com" ||
    host === "dev.to" ||
    host === "hashnode.dev" ||
    host.endsWith(".hashnode.dev") ||
    host === "news.ycombinator.com" ||
    /\.(wordpress|blogspot|tumblr)\.com$/.test(host) ||
    host === "reddit.com" ||
    host.endsWith(".reddit.com")
  ) {
    reasons.push(`user-gen / blog platform: ${host}`);
    return { tier: "T3", reasons };
  }

  // Default bucket.
  reasons.push("no tier match — default to T3");
  return { tier: "T3", reasons };
}

function gradeForSourceKey(sourceKey) {
  switch (sourceKey) {
    case "arxiv": return "T1";
    case "wiki": return "T1";
    case "hn": return "T2";
    case "stackexchange": return "T2";
    case "github": return "T2";
    case "ddg": return "T3";
    default: return "T3";
  }
}

// ---------- Source adapters ----------

async function searchDuckDuckGo(query, limit) {
  const u = `https://duckduckgo.com/html/?q=${encodeURIComponent(query)}`;
  const cacheKey = `search:ddg:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const html = await safeFetchText(u);
  const $ = cheerio.load(html);
  const results = [];
  $(".result").each((_, el) => {
    if (results.length >= limit) return;
    const a = $(el).find("a.result__a").first();
    const title = a.text().trim();
    let href = a.attr("href") ?? "";
    // DDG wraps links as /l/?uddg=<url>
    try {
      const hu = new URL(href, "https://duckduckgo.com/");
      const uddg = hu.searchParams.get("uddg");
      if (uddg) href = decodeURIComponent(uddg);
    } catch {
      /* ignore */
    }
    const snippet = $(el).find(".result__snippet").text().trim();
    if (!title || !href) return;
    if (!/^https?:/i.test(href)) return;
    results.push({
      title,
      url: href,
      snippet,
      source: "ddg",
      tier: "T3",
      publishedAt: null,
      score: 0,
    });
  });
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

async function searchWikipedia(query, limit) {
  const u = `https://en.wikipedia.org/w/api.php?action=query&list=search&srsearch=${encodeURIComponent(
    query
  )}&format=json&srlimit=${Math.min(limit, 25)}&srprop=snippet|timestamp`;
  const cacheKey = `search:wiki:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const text = await safeFetchText(u, { headers: { Accept: "application/json" } });
  const json = JSON.parse(text);
  const hits = json?.query?.search ?? [];
  const results = hits.slice(0, limit).map((h) => ({
    title: h.title,
    url: `https://en.wikipedia.org/wiki/${encodeURIComponent(h.title.replace(/ /g, "_"))}`,
    snippet: stripHtml(h.snippet ?? ""),
    source: "wiki",
    tier: "T1",
    publishedAt: h.timestamp ?? null,
    score: 0,
  }));
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

async function searchHN(query, limit, { recent = false } = {}) {
  const endpoint = recent ? "search_by_date" : "search";
  const u = `https://hn.algolia.com/api/v1/${endpoint}?query=${encodeURIComponent(
    query
  )}&hitsPerPage=${Math.min(limit, 50)}`;
  const cacheKey = `search:hn:${endpoint}:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const text = await safeFetchText(u, { headers: { Accept: "application/json" } });
  const json = JSON.parse(text);
  const hits = json?.hits ?? [];
  const results = hits
    .filter((h) => h.url || h.story_url)
    .slice(0, limit)
    .map((h) => ({
      title: h.title ?? h.story_title ?? "",
      url: h.url ?? h.story_url,
      snippet: h.comment_text ? stripHtml(h.comment_text).slice(0, 240) : "",
      source: "hn",
      tier: "T2",
      publishedAt: h.created_at ?? null,
      score: (h.points ?? 0) / 100,
    }));
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

async function searchArxiv(query, limit) {
  const u = `https://export.arxiv.org/api/query?search_query=${encodeURIComponent(
    "all:" + query
  )}&start=0&max_results=${Math.min(limit, 25)}`;
  const cacheKey = `search:arxiv:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const xml = await safeFetchText(u, { headers: { Accept: "application/atom+xml" } });
  const $ = cheerio.load(xml, { xmlMode: true });
  const results = [];
  $("entry").each((_, el) => {
    if (results.length >= limit) return;
    const title = $(el).find("title").first().text().trim().replace(/\s+/g, " ");
    const summary = $(el).find("summary").first().text().trim().replace(/\s+/g, " ");
    const published = $(el).find("published").first().text().trim() || null;
    let link = "";
    $(el).find("link").each((__, lnk) => {
      if (link) return;
      const rel = $(lnk).attr("rel");
      if (!rel || rel === "alternate") link = $(lnk).attr("href") ?? "";
    });
    if (!title || !link) return;
    results.push({
      title,
      url: link,
      snippet: summary.slice(0, 280),
      source: "arxiv",
      tier: "T1",
      publishedAt: published,
      score: 0,
    });
  });
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

async function searchGitHub(query, limit) {
  const u = `https://api.github.com/search/repositories?q=${encodeURIComponent(
    query
  )}&per_page=${Math.min(limit, 30)}`;
  const cacheKey = `search:github:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const text = await safeFetchText(u, {
    headers: { Accept: "application/vnd.github+json" },
  });
  const json = JSON.parse(text);
  const items = json?.items ?? [];
  const results = items.slice(0, limit).map((i) => ({
    title: i.full_name,
    url: i.html_url,
    snippet:
      (i.description ?? "") +
      (i.stargazers_count != null ? ` (★${i.stargazers_count})` : ""),
    source: "github",
    tier: "T2",
    publishedAt: i.updated_at ?? i.pushed_at ?? null,
    score: Math.log10((i.stargazers_count ?? 0) + 1),
  }));
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

async function searchStackExchange(query, limit) {
  const u = `https://api.stackexchange.com/2.3/search/advanced?order=desc&sort=relevance&q=${encodeURIComponent(
    query
  )}&site=stackoverflow&pagesize=${Math.min(limit, 30)}`;
  const cacheKey = `search:stackexchange:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const text = await safeFetchText(u, { headers: { Accept: "application/json" } });
  const json = JSON.parse(text);
  const items = json?.items ?? [];
  const results = items.slice(0, limit).map((i) => ({
    title: stripHtml(i.title ?? ""),
    url: i.link,
    snippet: `score=${i.score ?? 0}, answers=${i.answer_count ?? 0}, accepted=${
      i.is_answered ? "yes" : "no"
    }`,
    source: "stackexchange",
    tier: "T2",
    publishedAt: i.creation_date
      ? new Date(i.creation_date * 1000).toISOString()
      : null,
    score: (i.score ?? 0) / 10,
  }));
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

async function searchGoogleNewsRSS(query, limit) {
  const u = `https://news.google.com/rss/search?q=${encodeURIComponent(
    query
  )}&hl=en-US&gl=US&ceid=US:en`;
  const cacheKey = `search:gnews:${query}:${limit}`;
  const cached = cacheGet(cacheKey);
  if (cached) return cached;
  const xml = await safeFetchText(u, { headers: { Accept: "application/rss+xml" } });
  const $ = cheerio.load(xml, { xmlMode: true });
  const results = [];
  $("item").each((_, el) => {
    if (results.length >= limit) return;
    const title = $(el).find("title").first().text().trim();
    const link = $(el).find("link").first().text().trim();
    const pub = $(el).find("pubDate").first().text().trim() || null;
    const desc = stripHtml($(el).find("description").first().text().trim());
    if (!title || !link) return;
    results.push({
      title,
      url: link,
      snippet: desc.slice(0, 240),
      source: "gnews",
      tier: "T3",
      publishedAt: pub,
      score: 0,
    });
  });
  cachePut(cacheKey, "search", results, CACHE_TTL_SEARCH_MS);
  return results;
}

function stripHtml(s) {
  if (!s) return "";
  return s.replace(/<[^>]*>/g, "").replace(/&nbsp;/g, " ").replace(/\s+/g, " ").trim();
}

// ---------- Dedup merge ----------

function mergeAndDedup(all, limit) {
  const seen = new Map();
  for (const r of all) {
    const key = canonicalizeURL(r.url);
    const tierRank = { T1: 0, T2: 1, T3: 2, T4: 3 }[r.tier] ?? 2;
    const prior = seen.get(key);
    if (!prior) {
      seen.set(key, { ...r, url: key });
      continue;
    }
    const priorRank = { T1: 0, T2: 1, T3: 2, T4: 3 }[prior.tier] ?? 2;
    if (
      tierRank < priorRank ||
      (tierRank === priorRank && (r.score ?? 0) > (prior.score ?? 0))
    ) {
      seen.set(key, { ...r, url: key });
    }
  }
  const rank = (x) =>
    ({ T1: 0, T2: 1, T3: 2, T4: 3 }[x.tier] ?? 2) - (x.score ?? 0) * 0.01;
  return [...seen.values()].sort((a, b) => rank(a) - rank(b)).slice(0, limit);
}

// ---------- Contradiction check ----------

const NEGATION_WORDS = new Set([
  "not",
  "no",
  "never",
  "none",
  "cannot",
  "can't",
  "doesn't",
  "don't",
  "didn't",
  "won't",
  "wouldn't",
  "isn't",
  "aren't",
  "wasn't",
  "weren't",
  "hasn't",
  "haven't",
  "hadn't",
  "without",
]);

function normalizeClaim(claim) {
  const tokens = claim
    .toLowerCase()
    .replace(/[^a-z0-9\s'-]/g, " ")
    .split(/\s+/)
    .filter(Boolean);
  const stop = new Set([
    "a", "an", "the", "is", "are", "was", "were", "be", "been", "being",
    "to", "of", "in", "on", "at", "by", "for", "with", "as", "from",
    "it", "this", "that", "these", "those", "and", "or", "but",
  ]);
  const hasNeg = tokens.some((t) => NEGATION_WORDS.has(t));
  const content = tokens.filter((t) => !stop.has(t) && !NEGATION_WORDS.has(t));
  return { key: content.sort().join(" "), hasNeg, tokens };
}

function claimContradictions(pairs) {
  const byKey = new Map();
  for (const p of pairs) {
    const n = normalizeClaim(p.claim ?? "");
    if (!n.key) continue;
    const bucket = byKey.get(n.key) ?? [];
    bucket.push({ ...p, _neg: n.hasNeg });
    byKey.set(n.key, bucket);
  }
  const conflicts = [];
  for (const [key, bucket] of byKey) {
    const pos = bucket.filter((x) => !x._neg);
    const neg = bucket.filter((x) => x._neg);
    if (pos.length > 0 && neg.length > 0) {
      conflicts.push({
        keyTokens: key,
        positive: pos.map((x) => ({ claim: x.claim, source_url: x.source_url })),
        negative: neg.map((x) => ({ claim: x.claim, source_url: x.source_url })),
      });
    }
  }
  return conflicts;
}

// ---------- Wave planner ----------

function buildResearchWave(question) {
  const q = question.trim().replace(/[?.]+$/, "");
  return [
    `${q} overview`,
    `${q} explained`,
    `${q} vs alternatives`,
    `${q} benchmark`,
    `${q} criticism`,
    `${q} 2025`,
    `${q} tutorial`,
    `${q} specification`,
  ];
}

// ---------- Metadata fetch ----------

async function fetchMetadata(urlStr) {
  const html = await safeFetchText(urlStr);
  const $ = cheerio.load(html);
  const getMeta = (sel) =>
    ($(sel).attr("content") ?? "").trim() || null;
  const feeds = [];
  $("link[rel='alternate']").each((_, el) => {
    const type = $(el).attr("type") ?? "";
    if (/application\/(rss|atom)\+xml/i.test(type)) {
      feeds.push({
        href: $(el).attr("href") ?? "",
        title: $(el).attr("title") ?? null,
        type,
      });
    }
  });
  return {
    url: urlStr,
    canonical:
      $("link[rel='canonical']").attr("href") ?? canonicalizeURL(urlStr),
    title: $("title").first().text().trim() || null,
    description:
      getMeta("meta[name='description']") ||
      getMeta("meta[property='og:description']"),
    ogTitle: getMeta("meta[property='og:title']"),
    ogImage: getMeta("meta[property='og:image']"),
    ogSiteName: getMeta("meta[property='og:site_name']"),
    ogType: getMeta("meta[property='og:type']"),
    lang: $("html").attr("lang") ?? null,
    feeds,
  };
}

// ---------- Concurrency limiter ----------

async function parallelLimit(items, limit, worker) {
  const out = new Array(items.length);
  let idx = 0;
  async function next() {
    while (true) {
      const i = idx++;
      if (i >= items.length) return;
      try {
        out[i] = { ok: true, value: await worker(items[i], i) };
      } catch (e) {
        out[i] = { ok: false, error: e?.message ?? String(e) };
      }
    }
  }
  const workers = Array.from({ length: Math.min(limit, items.length) }, next);
  await Promise.all(workers);
  return out;
}

// ---------- Tools ----------

const ALL_SOURCES = ["ddg", "wiki", "hn", "arxiv", "github", "stackexchange"];

const TOOLS = [
  {
    name: "web_search",
    description:
      "Multi-source web search across DuckDuckGo, Wikipedia, Hacker News, arXiv, GitHub, and StackExchange. Dedupes by canonical URL, merges with source-tier labels (T1 academic/official, T2 reputable publishers, T3 generic). Cached 1 hr.",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        sources: {
          type: "array",
          items: {
            type: "string",
            enum: ALL_SOURCES,
          },
        },
        limit: { type: "number", default: 15 },
        perSourceLimit: { type: "number", default: 8 },
      },
    },
  },
  {
    name: "web_search_news",
    description:
      "Recency-weighted news search: DuckDuckGo + HN newest + Google News RSS. Sorted by publish date descending.",
    inputSchema: {
      type: "object",
      required: ["query"],
      properties: {
        query: { type: "string" },
        limit: { type: "number", default: 15 },
      },
    },
  },
  {
    name: "web_fetch",
    description:
      "Fetch a URL, extract via Mozilla Readability, return markdown + metadata (title, byline, excerpt, siteName, publishedTime, lang, wordCount, canonicalUrl). Honours robots.txt (cached 1 hr). Cached 24 hr.",
    inputSchema: {
      type: "object",
      required: ["url"],
      properties: {
        url: { type: "string" },
        skipCache: { type: "boolean", default: false },
      },
    },
  },
  {
    name: "web_fetch_batch",
    description:
      "Fetch up to N URLs in parallel (concurrency capped at 5), Readability each. Returns one record per input URL with ok/error flag.",
    inputSchema: {
      type: "object",
      required: ["urls"],
      properties: {
        urls: { type: "array", items: { type: "string" }, maxItems: 20 },
      },
    },
  },
  {
    name: "web_fetch_metadata",
    description:
      "Lightweight metadata-only fetch: title, description, og:*, canonical URL, RSS/Atom feed links. No full-body extraction.",
    inputSchema: {
      type: "object",
      required: ["url"],
      properties: { url: { type: "string" } },
    },
  },
  {
    name: "web_search_wave",
    description:
      "Research-wave query planner. Given a high-level research question, returns 5-7 sub-queries via heuristic expansion (overview, vs-alternatives, benchmark, criticism, 2025, tutorial, specification). Does NOT execute — caller chains into web_search.",
    inputSchema: {
      type: "object",
      required: ["question"],
      properties: { question: { type: "string" } },
    },
  },
  {
    name: "web_contradiction_check",
    description:
      "Given a list of {claim, source_url} pairs, flag claim-keys that appear with conflicting polarity. Heuristic only: splits claims into content-tokens, detects negation words ('not', 'never', 'doesn't', etc.), groups by sorted content-token key. NOT semantic analysis — surface-level polarity only.",
    inputSchema: {
      type: "object",
      required: ["pairs"],
      properties: {
        pairs: {
          type: "array",
          items: {
            type: "object",
            required: ["claim", "source_url"],
            properties: {
              claim: { type: "string" },
              source_url: { type: "string" },
            },
          },
        },
      },
    },
  },
  {
    name: "web_source_grade",
    description:
      "Grade a URL's source quality: T1 (academic/official/docs/RFC/edu/gov/arxiv/wikipedia), T2 (trusted publishers — NYT, Reuters, Bloomberg, Stack Overflow, major tech vendors), T3 (user-gen — Medium, Substack, blogs, forums), T4 (obvious SEO/listicle/AI-gen-looking). Returns grade + reasons list.",
    inputSchema: {
      type: "object",
      required: ["url"],
      properties: { url: { type: "string" } },
    },
  },
  {
    name: "web_cache_stats",
    description:
      "Persistent cache statistics: total entries, hit rate, oldest entry timestamp, DB path. Search results cached 1 hr, fetched pages 24 hr, robots 1 hr.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "web_cache_clear",
    description:
      "Clear the cache. mode='all' wipes everything; mode='older_than_ms' with ageMs=N drops entries created more than N ms ago.",
    inputSchema: {
      type: "object",
      properties: {
        mode: { type: "string", enum: ["all", "older_than_ms"], default: "all" },
        ageMs: { type: "number" },
      },
    },
  },
];

// ---------- Helpers ----------

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

function limitPositiveInt(n, fallback, max = 50) {
  if (typeof n !== "number" || !Number.isFinite(n) || n <= 0) return fallback;
  return Math.min(Math.floor(n), max);
}

// ---------- Dispatcher ----------

const server = new Server(
  { name: "web-research-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "web_search": {
        if (!args.query || typeof args.query !== "string") {
          return errText("query (string) is required");
        }
        const limit = limitPositiveInt(args.limit, 15, 50);
        const perSourceLimit = limitPositiveInt(args.perSourceLimit, 8, 25);
        const sourcesRaw = Array.isArray(args.sources) && args.sources.length
          ? args.sources
          : ALL_SOURCES;
        const sources = sourcesRaw.filter((s) => ALL_SOURCES.includes(s));
        if (sources.length === 0) return errText("No valid sources specified");

        const adapters = {
          ddg: searchDuckDuckGo,
          wiki: searchWikipedia,
          hn: (q, l) => searchHN(q, l),
          arxiv: searchArxiv,
          github: searchGitHub,
          stackexchange: searchStackExchange,
        };

        const settled = await Promise.allSettled(
          sources.map((s) => adapters[s](args.query, perSourceLimit))
        );
        const perSourceErrors = {};
        const all = [];
        settled.forEach((r, i) => {
          const src = sources[i];
          if (r.status === "fulfilled") {
            all.push(...r.value);
          } else {
            perSourceErrors[src] = r.reason?.message ?? String(r.reason);
          }
        });
        const merged = mergeAndDedup(all, limit);
        return {
          content: [
            argText({
              query: args.query,
              sources,
              totalRaw: all.length,
              returned: merged.length,
              results: merged,
              errors: perSourceErrors,
            }),
          ],
        };
      }

      case "web_search_news": {
        if (!args.query || typeof args.query !== "string") {
          return errText("query (string) is required");
        }
        const limit = limitPositiveInt(args.limit, 15, 50);
        const settled = await Promise.allSettled([
          searchDuckDuckGo(args.query + " news", Math.min(limit, 20)),
          searchHN(args.query, Math.min(limit, 20), { recent: true }),
          searchGoogleNewsRSS(args.query, Math.min(limit, 20)),
        ]);
        const all = [];
        const errors = {};
        const names = ["ddg", "hn", "gnews"];
        settled.forEach((r, i) => {
          if (r.status === "fulfilled") all.push(...r.value);
          else errors[names[i]] = r.reason?.message ?? String(r.reason);
        });
        const deduped = mergeAndDedup(all, limit * 2);
        const withDate = deduped
          .map((r) => ({
            ...r,
            _t: r.publishedAt ? Date.parse(r.publishedAt) || 0 : 0,
          }))
          .sort((a, b) => b._t - a._t)
          .slice(0, limit)
          .map(({ _t, ...rest }) => rest);
        return {
          content: [
            argText({
              query: args.query,
              returned: withDate.length,
              results: withDate,
              errors,
            }),
          ],
        };
      }

      case "web_fetch": {
        if (!args.url || typeof args.url !== "string") {
          return errText("url (string) is required");
        }
        const canonical = canonicalizeURL(args.url);
        const cacheKey = `page:${canonical}`;
        if (!args.skipCache) {
          const hit = cacheGet(cacheKey);
          if (hit) {
            return { content: [argText({ ...hit, _cache: "hit" })] };
          }
        }
        const html = await safeFetchText(args.url);
        const extracted = extractReadable(html, args.url);
        if (!extracted) return errText(`Readability could not extract ${args.url}`);
        const payload = { ...extracted, requestedUrl: args.url };
        cachePut(cacheKey, "page", payload, CACHE_TTL_PAGE_MS);
        return { content: [argText({ ...payload, _cache: "miss" })] };
      }

      case "web_fetch_batch": {
        if (!Array.isArray(args.urls) || args.urls.length === 0) {
          return errText("urls (non-empty array) required");
        }
        if (args.urls.length > 20) return errText("urls cap is 20");
        const results = await parallelLimit(
          args.urls,
          FETCH_BATCH_CONCURRENCY,
          async (u) => {
            const canonical = canonicalizeURL(u);
            const cacheKey = `page:${canonical}`;
            const hit = cacheGet(cacheKey);
            if (hit) return { ...hit, _cache: "hit" };
            const html = await safeFetchText(u);
            const ext = extractReadable(html, u);
            if (!ext) throw new Error("Readability extraction failed");
            cachePut(cacheKey, "page", ext, CACHE_TTL_PAGE_MS);
            return { ...ext, _cache: "miss" };
          }
        );
        const out = results.map((r, i) =>
          r.ok
            ? { url: args.urls[i], ok: true, ...r.value }
            : { url: args.urls[i], ok: false, error: r.error }
        );
        return {
          content: [
            argText({
              total: args.urls.length,
              succeeded: out.filter((x) => x.ok).length,
              results: out,
            }),
          ],
        };
      }

      case "web_fetch_metadata": {
        if (!args.url || typeof args.url !== "string") {
          return errText("url (string) is required");
        }
        const meta = await fetchMetadata(args.url);
        return { content: [argText(meta)] };
      }

      case "web_search_wave": {
        if (!args.question || typeof args.question !== "string") {
          return errText("question (string) is required");
        }
        const wave = buildResearchWave(args.question);
        return {
          content: [
            argText({
              question: args.question,
              subQueries: wave,
              suggestedUsage:
                "For each sub-query, call web_search, merge unique URLs, then web_fetch_batch the top N, then web_contradiction_check the extracted claims.",
            }),
          ],
        };
      }

      case "web_contradiction_check": {
        if (!Array.isArray(args.pairs)) {
          return errText("pairs (array) is required");
        }
        const conflicts = claimContradictions(args.pairs);
        return {
          content: [
            argText({
              inputCount: args.pairs.length,
              conflictCount: conflicts.length,
              heuristicNote:
                "Surface-level polarity only. Content-token key match with negation-word detection. NOT semantic NLI.",
              conflicts,
            }),
          ],
        };
      }

      case "web_source_grade": {
        if (!args.url || typeof args.url !== "string") {
          return errText("url (string) is required");
        }
        let u;
        try {
          u = new URL(args.url);
        } catch {
          return errText(`Invalid URL: ${args.url}`);
        }
        const graded = gradeHost(u.hostname, u.pathname);
        return {
          content: [
            argText({
              url: args.url,
              host: u.hostname,
              grade: graded.tier,
              reasons: graded.reasons,
            }),
          ],
        };
      }

      case "web_cache_stats": {
        const { hits, misses } = stmtStats.get();
        const { n } = stmtSize.get();
        const { oldest } = stmtOldest.get() ?? { oldest: null };
        const total = hits + misses;
        return {
          content: [
            argText({
              dbPath: CACHE_DB_PATH,
              entries: n,
              hits,
              misses,
              hitRate: total > 0 ? hits / total : 0,
              oldestEntryAt: oldest ? new Date(oldest).toISOString() : null,
              ttls: {
                searchMs: CACHE_TTL_SEARCH_MS,
                pageMs: CACHE_TTL_PAGE_MS,
                robotsMs: CACHE_TTL_ROBOTS_MS,
              },
            }),
          ],
        };
      }

      case "web_cache_clear": {
        const mode = args.mode ?? "all";
        if (mode === "all") {
          const before = stmtSize.get().n;
          stmtDelAll.run();
          return { content: [argText({ cleared: before, mode })] };
        } else if (mode === "older_than_ms") {
          const age = Number(args.ageMs);
          if (!Number.isFinite(age) || age <= 0) {
            return errText("ageMs must be a positive number");
          }
          const cutoff = Date.now() - age;
          const info = stmtDelByAge.run(cutoff);
          return {
            content: [argText({ cleared: info.changes, cutoffMs: cutoff, mode })],
          };
        }
        return errText(`Unknown mode: ${mode}`);
      }

      default:
        return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
