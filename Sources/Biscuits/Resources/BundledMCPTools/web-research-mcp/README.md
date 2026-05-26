# web-research-mcp

Production-grade Model Context Protocol server for deep web research. Multi-source search, Readability-extracted page fetch, canonical-URL dedup, tiered source grading, persistent SQLite cache, SSRF-safe outbound fetch, per-origin rate limiting.

## Capabilities

- **Multi-source search** — DuckDuckGo HTML, Wikipedia API, Hacker News (Algolia), arXiv Atom, GitHub repository search, StackExchange/StackOverflow.
- **Readability extraction** — `@mozilla/readability` + `jsdom` returning markdown, not raw HTML.
- **Canonical URL dedup** — strips `utm_*` / `gclid` / `fbclid` / `ref*` params, lowercases host, drops fragment, trims trailing slash, sorts query params. Dedupes across sources and keeps the highest-tier hit.
- **Source grading (T1-T4)** — academic/official > reputable publishers > user-generated > SEO/listicle.
- **Research wave planner** — expand a high-level question into 5-7 sub-queries the agent can execute against `web_search`.
- **Contradiction flagger** — surface-level polarity check across a set of claims.
- **Persistent cache** — SQLite at `~/.web-research-mcp/cache.db`. Searches 1 hr, pages 24 hr, robots 1 hr.
- **Safety** — reject non-http(s) schemes, reject private IPs (RFC1918, loopback, link-local, IPv4-mapped IPv6), reject blocklisted hostnames (localhost, metadata.google.internal, 169.254.169.254, `*.localhost`), re-validate after redirects, per-origin throttle (500 ms), 5 MB response body cap, 20 s per-request timeout, honour robots.txt Disallow.

## Install

```bash
cd /Users/biscuits/Downloads/Random\ app/Biscuits/MCP\ tool/web-research-mcp
npm install
```

Requires Node.js 18+ (native `fetch`).

## Run

```bash
node src/index.js
```

The server speaks MCP over stdio.

## Register with an MCP client

```json
{
  "mcpServers": {
    "web-research": {
      "command": "node",
      "args": ["/Users/biscuits/Downloads/Random app/Biscuits/MCP tool/web-research-mcp/src/index.js"]
    }
  }
}
```

## Tools

### `web_search`
Query every selected source in parallel, merge, tag with tier, dedup by canonical URL, sort by tier + score.

```json
{
  "query": "rust async runtimes 2025",
  "sources": ["ddg", "wiki", "hn", "arxiv", "github", "stackexchange"],
  "limit": 15,
  "perSourceLimit": 8
}
```

Returns `{results: [{title, url, snippet, source, tier, publishedAt, score}...], errors: {}}`.

### `web_search_news`
Recency-weighted: DuckDuckGo + HN newest + Google News RSS. Sorted by `publishedAt` descending.

```json
{ "query": "openai model release", "limit": 15 }
```

### `web_fetch`
Fetch + Readability + markdown. Cached 24 hr. Honours robots.txt.

```json
{ "url": "https://example.com/article", "skipCache": false }
```

Returns `{title, byline, content (markdown), excerpt, siteName, publishedTime, lang, wordCount, canonicalUrl}`.

### `web_fetch_batch`
Up to 20 URLs, concurrency 5.

```json
{ "urls": ["https://a.com/x", "https://b.com/y"] }
```

### `web_fetch_metadata`
HEAD + head-of-body parse only. Title, description, og:*, canonical, RSS/Atom feed links.

```json
{ "url": "https://example.com" }
```

### `web_search_wave`
Research-question planner. Does NOT execute searches — the agent calls `web_search` per sub-query.

```json
{ "question": "how production-ready are rust async runtimes in 2025" }
```

Returns 8 sub-queries: overview, explained, vs alternatives, benchmark, criticism, 2025, tutorial, specification.

### `web_contradiction_check`
Flag claim-pairs that share a subject/predicate key but disagree on polarity.

```json
{
  "pairs": [
    { "claim": "tokio is faster than async-std", "source_url": "https://a" },
    { "claim": "tokio is not faster than async-std", "source_url": "https://b" }
  ]
}
```

Heuristic only — surface polarity detection on content tokens. Not semantic NLI.

### `web_source_grade`
Grade a URL T1/T2/T3/T4 with reasons.

```json
{ "url": "https://arxiv.org/abs/2401.12345" }
```

- **T1** — `*.edu`, `*.gov`, arxiv, wikipedia, `docs.*`, `*.docs.*`, readthedocs, RFC paths, github docs/wiki
- **T2** — trusted publisher allowlist (nytimes, reuters, bloomberg, theverge, arstechnica, wired, stackoverflow, stackexchange, major tech vendors) + their subdomains
- **T3** — medium, substack, dev.to, wordpress/blogspot/tumblr, reddit, ycombinator, fallback
- **T4** — SEO-listicle patterns (`top-10-x-in-2024`, `best-N-`, `ultimate-guide`)

### `web_cache_stats`
Total entries, hit/miss counts, hit rate, oldest entry timestamp, DB path.

### `web_cache_clear`
```json
{ "mode": "all" }
```
or
```json
{ "mode": "older_than_ms", "ageMs": 3600000 }
```

## Worked example: research wave

Agent pseudocode for "do a research wave on rust async runtimes 2025, fetch top 3, check contradictions":

```
1. Call web_search_wave with question="rust async runtimes 2025"
   → [
       "rust async runtimes 2025 overview",
       "rust async runtimes 2025 explained",
       "rust async runtimes 2025 vs alternatives",
       "rust async runtimes 2025 benchmark",
       "rust async runtimes 2025 criticism",
       "rust async runtimes 2025 2025",
       "rust async runtimes 2025 tutorial",
       "rust async runtimes 2025 specification"
     ]

2. For each sub-query, call web_search with sources=["ddg","wiki","hn","arxiv","github","stackexchange"]
   Collect all unique URLs across calls (the server already canonicalised).

3. Filter: keep T1 + T2 hits, sort by (tier, score), take top 3 URLs.

4. Call web_fetch_batch with those 3 URLs.
   → three markdown-rendered articles.

5. Extract claims. For example: "tokio outperforms async-std in IO throughput",
   "async-std is deprecated", "smol is the lightest runtime".

6. Call web_contradiction_check with the {claim, source_url} list.
   → any claim-keys appearing with both positive and negative polarity are flagged.

7. For each unfamiliar URL, call web_source_grade to confirm tier before citing.
```

## Safety notes

- **SSRF** — every URL is scheme-checked (`http`/`https` only), hostname-blocklist-checked, and DNS-resolved; any resolved address in RFC1918 / 127/8 / 169.254/16 / `::1` / `fe80::/10` / `fc00::/7` is rejected BEFORE fetch. Redirects are re-validated.
- **robots.txt** — fetched once per origin, cached 1 hr. Disallow patterns are honoured for GET requests with wildcard (`*`) and end-anchor (`$`) matching per the Google robots spec. This protects site owners, not callers — set `honorRobots: false` only in adapter code if you have written permission.
- **User-Agent** — `Mozilla/5.0 (compatible; WebResearchMCP/1.0; +https://example.com/bot)`. Replace the URL in `src/index.js` with your own contact URL if deploying publicly.
- **Rate limiting** — per-origin throttle, 500 ms minimum gap between hits to the same hostname.
- **Response cap** — 5 MB per fetch. Large pages fail loudly.
- **Timeouts** — 20 s per request.

## Cache layout

`~/.web-research-mcp/cache.db` — single SQLite file, WAL mode.

- `cache` — one row per entry, `{key, kind, body, created_at, expires_at}` where `kind` ∈ `{"search", "page", "robots"}`.
- `cache_stats` — single-row counter of hits/misses.

Use `web_cache_clear { "mode": "all" }` to nuke, or drop the DB file directly.

## Source-grading philosophy

Grading is deliberately coarse. T1-T4 is a cheap pre-filter — it says "this URL is probably worth reading" or "this URL is probably SEO slop". It is not a factuality judgement. An agent should grade before citing, but reach its own conclusions on the content.

## License

MIT.
