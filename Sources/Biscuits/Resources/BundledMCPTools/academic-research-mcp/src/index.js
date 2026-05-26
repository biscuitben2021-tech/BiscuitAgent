#!/usr/bin/env node
// academic-research-mcp
// OpenAlex / CrossRef / ArXiv / PubMed / Europe PMC search, citation graphs,
// BibTeX / APA formatting, PRISMA scaffolding.
// No API keys. Public endpoints only. 5 MB response cap, 30s timeout.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import dns from "node:dns/promises";

// -----------------------------------------------------------------------------
// Configuration (ephemeral)
// -----------------------------------------------------------------------------
const config = {
  mailto: null,
  user_agent: "academic-research-mcp/1.0",
};

const ALLOWED_HOSTS = new Set([
  "api.openalex.org",
  "api.crossref.org",
  "export.arxiv.org",
  "eutils.ncbi.nlm.nih.gov",
  "www.ebi.ac.uk",
]);

const MAX_BYTES = 5 * 1024 * 1024;
const TIMEOUT_MS = 30_000;

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------
function argText(a) {
  return { content: [{ type: "text", text: typeof a === "string" ? a : JSON.stringify(a, null, 2) }] };
}
function errText(msg) {
  return { content: [{ type: "text", text: `ERROR: ${String(msg).replace(/Bearer [^\s]+/g, "Bearer ***").slice(0, 1000)}` }], isError: true };
}

function isPrivateIP(ip) {
  if (!ip) return false;
  if (ip === "127.0.0.1" || ip === "::1" || ip.startsWith("fe80:") || ip.startsWith("fc") || ip.startsWith("fd")) return true;
  const parts = ip.split(".").map(Number);
  if (parts.length !== 4 || parts.some((p) => Number.isNaN(p))) return false;
  if (parts[0] === 10) return true;
  if (parts[0] === 172 && parts[1] >= 16 && parts[1] <= 31) return true;
  if (parts[0] === 192 && parts[1] === 168) return true;
  if (parts[0] === 169 && parts[1] === 254) return true;
  if (parts[0] === 100 && parts[1] >= 64 && parts[1] <= 127) return true;
  return false;
}

async function validateHost(urlStr) {
  const u = new URL(urlStr);
  if (u.protocol !== "https:") throw new Error("only https:// is allowed");
  if (!ALLOWED_HOSTS.has(u.hostname)) throw new Error(`host not allowed: ${u.hostname}`);
  try {
    const recs = await dns.lookup(u.hostname, { all: true });
    for (const r of recs) {
      if (isPrivateIP(r.address)) throw new Error(`host resolves to private IP: ${r.address}`);
    }
  } catch (e) {
    if (String(e.message).includes("private IP")) throw e;
    // DNS errors: allow fetch() to surface the real problem.
  }
}

async function httpGet(urlStr, headers = {}) {
  await validateHost(urlStr);
  const controller = new AbortController();
  const t = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const res = await fetch(urlStr, {
      headers: {
        "User-Agent": config.user_agent,
        "Accept": headers.Accept || "application/json",
        ...headers,
      },
      signal: controller.signal,
    });
    if (!res.ok) {
      const bodyPreview = (await res.text()).slice(0, 500);
      throw new Error(`HTTP ${res.status}: ${bodyPreview}`);
    }
    const reader = res.body.getReader();
    const chunks = [];
    let total = 0;
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      total += value.length;
      if (total > MAX_BYTES) throw new Error(`response exceeds ${MAX_BYTES} bytes`);
      chunks.push(value);
    }
    const buf = new Uint8Array(total);
    let off = 0;
    for (const c of chunks) {
      buf.set(c, off);
      off += c.length;
    }
    return new TextDecoder().decode(buf);
  } finally {
    clearTimeout(t);
  }
}

async function httpGetJSON(urlStr, headers = {}) {
  const body = await httpGet(urlStr, { Accept: "application/json", ...headers });
  return JSON.parse(body);
}

function normalizeDOI(input) {
  if (!input) return null;
  let s = String(input).trim();
  s = s.replace(/^https?:\/\/(dx\.)?doi\.org\//i, "");
  s = s.replace(/^doi:/i, "");
  return s.toLowerCase();
}

function openAlexIDToURL(id) {
  if (!id) return null;
  const s = String(id).trim();
  if (s.startsWith("https://openalex.org/")) return s;
  if (/^W\d+$/.test(s)) return `https://openalex.org/${s}`;
  const doi = normalizeDOI(s);
  if (doi && doi.includes("/")) return `https://doi.org/${doi}`;
  return s;
}

// Title-similarity clustering for dedup.
function titleKey(title) {
  if (!title) return "";
  return String(title)
    .toLowerCase()
    .replace(/[^a-z0-9\s]/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .split(" ")
    .slice(0, 10)
    .join(" ");
}

// -----------------------------------------------------------------------------
// Per-database search
// -----------------------------------------------------------------------------
async function searchOpenAlex({ query, year_from, year_to, topic, venue_id, author_id, open_access, limit = 25, cursor }) {
  const base = new URL("https://api.openalex.org/works");
  if (query) base.searchParams.set("search", query);
  const filters = [];
  if (year_from) filters.push(`from_publication_date:${year_from}-01-01`);
  if (year_to) filters.push(`to_publication_date:${year_to}-12-31`);
  if (topic) filters.push(`concepts.id:${topic}`);
  if (venue_id) filters.push(`primary_location.source.id:${venue_id}`);
  if (author_id) filters.push(`author.id:${author_id}`);
  if (open_access === true) filters.push("is_oa:true");
  if (filters.length > 0) base.searchParams.set("filter", filters.join(","));
  base.searchParams.set("per-page", String(Math.min(limit, 200)));
  if (cursor) base.searchParams.set("cursor", cursor);
  if (config.mailto) base.searchParams.set("mailto", config.mailto);
  const j = await httpGetJSON(base.toString());
  return {
    database: "openalex",
    count: j.meta?.count ?? (j.results || []).length,
    next_cursor: j.meta?.next_cursor ?? null,
    results: (j.results || []).map(mapOpenAlexWork),
  };
}

function mapOpenAlexWork(w) {
  if (!w) return null;
  const authorships = Array.isArray(w.authorships) ? w.authorships : [];
  return {
    id: w.id,
    doi: w.doi ? normalizeDOI(w.doi) : null,
    title: w.title || w.display_name,
    year: w.publication_year,
    date: w.publication_date,
    venue: w.primary_location?.source?.display_name || null,
    venue_id: w.primary_location?.source?.id || null,
    authors: authorships.slice(0, 20).map((a) => ({
      name: a.author?.display_name,
      id: a.author?.id,
      affiliation: (a.institutions || [])[0]?.display_name || null,
    })),
    cited_by_count: w.cited_by_count ?? 0,
    type: w.type,
    is_oa: w.open_access?.is_oa ?? false,
    oa_url: w.open_access?.oa_url || null,
    abstract: invertOpenAlexAbstract(w.abstract_inverted_index),
    concepts: (w.concepts || []).slice(0, 6).map((c) => ({ id: c.id, name: c.display_name, score: c.score })),
  };
}
function invertOpenAlexAbstract(inv) {
  if (!inv || typeof inv !== "object") return null;
  const positions = [];
  for (const [word, idxs] of Object.entries(inv)) {
    for (const i of idxs) positions.push([i, word]);
  }
  positions.sort((a, b) => a[0] - b[0]);
  const joined = positions.map((p) => p[1]).join(" ");
  return joined.slice(0, 2500);
}

async function searchCrossRef({ query, year_from, year_to, type, limit = 25, cursor }) {
  const base = new URL("https://api.crossref.org/works");
  if (query) base.searchParams.set("query", query);
  base.searchParams.set("rows", String(Math.min(limit, 100)));
  const filters = [];
  if (year_from) filters.push(`from-pub-date:${year_from}`);
  if (year_to) filters.push(`until-pub-date:${year_to}`);
  if (type) filters.push(`type:${type}`);
  if (filters.length > 0) base.searchParams.set("filter", filters.join(","));
  if (cursor) base.searchParams.set("cursor", cursor);
  if (config.mailto) base.searchParams.set("mailto", config.mailto);
  const j = await httpGetJSON(base.toString());
  const items = j.message?.items || [];
  return {
    database: "crossref",
    count: j.message?.["total-results"] ?? items.length,
    next_cursor: j.message?.["next-cursor"] ?? null,
    results: items.map(mapCrossRefItem),
  };
}

function mapCrossRefItem(it) {
  const year = it.issued?.["date-parts"]?.[0]?.[0] || null;
  return {
    id: it.DOI ? `doi:${it.DOI}` : null,
    doi: it.DOI ? normalizeDOI(it.DOI) : null,
    title: Array.isArray(it.title) ? it.title.join(" ") : it.title,
    year,
    venue: Array.isArray(it["container-title"]) ? it["container-title"][0] : it["container-title"],
    publisher: it.publisher,
    authors: (it.author || []).slice(0, 20).map((a) => ({
      name: [a.given, a.family].filter(Boolean).join(" "),
      orcid: a.ORCID || null,
    })),
    type: it.type,
    is_referenced_by_count: it["is-referenced-by-count"] ?? null,
    references_count: (it.reference || []).length,
  };
}

async function searchArxiv({ query, categories, limit = 25 }) {
  const base = new URL("https://export.arxiv.org/api/query");
  let searchQuery = query || "";
  if (categories && categories.length > 0) {
    searchQuery = [searchQuery, `cat:(${categories.join(" OR ")})`].filter(Boolean).join(" AND ");
  }
  base.searchParams.set("search_query", searchQuery || "all");
  base.searchParams.set("max_results", String(Math.min(limit, 100)));
  base.searchParams.set("sortBy", "relevance");
  const xml = await httpGet(base.toString(), { Accept: "application/atom+xml" });
  return { database: "arxiv", results: parseArxivXML(xml) };
}

function parseArxivXML(xml) {
  const out = [];
  const entryRe = /<entry>([\s\S]*?)<\/entry>/g;
  let m;
  while ((m = entryRe.exec(xml)) !== null) {
    const e = m[1];
    const pick = (tag) => {
      const r = new RegExp(`<${tag}[^>]*>([\\s\\S]*?)<\\/${tag}>`);
      const mm = r.exec(e);
      return mm ? mm[1].trim().replace(/\s+/g, " ") : null;
    };
    const authors = [];
    const authorRe = /<author>\s*<name>([^<]+)<\/name>/g;
    let am;
    while ((am = authorRe.exec(e)) !== null) authors.push({ name: am[1].trim() });
    const idLink = pick("id");
    const doiMatch = /<arxiv:doi[^>]*>([^<]+)<\/arxiv:doi>/.exec(e);
    out.push({
      id: idLink,
      arxiv_id: idLink ? idLink.split("/abs/")[1] : null,
      doi: doiMatch ? normalizeDOI(doiMatch[1]) : null,
      title: pick("title"),
      abstract: pick("summary"),
      year: (pick("published") || "").slice(0, 4) || null,
      authors,
      pdf_url: idLink ? idLink.replace("/abs/", "/pdf/") + ".pdf" : null,
    });
  }
  return out;
}

async function searchPubMed({ query, year_from, year_to, limit = 25 }) {
  const searchBase = new URL("https://eutils.ncbi.nlm.nih.gov/entrez/eutils/esearch.fcgi");
  searchBase.searchParams.set("db", "pubmed");
  let term = query || "";
  if (year_from || year_to) {
    const lo = year_from || 1900;
    const hi = year_to || new Date().getFullYear();
    term = term ? `(${term}) AND (${lo}:${hi}[dp])` : `${lo}:${hi}[dp]`;
  }
  searchBase.searchParams.set("term", term);
  searchBase.searchParams.set("retmode", "json");
  searchBase.searchParams.set("retmax", String(Math.min(limit, 100)));
  if (config.mailto) searchBase.searchParams.set("email", config.mailto);
  const search = await httpGetJSON(searchBase.toString());
  const ids = search.esearchresult?.idlist || [];
  if (ids.length === 0) return { database: "pubmed", count: 0, results: [] };
  const sumBase = new URL("https://eutils.ncbi.nlm.nih.gov/entrez/eutils/esummary.fcgi");
  sumBase.searchParams.set("db", "pubmed");
  sumBase.searchParams.set("id", ids.join(","));
  sumBase.searchParams.set("retmode", "json");
  const sum = await httpGetJSON(sumBase.toString());
  const results = ids.map((id) => mapPubMed(sum.result?.[id], id));
  return { database: "pubmed", count: parseInt(search.esearchresult?.count || "0", 10), results };
}
function mapPubMed(r, pmid) {
  if (!r) return { id: `pmid:${pmid}`, pmid };
  const doi = (r.articleids || []).find((a) => a.idtype === "doi")?.value || null;
  return {
    id: `pmid:${pmid}`,
    pmid,
    doi: doi ? normalizeDOI(doi) : null,
    title: r.title,
    year: r.pubdate ? String(r.pubdate).slice(0, 4) : null,
    venue: r.source,
    authors: (r.authors || []).map((a) => ({ name: a.name })),
    type: r.pubtype?.[0] || null,
  };
}

async function searchEuropePMC({ query, limit = 25 }) {
  const base = new URL("https://www.ebi.ac.uk/europepmc/webservices/rest/search");
  base.searchParams.set("query", query || "*");
  base.searchParams.set("resultType", "core");
  base.searchParams.set("pageSize", String(Math.min(limit, 100)));
  base.searchParams.set("format", "json");
  const j = await httpGetJSON(base.toString());
  const items = j.resultList?.result || [];
  return {
    database: "europe_pmc",
    count: j.hitCount ?? items.length,
    results: items.map((it) => ({
      id: it.doi ? `doi:${it.doi}` : `epmc:${it.id}`,
      doi: it.doi ? normalizeDOI(it.doi) : null,
      title: it.title,
      year: it.pubYear,
      venue: it.journalTitle,
      authors: (it.authorList?.author || []).slice(0, 20).map((a) => ({
        name: a.fullName,
        orcid: a.authorId?.value && a.authorId?.type === "ORCID" ? a.authorId.value : null,
      })),
      abstract: it.abstractText ? String(it.abstractText).slice(0, 2500) : null,
      is_open_access: it.isOpenAccess === "Y",
      cited_by_count: it.citedByCount ?? 0,
    })),
  };
}

// Cross-database merge + dedup.
function mergeResults(arrays) {
  const byKey = new Map();
  const dbOrder = ["openalex", "crossref", "pubmed", "europe_pmc", "arxiv"];
  for (const bucket of arrays) {
    if (!bucket || !Array.isArray(bucket.results)) continue;
    for (const r of bucket.results) {
      const key = r?.doi ? `doi:${r.doi}` : `title:${titleKey(r?.title || "")}`;
      if (!byKey.has(key)) {
        byKey.set(key, { ...r, sources: [bucket.database] });
      } else {
        const existing = byKey.get(key);
        if (!existing.sources.includes(bucket.database)) existing.sources.push(bucket.database);
        // Fill in any missing fields from this source.
        for (const k of ["abstract", "venue", "year", "cited_by_count", "oa_url"]) {
          if ((existing[k] === null || existing[k] === undefined) && r[k] !== undefined && r[k] !== null) {
            existing[k] = r[k];
          }
        }
      }
    }
  }
  const merged = Array.from(byKey.values());
  // Rank by a composite: citation count + source diversity.
  merged.sort((a, b) => {
    const aScore = (a.cited_by_count || 0) + (a.sources.length * 5);
    const bScore = (b.cited_by_count || 0) + (b.sources.length * 5);
    return bScore - aScore;
  });
  return merged;
}

// -----------------------------------------------------------------------------
// Citation graph (OpenAlex-backed)
// -----------------------------------------------------------------------------
async function fetchOpenAlexByID(id) {
  const u = String(id);
  let url;
  if (u.startsWith("W") && /^W\d+$/.test(u)) {
    url = `https://api.openalex.org/works/${u}`;
  } else if (u.startsWith("https://openalex.org/")) {
    url = `https://api.openalex.org/works/${u.split("/").pop()}`;
  } else {
    const doi = normalizeDOI(u);
    url = `https://api.openalex.org/works/https://doi.org/${doi}`;
  }
  const sep = url.includes("?") ? "&" : "?";
  if (config.mailto) url = `${url}${sep}mailto=${encodeURIComponent(config.mailto)}`;
  return mapOpenAlexWork(await httpGetJSON(url));
}

async function fetchReferences(id) {
  const work = await fetchOpenAlexByID(id);
  if (!work?.id) return [];
  const url = `https://api.openalex.org/works/${work.id.split("/").pop()}`;
  const raw = await httpGetJSON(url + (config.mailto ? `?mailto=${encodeURIComponent(config.mailto)}` : ""));
  const refs = raw.referenced_works || [];
  // Fetch in batches to avoid spamming.
  const out = [];
  for (let i = 0; i < refs.length; i += 25) {
    const batch = refs.slice(i, i + 25);
    const ids = batch.map((r) => r.split("/").pop()).join("|");
    const batchURL = `https://api.openalex.org/works?filter=openalex_id:${ids}&per-page=25` + (config.mailto ? `&mailto=${encodeURIComponent(config.mailto)}` : "");
    try {
      const j = await httpGetJSON(batchURL);
      for (const w of j.results || []) out.push(mapOpenAlexWork(w));
    } catch (e) { /* continue */ }
  }
  return out;
}

async function fetchCitations(id) {
  const work = await fetchOpenAlexByID(id);
  if (!work?.id) return [];
  const openAlexWID = work.id.split("/").pop();
  const url = `https://api.openalex.org/works?filter=cites:${openAlexWID}&per-page=100` + (config.mailto ? `&mailto=${encodeURIComponent(config.mailto)}` : "");
  const j = await httpGetJSON(url);
  return (j.results || []).map(mapOpenAlexWork);
}

async function buildCitationGraph({ seed, depth = 1, max_nodes = 150 }) {
  const nodes = new Map();
  const edges = [];
  const toVisit = [{ id: seed, hops: 0 }];
  while (toVisit.length > 0 && nodes.size < max_nodes) {
    const { id, hops } = toVisit.shift();
    let work;
    try { work = await fetchOpenAlexByID(id); } catch { continue; }
    if (!work?.id) continue;
    if (nodes.has(work.id)) continue;
    nodes.set(work.id, { ...work, hops });
    if (hops >= depth) continue;
    let refs = [];
    let cites = [];
    try { refs = await fetchReferences(work.id); } catch {}
    try { cites = await fetchCitations(work.id); } catch {}
    for (const r of refs.slice(0, 30)) {
      if (!r?.id) continue;
      edges.push({ source: work.id, target: r.id, kind: "cites" });
      if (!nodes.has(r.id) && toVisit.length + nodes.size < max_nodes) {
        toVisit.push({ id: r.id, hops: hops + 1 });
      }
    }
    for (const c of cites.slice(0, 30)) {
      if (!c?.id) continue;
      edges.push({ source: c.id, target: work.id, kind: "cites" });
      if (!nodes.has(c.id) && toVisit.length + nodes.size < max_nodes) {
        toVisit.push({ id: c.id, hops: hops + 1 });
      }
    }
  }
  return { nodes: Array.from(nodes.values()), edges };
}

// -----------------------------------------------------------------------------
// Author + venue lookup
// -----------------------------------------------------------------------------
async function authorLookup({ name, orcid }) {
  const u = new URL("https://api.openalex.org/authors");
  if (orcid) u.searchParams.set("filter", `orcid:${orcid}`);
  else if (name) u.searchParams.set("search", name);
  u.searchParams.set("per-page", "5");
  if (config.mailto) u.searchParams.set("mailto", config.mailto);
  const j = await httpGetJSON(u.toString());
  return (j.results || []).slice(0, 5).map((a) => ({
    id: a.id,
    orcid: a.orcid,
    name: a.display_name,
    h_index: a.summary_stats?.h_index ?? null,
    i10_index: a.summary_stats?.i10_index ?? null,
    works_count: a.works_count,
    cited_by_count: a.cited_by_count,
    affiliations: (a.last_known_institutions || []).map((i) => i.display_name),
    top_concepts: (a.x_concepts || []).slice(0, 6).map((c) => c.display_name),
  }));
}

async function venueLookup({ name, issn }) {
  const u = new URL("https://api.openalex.org/sources");
  if (issn) u.searchParams.set("filter", `issn:${issn}`);
  else if (name) u.searchParams.set("search", name);
  u.searchParams.set("per-page", "5");
  if (config.mailto) u.searchParams.set("mailto", config.mailto);
  const j = await httpGetJSON(u.toString());
  return (j.results || []).slice(0, 5).map((s) => ({
    id: s.id,
    name: s.display_name,
    issn: s.issn || s.issn_l,
    type: s.type,
    works_count: s.works_count,
    cited_by_count: s.cited_by_count,
    h_index: s.summary_stats?.h_index ?? null,
    is_oa: s.is_oa,
    apc_usd: s.apc_usd,
    country: s.country_code,
  }));
}

// -----------------------------------------------------------------------------
// Formatting: BibTeX / APA
// -----------------------------------------------------------------------------
function slugBibKey(author, year, title) {
  const last = (author || "anon").split(/[\s,]+/)[0].toLowerCase().replace(/[^a-z0-9]/g, "");
  const tw = (title || "").split(/\s+/).find((w) => w.length > 3) || "work";
  return `${last}${year || "nd"}${tw.toLowerCase().replace(/[^a-z0-9]/g, "").slice(0, 10)}`;
}
function escapeBibtex(s) {
  if (!s) return "";
  return String(s).replace(/[{}]/g, "").replace(/\n/g, " ").trim();
}
function formatBibtex(rec) {
  const type = rec.type === "journal-article" ? "article" : rec.type === "book" ? "book" : rec.type === "proceedings-article" ? "inproceedings" : "misc";
  const firstAuthor = rec.authors?.[0]?.name?.split(" ").pop() || null;
  const key = slugBibKey(firstAuthor, rec.year, rec.title);
  const authorsStr = (rec.authors || []).map((a) => a.name).join(" and ");
  const lines = [`@${type}{${key},`];
  if (rec.title) lines.push(`  title = {${escapeBibtex(rec.title)}},`);
  if (authorsStr) lines.push(`  author = {${escapeBibtex(authorsStr)}},`);
  if (rec.year) lines.push(`  year = {${rec.year}},`);
  if (rec.venue) lines.push(`  journal = {${escapeBibtex(rec.venue)}},`);
  if (rec.doi) lines.push(`  doi = {${escapeBibtex(rec.doi)}},`);
  if (rec.id) lines.push(`  url = {${escapeBibtex(rec.id)}},`);
  lines.push("}");
  return lines.join("\n");
}
function formatAPA(rec) {
  const authors = (rec.authors || []).map((a, i) => {
    const parts = (a.name || "").split(/\s+/);
    if (parts.length < 2) return a.name || "Unknown";
    const last = parts[parts.length - 1];
    const initials = parts.slice(0, -1).map((p) => `${p[0]}.`).join(" ");
    return `${last}, ${initials}`;
  });
  const authorStr = authors.length <= 1 ? (authors[0] || "Unknown") :
    authors.length === 2 ? `${authors[0]} & ${authors[1]}` :
    `${authors.slice(0, -1).join(", ")}, & ${authors[authors.length - 1]}`;
  const year = rec.year ? `(${rec.year})` : "(n.d.)";
  const title = rec.title || "Untitled";
  const venue = rec.venue ? `*${rec.venue}*` : "";
  const doiPart = rec.doi ? ` https://doi.org/${rec.doi}` : "";
  return `${authorStr} ${year}. ${title}. ${venue}.${doiPart}`.replace(/\s+\./g, ".").replace(/\.+/g, ".").trim();
}

// -----------------------------------------------------------------------------
// PRISMA scaffolding
// -----------------------------------------------------------------------------
function buildPRISMAProtocol({ question, inclusion_criteria, exclusion_criteria, databases }) {
  const dbs = Array.isArray(databases) && databases.length > 0 ? databases : ["openalex", "pubmed", "crossref", "arxiv"];
  const queryTemplates = {
    openalex: `search_openalex({query: "${question}", year_from: 2019})`,
    pubmed: `search_pubmed({query: "${question}", year_from: 2019})`,
    crossref: `search_crossref({query: "${question}", year_from: 2019, type: "journal-article"})`,
    arxiv: `search_arxiv({query: "${question}", categories: ["cs.AI", "stat.ML"]})`,
    europe_pmc: `search_europe_pmc({query: "${question}"})`,
  };
  return {
    research_question: question,
    inclusion_criteria: inclusion_criteria || [
      "Published 2019 or later",
      "Peer-reviewed OR major venue preprint",
      "Primary study or systematic review",
      "English language",
      "Full text accessible",
    ],
    exclusion_criteria: exclusion_criteria || [
      "Opinion pieces, editorials, non-peer-reviewed blog posts",
      "Out-of-scope topics",
      "Duplicate record (by DOI or title)",
    ],
    search_queries: dbs.reduce((acc, db) => { acc[db] = queryTemplates[db] || null; return acc; }, {}),
    prisma_flow_template: {
      identified: { total: "<sum across DBs>", per_db: dbs.reduce((a, db) => { a[db] = 0; return a; }, {}) },
      duplicates_removed: 0,
      screened_titles_abstracts: 0,
      excluded_at_screen: 0,
      full_text_assessed: 0,
      excluded_full_text: 0,
      included_quantitative: 0,
      included_qualitative: 0,
    },
    data_extraction_template: {
      columns: ["study_id", "authors", "year", "venue", "country", "study_design", "n", "population", "intervention", "comparator", "outcomes", "key_findings", "risk_of_bias", "quality_score", "notes"],
    },
    suggested_risk_of_bias_tool: "ROBINS-I for non-randomized, Cochrane RoB 2.0 for RCTs, AMSTAR-2 for SRs",
    notes: "Advisory scaffold only. Adapt to your field's reporting standards (PRISMA 2020 statement).",
  };
}

// -----------------------------------------------------------------------------
// Tool handlers
// -----------------------------------------------------------------------------
const HANDLERS = {
  async research_configure(args) {
    if (args?.mailto) config.mailto = String(args.mailto).slice(0, 200);
    if (args?.user_agent) config.user_agent = String(args.user_agent).slice(0, 200);
    return argText({ ok: true, mailto: config.mailto, user_agent: config.user_agent });
  },
  async search_openalex(args) { return argText(await searchOpenAlex(args || {})); },
  async search_crossref(args) { return argText(await searchCrossRef(args || {})); },
  async search_arxiv(args) { return argText(await searchArxiv(args || {})); },
  async search_pubmed(args) { return argText(await searchPubMed(args || {})); },
  async search_europe_pmc(args) { return argText(await searchEuropePMC(args || {})); },
  async search_unified(args) {
    const { query, year_from, year_to, limit = 20, databases } = args || {};
    if (!query) return errText("query is required");
    const active = Array.isArray(databases) && databases.length > 0 ? databases : ["openalex", "crossref", "pubmed", "arxiv", "europe_pmc"];
    const tasks = [];
    if (active.includes("openalex")) tasks.push(searchOpenAlex({ query, year_from, year_to, limit }).catch((e) => ({ database: "openalex", error: String(e.message), results: [] })));
    if (active.includes("crossref")) tasks.push(searchCrossRef({ query, year_from, year_to, limit }).catch((e) => ({ database: "crossref", error: String(e.message), results: [] })));
    if (active.includes("pubmed")) tasks.push(searchPubMed({ query, year_from, year_to, limit }).catch((e) => ({ database: "pubmed", error: String(e.message), results: [] })));
    if (active.includes("arxiv")) tasks.push(searchArxiv({ query, limit }).catch((e) => ({ database: "arxiv", error: String(e.message), results: [] })));
    if (active.includes("europe_pmc")) tasks.push(searchEuropePMC({ query, limit }).catch((e) => ({ database: "europe_pmc", error: String(e.message), results: [] })));
    const settled = await Promise.all(tasks);
    const merged = mergeResults(settled);
    return argText({
      query,
      per_database: settled.map((s) => ({ database: s.database, count: (s.results || []).length, error: s.error || null })),
      merged_count: merged.length,
      results: merged.slice(0, limit * 3),
    });
  },
  async paper_fetch(args) {
    const id = args?.id;
    if (!id) return errText("id is required");
    return argText(await fetchOpenAlexByID(id));
  },
  async paper_references(args) {
    if (!args?.id) return errText("id is required");
    return argText(await fetchReferences(args.id));
  },
  async paper_citations(args) {
    if (!args?.id) return errText("id is required");
    return argText(await fetchCitations(args.id));
  },
  async paper_related(args) {
    if (!args?.id) return errText("id is required");
    const w = await fetchOpenAlexByID(args.id);
    if (!w?.id) return argText([]);
    const wid = w.id.split("/").pop();
    const url = `https://api.openalex.org/works/${wid}` + (config.mailto ? `?mailto=${encodeURIComponent(config.mailto)}` : "");
    const raw = await httpGetJSON(url);
    const related = raw.related_works || [];
    const out = [];
    for (let i = 0; i < related.length; i += 25) {
      const batch = related.slice(i, i + 25).map((r) => r.split("/").pop()).join("|");
      const bu = `https://api.openalex.org/works?filter=openalex_id:${batch}&per-page=25` + (config.mailto ? `&mailto=${encodeURIComponent(config.mailto)}` : "");
      try {
        const j = await httpGetJSON(bu);
        for (const r of j.results || []) out.push(mapOpenAlexWork(r));
      } catch {}
    }
    return argText(out);
  },
  async citation_graph(args) {
    if (!args?.seed) return errText("seed is required");
    return argText(await buildCitationGraph({ seed: args.seed, depth: args.depth || 1, max_nodes: args.max_nodes || 150 }));
  },
  async author_lookup(args) { return argText(await authorLookup(args || {})); },
  async venue_lookup(args) { return argText(await venueLookup(args || {})); },
  async bibtex_format(args) {
    const ids = Array.isArray(args?.ids) ? args.ids : [];
    if (ids.length === 0) return errText("ids array is required");
    const out = [];
    for (const id of ids) {
      try { out.push(formatBibtex(await fetchOpenAlexByID(id))); }
      catch (e) { out.push(`% ERROR for ${id}: ${e.message}`); }
    }
    return argText(out.join("\n\n"));
  },
  async apa_format(args) {
    const ids = Array.isArray(args?.ids) ? args.ids : [];
    if (ids.length === 0) return errText("ids array is required");
    const out = [];
    for (const id of ids) {
      try { out.push(formatAPA(await fetchOpenAlexByID(id))); }
      catch (e) { out.push(`ERROR for ${id}: ${e.message}`); }
    }
    return argText(out.join("\n\n"));
  },
  async prisma_scaffold(args) {
    if (!args?.question) return errText("question is required");
    return argText(buildPRISMAProtocol(args));
  },
  async topic_map(args) {
    const q = args?.query;
    if (!q) return errText("query is required");
    const u = new URL("https://api.openalex.org/concepts");
    u.searchParams.set("search", q);
    u.searchParams.set("per-page", "20");
    if (config.mailto) u.searchParams.set("mailto", config.mailto);
    const j = await httpGetJSON(u.toString());
    return argText((j.results || []).map((c) => ({
      id: c.id,
      name: c.display_name,
      level: c.level,
      works_count: c.works_count,
      cited_by_count: c.cited_by_count,
      description: c.description,
      ancestors: (c.ancestors || []).map((a) => a.display_name),
    })));
  },
  async open_access_lookup(args) {
    const doi = normalizeDOI(args?.doi);
    if (!doi) return errText("doi is required");
    const url = `https://api.openalex.org/works/https://doi.org/${doi}` + (config.mailto ? `?mailto=${encodeURIComponent(config.mailto)}` : "");
    const j = await httpGetJSON(url);
    return argText({
      doi,
      title: j.title,
      is_oa: j.open_access?.is_oa ?? false,
      oa_status: j.open_access?.oa_status ?? null,
      oa_url: j.open_access?.oa_url ?? null,
      hosted_locations: (j.locations || []).filter((l) => l.is_oa).map((l) => ({
        source: l.source?.display_name,
        version: l.version,
        url: l.landing_page_url || l.pdf_url,
        license: l.license,
      })),
    });
  },
};

// -----------------------------------------------------------------------------
// Tool registration
// -----------------------------------------------------------------------------
const TOOLS = [
  { name: "research_configure", description: "Set mailto + user_agent for polite-pool API access.",
    inputSchema: { type: "object", properties: { mailto: { type: "string" }, user_agent: { type: "string" } } } },
  { name: "search_openalex", description: "Search OpenAlex works with filters.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, year_from: { type: "number" }, year_to: { type: "number" }, topic: { type: "string" }, venue_id: { type: "string" }, author_id: { type: "string" }, open_access: { type: "boolean" }, limit: { type: "number" }, cursor: { type: "string" } } } },
  { name: "search_crossref", description: "Search CrossRef by query + filters.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, year_from: { type: "number" }, year_to: { type: "number" }, type: { type: "string" }, limit: { type: "number" }, cursor: { type: "string" } } } },
  { name: "search_arxiv", description: "Search ArXiv by query + categories.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, categories: { type: "array", items: { type: "string" } }, limit: { type: "number" } } } },
  { name: "search_pubmed", description: "Search PubMed via E-utilities.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, year_from: { type: "number" }, year_to: { type: "number" }, limit: { type: "number" } } } },
  { name: "search_europe_pmc", description: "Search Europe PMC (life sciences + preprints).",
    inputSchema: { type: "object", properties: { query: { type: "string" }, limit: { type: "number" } } } },
  { name: "search_unified", description: "Fan out to all DBs, merge + dedup by DOI/title.",
    inputSchema: { type: "object", required: ["query"], properties: { query: { type: "string" }, year_from: { type: "number" }, year_to: { type: "number" }, limit: { type: "number" }, databases: { type: "array", items: { type: "string" } } } } },
  { name: "paper_fetch", description: "Fetch a single work by DOI or OpenAlex ID.",
    inputSchema: { type: "object", required: ["id"], properties: { id: { type: "string" } } } },
  { name: "paper_references", description: "List references (backward citations) of a paper.",
    inputSchema: { type: "object", required: ["id"], properties: { id: { type: "string" } } } },
  { name: "paper_citations", description: "List papers citing a given paper (forward citations).",
    inputSchema: { type: "object", required: ["id"], properties: { id: { type: "string" } } } },
  { name: "paper_related", description: "Related works via OpenAlex fingerprint similarity.",
    inputSchema: { type: "object", required: ["id"], properties: { id: { type: "string" } } } },
  { name: "citation_graph", description: "BFS citation neighborhood around a seed paper.",
    inputSchema: { type: "object", required: ["seed"], properties: { seed: { type: "string" }, depth: { type: "number" }, max_nodes: { type: "number" } } } },
  { name: "author_lookup", description: "Resolve author → h-index, works count, affiliations.",
    inputSchema: { type: "object", properties: { name: { type: "string" }, orcid: { type: "string" } } } },
  { name: "venue_lookup", description: "Resolve venue by name or ISSN → OpenAlex source record.",
    inputSchema: { type: "object", properties: { name: { type: "string" }, issn: { type: "string" } } } },
  { name: "bibtex_format", description: "Convert a list of DOI/OpenAlex IDs to BibTeX.",
    inputSchema: { type: "object", required: ["ids"], properties: { ids: { type: "array", items: { type: "string" } } } } },
  { name: "apa_format", description: "Convert a list of DOI/OpenAlex IDs to APA 7 references.",
    inputSchema: { type: "object", required: ["ids"], properties: { ids: { type: "array", items: { type: "string" } } } } },
  { name: "prisma_scaffold", description: "Generate a PRISMA-style systematic review protocol skeleton.",
    inputSchema: { type: "object", required: ["question"], properties: { question: { type: "string" }, inclusion_criteria: { type: "array", items: { type: "string" } }, exclusion_criteria: { type: "array", items: { type: "string" } }, databases: { type: "array", items: { type: "string" } } } } },
  { name: "topic_map", description: "Return OpenAlex concepts matching a query, with paper counts.",
    inputSchema: { type: "object", required: ["query"], properties: { query: { type: "string" } } } },
  { name: "open_access_lookup", description: "Check OA availability + hosted-URL locations for a DOI.",
    inputSchema: { type: "object", required: ["doi"], properties: { doi: { type: "string" } } } },
];

const server = new Server({ name: "academic-research-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));
server.setRequestHandler(CallToolRequestSchema, async (request) => {
  const { name, arguments: args } = request.params;
  const fn = HANDLERS[name];
  if (!fn) return errText(`unknown tool: ${name}`);
  try {
    return await fn(args || {});
  } catch (err) {
    return errText(String(err?.message || err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
