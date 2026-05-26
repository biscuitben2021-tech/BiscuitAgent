# sre-observability-mcp

SRE and observability toolkit over **Prometheus**, **Loki**, and **Grafana** HTTP APIs, plus a
built-in SLO / error-budget calculator and multi-window burn-rate alert generator.

Designed so that a solo SRE (or an agent acting as one) can answer the core questions you would
otherwise need a paid Datadog / Grafana Cloud plan to answer:

- Are any of my services burning error budget faster than they should be?
- What's the p50 / p95 / p99 latency RIGHT NOW for service X?
- Which alerts fired in the last hour and which ones correlate?
- Given an SLO target, what burn-rate alert rules should I write?
- Which logs match this pattern at spike-time T?
- What's the golden-signal (RED / USE) snapshot for this service?

## Install

```bash
cd sre-observability-mcp
npm install
```

## Run

```bash
npm start
```

## Configure endpoints

Configure targets at runtime via `obs_configure`. No credentials are persisted to disk by this
server; they live only in memory for the duration of the process. If you need basic-auth or
bearer tokens, pass them on each configure call.

```json
{
  "tool": "obs_configure",
  "arguments": {
    "prometheus": { "url": "https://prom.example.com", "bearer": "..." },
    "loki":       { "url": "https://loki.example.com" },
    "grafana":    { "url": "https://grafana.example.com", "apiKey": "..." }
  }
}
```

## Safety posture

- All operations are **read-only** against Prometheus, Loki, and Grafana. The server never writes
  alerts, silences, or dashboards to the remote system.
- Queries have per-request timeouts (default 30s) and response size caps (5 MB).
- SSRF protection: the configured `url` fields are validated as `http(s)://`, and the server
  refuses to resolve RFC 1918 / loopback / link-local destinations unless you pass
  `allowPrivate: true` on configure (expected for on-cluster use).
- Credentials are redacted from every error surface. Error messages never echo header values.

## Tools

| Tool | What it does |
|---|---|
| `obs_configure` | Set Prometheus / Loki / Grafana endpoints + credentials for this process lifetime. |
| `obs_status` | Report configured endpoints (without leaking credentials) and their reachability. |
| `prom_query` | Instant PromQL query at time T. |
| `prom_range` | Range query (start, end, step). |
| `prom_series` | `/api/v1/series` — discover series matching matchers. |
| `prom_labels` / `prom_label_values` | Label discovery. |
| `prom_targets` | Scrape-target inventory with up/down state. |
| `prom_rules` | Alerting + recording rule inventory. |
| `prom_alerts_active` | Currently firing alerts. |
| `loki_query` | LogQL instant query. |
| `loki_range` | LogQL range query over a time window. |
| `loki_tail_snapshot` | Tail-like snapshot of the last N log lines matching a LogQL expression. |
| `loki_labels` / `loki_label_values` | Loki label discovery. |
| `grafana_list_dashboards` | Search dashboards by query / tags. |
| `grafana_get_dashboard` | Fetch a dashboard's JSON model by UID. |
| `grafana_list_alerts` | Alerting rules from Grafana unified alerting. |
| `grafana_alert_history` | Alert state transitions in a time window. |
| `slo_error_budget` | Given an SLO target and a success/total PromQL pair, compute current compliance, error budget remaining, and projected burn. |
| `slo_burn_rate_alerts` | Generate multi-window multi-burn-rate alert PromQL rules (Google SRE workbook shape) for a given SLO target + window. |
| `slo_check_fast_burn` | Is the service burning faster than the fast-burn threshold right now? |
| `correlate_alerts` | Given a time window, return alerts that fired in overlapping windows, grouped by suspected root (same service / same label set / cascading). |
| `golden_signals` | One-shot RED (rate / errors / duration) or USE (utilization / saturation / errors) snapshot built from a naming convention + your exposed metrics. |
| `red_snapshot` | Shortcut: run the RED query set against a service name and return a formatted report. |
| `use_snapshot` | Shortcut: USE snapshot for a host or cgroup. |
| `p50_p95_p99` | Compute quantiles over a histogram metric for the last N minutes. |
| `top_k_offenders` | Top-K by rate / errors / latency / saturation for the last N minutes. |
| `log_spike_analyzer` | Given a spike start time, find log patterns that grew disproportionately. |

## SLO math, briefly

For an SLO target `T` (e.g. 99.9 %), the allowable bad event ratio is `(1 - T)` (0.001).
Over a window W, **error budget consumed** is:

```
burn_rate = observed_error_ratio / (1 - T)
```

`burn_rate = 1.0` means you're spending the budget exactly as fast as allowed.
`burn_rate = 14.4` over a 1-hour window is the Google SRE workbook's fast-burn trigger for a
30-day SLO (it would exhaust 2% of the monthly budget in that hour).

`slo_burn_rate_alerts` emits the workbook's recommended multi-window pair:

- **Fast burn**: 14.4× over 1h AND 14.4× over 5m → page.
- **Slow burn**: 6× over 6h AND 6× over 30m → ticket.
- **Slow burn (long window)**: 3× over 3d AND 3× over 6h → ticket.

## Example session

```json
{"tool":"obs_configure","arguments":{"prometheus":{"url":"http://prom:9090"}}}
{"tool":"slo_error_budget","arguments":{
  "good_query":"sum(rate(http_requests_total{service=\"api\",code!~\"5..\"}[30d]))",
  "total_query":"sum(rate(http_requests_total{service=\"api\"}[30d]))",
  "target":0.999
}}
{"tool":"slo_burn_rate_alerts","arguments":{
  "slo_name":"api-availability",
  "good_selector":"http_requests_total{service=\"api\",code!~\"5..\"}",
  "total_selector":"http_requests_total{service=\"api\"}",
  "target":0.999
}}
```
