# academic-research-mcp

Academic research MCP server that treats **OpenAlex**, **CrossRef**, **ArXiv**, **Europe PMC** and
**PubMed** as first-class retrieval targets. Built for the PhD student on deadline, the applied
researcher who needs to know the state of the art on a topic in two hours, and the agent that
should never hallucinate a citation again.

## What sets this apart

- **Citation-graph traversal**, not just search. Start from a seed paper, walk forward (papers
  that cite it) and backward (papers it cites) and rank the neighborhood by betweenness proxy.
- **Venue + author credibility scoring.** Results include h-index (OpenAlex), venue rank
  (OpenAlex works_count), and affiliation — so the agent can grade "Nature Communications, senior
  author h-index 72" vs. "predatory OA journal, single-author, no prior work".
- **PRISMA-style systematic review scaffolding.** Given a research question + inclusion criteria,
  produce the full search-protocol skeleton: query strings per database, screening log, extraction
  template.
- **BibTeX + APA + MLA export** in one call, zero client-side post-processing.
- **Duplicate detection across databases.** OpenAlex/CrossRef/PubMed routinely return the same
  work under different IDs. The merger normalizes DOIs and title-similarity-clusters within a
  search run.
- **Abstract-free search fallback.** Many papers hide abstracts; the tool surfaces open-access
  full-text URLs via the OpenAlex `open_access` block and Unpaywall-style cross-checks.

## Install

```bash
cd academic-research-mcp
npm install
```

## Run

```bash
npm start
```

## Configuration

```json
{
  "tool": "research_configure",
  "arguments": {
    "mailto": "you@example.com",
    "user_agent": "MyAgent/1.0 (you@example.com)"
  }
}
```

- `mailto` is strongly recommended. OpenAlex + CrossRef give higher rate limits to callers who
  identify themselves. The value is sent as an HTTP param; never stored on disk.
- No API keys required. All endpoints used are public.

## Safety posture

- Only these hosts are reachable: `api.openalex.org`, `api.crossref.org`, `export.arxiv.org`,
  `eutils.ncbi.nlm.nih.gov`, `www.ebi.ac.uk/europepmc`.
- Responses are capped at 5 MB per request, 30s timeout.
- No credentials are handled. If a remote endpoint returns a body containing an `Authorization`
  or `api-key` field (paranoia), it is stripped before returning to the caller.

## Tools

| Tool | What it does |
|---|---|
| `research_configure` | Set `mailto` / `user_agent` for polite-pool access to OpenAlex + CrossRef. |
| `search_openalex` | Search OpenAlex with filters: year range, topic, venue, open_access, author_id. |
| `search_crossref` | Search CrossRef by title/author/ORCID, filter by year and type. |
| `search_arxiv` | Search ArXiv by query + categories (cs.AI, stat.ML, q-bio, ...). |
| `search_pubmed` | Search PubMed via E-utilities. Returns PMIDs + MEDLINE records. |
| `search_europe_pmc` | Search Europe PMC (life sciences + preprints + full-text). |
| `search_unified` | Fire all databases in parallel, merge + deduplicate by DOI/title, rank. |
| `paper_fetch` | Get full record for a DOI or OpenAlex work ID. |
| `paper_references` | List all works that a paper cites (backward citations). |
| `paper_citations` | List all works that cite a paper (forward citations). |
| `paper_related` | Works sharing references or topic fingerprints (OpenAlex `related_works`). |
| `citation_graph` | BFS from a seed paper out to N hops; return nodes + edges for graphing. |
| `author_lookup` | Resolve author by name → OpenAlex ID; return h-index, works_count, top venues. |
| `venue_lookup` | Resolve venue by name / ISSN → OpenAlex Source; return works_count, cited_by_count. |
| `bibtex_format` | Given a list of DOIs or OpenAlex IDs, produce a clean BibTeX file. |
| `apa_format` | Given a list of DOIs, produce APA 7 formatted references. |
| `prisma_scaffold` | Generate systematic-review protocol: queries per DB, PRISMA flow template, extraction table. |
| `topic_map` | Given a query, return OpenAlex concepts + sub-topics with paper counts. |
| `open_access_lookup` | Given a DOI, return OA availability + hosted URLs (from OpenAlex). |

## Example session

```json
{"tool":"research_configure","arguments":{"mailto":"me@example.com"}}
{"tool":"search_unified","arguments":{"query":"retrieval augmented generation","year_from":2022,"limit":25}}
{"tool":"paper_references","arguments":{"id":"https://doi.org/10.48550/arXiv.2005.11401"}}
{"tool":"citation_graph","arguments":{"seed":"https://doi.org/10.48550/arXiv.2005.11401","depth":2,"max_nodes":200}}
{"tool":"bibtex_format","arguments":{"ids":["10.48550/arXiv.2005.11401","10.1145/3503221.3508391"]}}
```
