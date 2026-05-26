# time-series-mcp

Production-grade MCP server for **time-series databases**. Dual-backend: **InfluxDB v2** (Flux + InfluxQL queries, line-protocol writes, buckets, orgs, tasks) and **Prometheus** (instant + range queries, series, labels, targets, rules, alerts). One MCP, both backends.

## What sets this apart

- **Dual-backend by design.** Configure either or both. InfluxDB-only orgs use `influxdb_*` tools; Prometheus-only orgs use `prom_*` tools; orgs with both (the common SaaS pattern: Prometheus for metrics, InfluxDB for application telemetry) use them side by side. Tools whose backend isn't configured surface a clear "set `INFLUXDB_URL` / `PROMETHEUS_URL`" error rather than silently failing.
- **Flux + InfluxQL + line-protocol all first-class.** Most off-the-shelf InfluxDB integrations cover Flux only OR InfluxQL only. This MCP exposes both query languages plus line-protocol writes (the fast write path) plus the v2 management API (buckets, orgs, retention policies, scheduled-task management).
- **Prometheus alerting visibility.** `prom_alerts` and `prom_rules` give the agent complete visibility into firing alerts and the configured rule groups. Combined with `prom_targets`, the agent can answer "is the alert firing because the data is bad or the scrape is broken?" — the most-asked question in incident triage.
- **Read-only key separation for InfluxDB.** Set `INFLUXDB_READ_TOKEN` and the read-path tools use it; write/manage paths use `INFLUXDB_TOKEN`. Defense in depth — a leaked read token can't write or delete buckets.
- **Confirm-gated mutations + typo-guarded destruction.** Bucket-delete requires `confirm_target = bucket_name`. Task-delete requires `confirm_target = task_name`. Line-protocol writes require `confirm: true` (writes mutate; the agent should be deliberate).
- **Query timeout enforcement.** `INFLUXDB_QUERY_TIMEOUT_MS` and `PROMETHEUS_QUERY_TIMEOUT_MS` cap query execution. A runaway Flux query won't lock up the agent or the database.
- **CSV streaming for InfluxDB.** Flux returns annotated-CSV; this MCP parses it into JSON rows so the agent can reason about the data structurally rather than text-wrangling.
- **Result-size cap.** 10MB response cap per call — large result sets surface a clear "narrow your time window or add a filter" error instead of blowing the agent's context.

## Install

```bash
cd time-series-mcp
npm install
```

## Authentication

For **InfluxDB v2**: in **Data → API Tokens**, create a token. For mutations require All Access OR write-on-bucket scope; for reads, a read-only token on the bucket(s) you query.

```bash
export INFLUXDB_URL=https://us-east-1-1.aws.cloud2.influxdata.com    # or self-hosted
export INFLUXDB_TOKEN=Y3vJ...                                       # write/manage token
export INFLUXDB_READ_TOKEN=...                                       # optional read-only token
export INFLUXDB_ORG=my-org                                           # default org
export INFLUXDB_BUCKET=my-bucket                                     # optional default bucket
```

For **Prometheus**: a Prometheus / Mimir / Cortex / Thanos / VictoriaMetrics endpoint reachable to the MCP host. Optional basic auth via `PROMETHEUS_BASIC_AUTH=user:pass` or bearer via `PROMETHEUS_BEARER_TOKEN`.

```bash
export PROMETHEUS_URL=https://prometheus.example.com
export PROMETHEUS_BEARER_TOKEN=...                                   # OR
export PROMETHEUS_BASIC_AUTH=user:pass
```

Either `INFLUXDB_URL` OR `PROMETHEUS_URL` must be set; both is best.

## Run

```bash
npm start
```

## Tools

### InfluxDB v2 — read-only (auto-execute)
- `influxdb_health`, `influxdb_orgs_list`, `influxdb_buckets_list`, `influxdb_bucket_get`
- `influxdb_measurements_list`, `influxdb_tag_keys`, `influxdb_tag_values`, `influxdb_field_keys`
- `influxdb_flux_query` (annotated-CSV → JSON)
- `influxdb_influxql_query` (legacy 1.x query syntax for compatibility)
- `influxdb_tasks_list`, `influxdb_task_get`, `influxdb_task_runs`

### InfluxDB v2 — mutating (`{ "confirm": true }` required)
- `influxdb_write_line_protocol` (line-protocol writes — append-only metrics ingestion)
- `influxdb_bucket_create`, `influxdb_bucket_delete` (`confirm_target`)
- `influxdb_task_create`, `influxdb_task_update`, `influxdb_task_delete` (`confirm_target`), `influxdb_task_run_now`

### Prometheus — read-only (auto-execute)
- `prom_query` (instant query at a point in time)
- `prom_query_range` (range query over a [start, end] time window)
- `prom_series` (series matching a selector)
- `prom_label_names`, `prom_label_values`
- `prom_targets` (active scrape targets with health, lastScrape, scrapeDuration)
- `prom_rules` (alerting + recording rules with current state)
- `prom_alerts` (currently firing alerts)
- `prom_metadata` (metric metadata: type, help text)
- `prom_status_buildinfo`, `prom_status_runtimeinfo`, `prom_status_flags`, `prom_status_tsdb`

## Why $1000+

The InfluxDB Cloud Pro tier is $0.002/GB-hour disk + $0.09/M write requests + $0.012/100 query requests — a typical monitoring deployment is $2–10k/month. The Prometheus side, when run on Grafana Cloud / Chronosphere / Last9 / VictoriaMetrics Cloud, is $200–10k/month. Both are operationally heavy: Flux query authoring is a learned skill, scheduled-task discipline (retention windows, downsampling, materialized aggregates) is what keeps the bill manageable, and Prometheus alerting hygiene (rule-group authoring, alert-fatigue suppression) is what keeps oncall sustainable.

A specialist time-series consulting engagement (InfluxData Solutions Architecture, Grafana Labs Solutions Engineering, Promcon-affiliate consultants like Robust Perception or PromLabs) charges $20–60k for a one-quarter ingestion + alerting tuneup. An agent with this MCP can autonomously: (a) author downsampling tasks that compress 1-second raw metrics into 1-hour rollups in a long-retention bucket — saving 60–90% of storage cost, (b) catch dead alerts (firing >24h with no operator action), (c) detect drifted scrape targets, (d) write Flux + PromQL for ad-hoc analytics that engineering would otherwise file as data-platform tickets and wait two weeks for. The first month of correctly-authored downsampling tasks pays for the integration many times over.

## Security

- All tokens (`Authorization`, `Token …`, basic-auth credentials) are scrubbed from every error message before leaving this server.
- Read-only token separation for InfluxDB: leaked read token cannot write or delete.
- Mutations require `confirm: true`. Bucket / task deletes additionally require `confirm_target` to exactly match the resource name (typo guard against destructive mistakes).
- Query timeouts: `INFLUXDB_QUERY_TIMEOUT_MS` (default 60s), `PROMETHEUS_QUERY_TIMEOUT_MS` (default 30s). Runaway queries are aborted client-side and surface a clear error.
- 10MB response cap per call — large result sets surface a clear "narrow your time window or add a filter" error.
- Line-protocol writes are append-only; this MCP exposes no DELETE FROM bucket primitive (use `influxdb_bucket_delete` if you really need to discard data).
