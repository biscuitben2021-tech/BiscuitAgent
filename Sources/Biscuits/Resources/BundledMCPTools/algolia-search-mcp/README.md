# algolia-search-mcp

Production-grade MCP server for **Algolia**. Gives an AI agent end-to-end control of search indices, records, settings, synonyms, query rules, A/B tests, and analytics across an Algolia application.

## What sets this apart

- **All four Algolia API hosts wired in.** Search (`{appId}.algolia.net` / `{appId}-dsn.algolia.net` for queries, `{appId}.algolia.net` for writes), Analytics (`analytics.{region}.algolia.com`), Insights (`insights.{region}.algolia.com`). One env-driven region (`ALGOLIA_REGION`) routes correctly to the right hosts; round-robin to `-1`/`-2`/`-3` retry hosts on 5xx; 429 Retry-After honored once.
- **Search + browse + analytics in one place.** `algolia_search` for Insights-quality queries, `algolia_browse` for cursor-paged dumps (no 1000-record limit), `algolia_search_top_searches` / `algolia_search_no_results` / `algolia_search_top_hits` for the analytics endpoints product/marketing teams actually live in.
- **Operational discipline on destructive ops.** `algolia_index_delete` requires `confirm_target = index_name`. `algolia_clear_index` requires `confirm_target = index_name`. There is no path to wipe production search with one tool call.
- **Settings round-trip.** `algolia_index_settings_get` returns the full settings object; `algolia_index_settings_set` accepts a settings JSON. Combined with `algolia_index_replicate`, the agent can spin up a staging index with prod settings, mutate it, validate, then atomically swap via `algolia_move_index` (Algolia's atomic replace primitive).
- **Synonyms and Rules first-class.** `algolia_synonyms_search` / `algolia_synonyms_save` / `algolia_synonyms_clear`, plus `algolia_rules_search` / `algolia_rules_save` / `algolia_rules_clear` — the full merchandising surface most lightweight Algolia integrations skip.
- **A/B tests.** Create A/B tests between two index versions, monitor click-through rate / conversion / search-count, stop a test, retrieve the verdict — `algolia_abtests_*` covers the entire lifecycle.
- **Click + conversion event ingestion.** `algolia_insights_event` lets the agent record a click or conversion event back to Algolia, which feeds the personalization + ranking signals.
- **Admin key + Search key separation.** Reads use `ALGOLIA_SEARCH_API_KEY` if set, falling back to admin. Writes always use `ALGOLIA_ADMIN_API_KEY`. Lower-privilege keys for read paths is a defense-in-depth posture too many integrations skip.

## Install

```bash
cd algolia-search-mcp
npm install
```

## Authentication

In **Algolia Dashboard → API Keys**, copy the Application ID and the Admin API Key. Optionally create a less-privileged Search API Key for read paths.

```bash
export ALGOLIA_APP_ID=YOURAPPID
export ALGOLIA_ADMIN_API_KEY=admin-xxxxxxxxxxxxxxxxxxxxxxxx
export ALGOLIA_SEARCH_API_KEY=search-only-xxxxxxx     # optional, recommended
export ALGOLIA_REGION=us                              # one of us | de
export ALGOLIA_DEFAULT_INDEX=products                 # optional default
```

## Run

```bash
npm start
```

## Tools

### Read-only (auto-execute)
- Indices: `algolia_indices_list`, `algolia_index_settings_get`, `algolia_index_log`
- Records: `algolia_record_get`, `algolia_records_get_many`
- Query: `algolia_search`, `algolia_browse`
- Synonyms / Rules: `algolia_synonyms_search`, `algolia_synonym_get`, `algolia_rules_search`, `algolia_rule_get`
- A/B tests: `algolia_abtests_list`, `algolia_abtest_get`
- Analytics: `algolia_search_top_searches`, `algolia_search_no_results`, `algolia_search_top_hits`, `algolia_search_top_filters`, `algolia_search_count`
- API keys: `algolia_keys_list`

### Mutating (`{ "confirm": true }` required)
- Records: `algolia_record_save`, `algolia_record_partial_update`, `algolia_record_delete`, `algolia_records_batch`
- Index lifecycle: `algolia_index_settings_set`, `algolia_clear_index` (`confirm_target`), `algolia_index_delete` (`confirm_target`), `algolia_index_copy`, `algolia_index_replicate`, `algolia_move_index` (atomic replace)
- Synonyms / Rules: `algolia_synonyms_save`, `algolia_synonym_delete`, `algolia_synonyms_clear` (`confirm_target`), `algolia_rules_save`, `algolia_rule_delete`, `algolia_rules_clear` (`confirm_target`)
- A/B tests: `algolia_abtest_create`, `algolia_abtest_stop`, `algolia_abtest_delete`
- Insights: `algolia_insights_event`
- Keys: `algolia_key_create`, `algolia_key_update`, `algolia_key_delete`

## Why $1000+

Algolia pricing is consumption-based: $0.50 per 1000 searches at the Build tier, $1k–10k/month at typical SaaS scale, $50k+/year at e-commerce scale. The operational layer on top of it (relevance tuning, synonym maintenance, rules merchandising, A/B testing index revisions, monitoring no-results queries to find product gaps) is a half-time relevance engineer at $120–180k loaded.

A specialist Algolia search-relevance engagement (Algolia Solutions Architecture, or partners like Constructor / Hatch / Reflektion in retail) charges $25–100k for a one-quarter relevance-tuning sprint. The deliverable is exactly the workflow this MCP makes one-tool-call: build a staging index from prod, modify settings, A/B test, monitor analytics, atomically replace.

For an e-commerce shop where 30% of revenue routes through search, a 5% lift in conversion from a single relevance change is six figures of annualized revenue. One agent that can autonomously analyze no-results queries, propose synonym additions, A/B test the change, and roll it forward on green results pays for itself the first quarter.

## Security

- Admin API key never appears in error messages — the literal string and `X-Algolia-API-Key` header values are scrubbed.
- 30s default request timeout; 10MB response cap per call (use `algolia_browse` for large dumps).
- 429 Retry-After honored once with a 30s ceiling; 5xx routes through `-1`/`-2`/`-3` host fallbacks.
- Destructive ops (`algolia_index_delete`, `algolia_clear_index`, `algolia_synonyms_clear`, `algolia_rules_clear`) require `confirm_target` to exactly equal the index name. The agent cannot wipe production search with one tool call.
- Search-only API key is used for read paths when set — admin key is reserved for writes (defense in depth against accidental privilege escalation).
