# bigquery-warehouse-mcp

Production-grade MCP server for **Google BigQuery**. Gives an AI agent first-class access to datasets, tables, queries, jobs, scheduled queries, and snapshots — with the safety design BigQuery demands when an agent has write privileges.

## What sets this apart

- **Dry-run-first SQL.** Every `bq_query` call dry-runs first to surface bytes-billed and statement type. The result includes a `cost_estimate_usd` (at on-demand $6.25/TiB pricing, configurable) before a single byte is read. Queries that would scan more than `BQ_MAX_BYTES_BILLED` (default 1 GiB) refuse to run without `confirm: true` AND `bytes_billed_acknowledged` ≥ the dry-run estimate. The "I forgot to add a partition filter and ran a 50TB query" landmine is closed by construction.
- **Mutating-statement detection.** The dry-run statement-type field (`SELECT`, `INSERT`, `UPDATE`, `DELETE`, `MERGE`, `CREATE_*`, `DROP_*`, `TRUNCATE`) is inspected before execution. Any non-SELECT statement triggers the same `confirm: true` gate as an explicit mutation tool. The agent cannot run `DELETE FROM prod.users` thinking it's a SELECT.
- **Maximum-bytes-billed sentinel.** `BQ_MAX_BYTES_BILLED` is set on the actual job request (`maximumBytesBilled` field), so even if dry-run estimation is wrong, the BigQuery service kills the job at the configured cap. Defense in depth: estimate + cap.
- **Region-aware.** `BQ_LOCATION` (e.g. `US`, `EU`, `asia-northeast1`) is threaded through every job request — required for non-US datasets to even be addressable.
- **Snapshot-first destructive ops.** `bq_table_snapshot` and `bq_table_clone` are exposed as first-class tools; `bq_table_drop` and `bq_table_truncate` warn in their description that you should snapshot first. `bq_table_drop` requires `confirm_target = "project.dataset.table"`.
- **Schema-aware INSERT.** `bq_insert_rows` uses the streaming-insert API with row-level error reporting and skipInvalidRows=false — partial-write surprises don't happen silently.
- **Service-account auth via the standard ADC chain.** Set `GOOGLE_APPLICATION_CREDENTIALS` to a service account JSON path. The server self-mints OAuth2 access tokens via JWT-bearer (RFC 7523), no SDK required, no user-OAuth flow.

## Install

```bash
cd bigquery-warehouse-mcp
npm install
```

## Authentication

Create a service account in **GCP Console → IAM & Admin → Service Accounts** with the BigQuery roles you need. For full ops: `roles/bigquery.dataEditor` + `roles/bigquery.jobUser`. For read-only analytics: `roles/bigquery.dataViewer` + `roles/bigquery.jobUser`.

```bash
export GOOGLE_APPLICATION_CREDENTIALS=/path/to/sa-key.json
export BQ_PROJECT_ID=my-gcp-project              # default project for jobs
export BQ_LOCATION=US                            # default location (US, EU, asia-northeast1, etc.)
export BQ_MAX_BYTES_BILLED=1073741824            # 1 GiB default cap on every query
export BQ_PRICE_PER_TIB_USD=6.25                 # on-demand pricing for cost estimates
```

## Run

```bash
npm start
```

## Tools

### Read-only (auto-execute)
- Discovery: `bq_projects_list_accessible`, `bq_datasets_list`, `bq_dataset_get`, `bq_tables_list`, `bq_table_get`, `bq_table_schema`, `bq_routines_list`, `bq_models_list`
- Query: `bq_dry_run` (cost estimate without execution), `bq_query` (dry-run then execute SELECT; mutations require confirm)
- Jobs: `bq_jobs_list`, `bq_job_get`, `bq_job_query_results`
- Storage: `bq_table_preview` (first N rows via tabledata.list, no query cost)

### Mutating (`{ "confirm": true }` required)
- DDL helpers: `bq_dataset_create`, `bq_dataset_delete` (`confirm_target` = `project.dataset`), `bq_table_create_from_select`, `bq_table_drop` (`confirm_target` = `project.dataset.table`), `bq_table_truncate`
- Data: `bq_insert_rows` (streaming-insert, schema-validated)
- Snapshots: `bq_table_snapshot`, `bq_table_clone`
- Jobs: `bq_job_cancel`
- Scheduled queries: `bq_scheduled_query_create`, `bq_scheduled_query_pause`, `bq_scheduled_query_delete` (`confirm_target` = display_name)

## Why $1000+

A BigQuery deployment at any scale has two costs that compound: **storage** ($0.02/GB/month active, $0.01/GB/month long-term) and **query** ($6.25/TiB on-demand, or flat-rate slots at $2k/100 slots/month). A SaaS or e-commerce company on BigQuery typically spends $5–50k/month on query alone. The single most expensive failure mode is "agent ran a query that scanned every partition of a 100 TB events table" — at on-demand pricing that's $625 in one mistake. Eight of those a month equals one year of the MCP's value.

A specialist BigQuery / data-platform consulting engagement (a Google Cloud Premier Partner, a fractional analytics engineer at $20–35k/month, or a one-time SOW from Cloudbakers / Promevo / 66degrees) charges $25–75k to build the exact safety patterns this MCP enforces in code: dry-run-first cost gates, region-aware job submission, snapshot-before-drop hygiene, maximum-bytes-billed enforcement at the job level, schema-validated streaming inserts. The agent gets that hygiene for free with this MCP installed.

## Security

- Service-account JSON file is read once at startup; the private key never leaves this process.
- OAuth2 access tokens are minted on demand via RFC 7523 JWT-bearer, cached for ~50 minutes, refreshed before expiry.
- All tokens, key material, and `Authorization` header values are scrubbed from every error message.
- Every query passes through dry-run first — bytes-billed is computed before execution; non-SELECT statements escalate to confirm-gated.
- `maximumBytesBilled` is set at the job level on every query so the BigQuery service itself caps cost — the MCP's check is belt-and-suspenders.
- Destructive operations (`bq_dataset_delete`, `bq_table_drop`, `bq_scheduled_query_delete`) require `confirm_target` to exactly match the resource name. The agent cannot drop the wrong table with one tool call.
- 60s default request timeout (long-running queries use the jobs.query polling path with separate longer ceiling). 10MB row-data response cap; query results larger than the cap require you to materialize via `bq_table_create_from_select` and then `bq_table_preview`.
