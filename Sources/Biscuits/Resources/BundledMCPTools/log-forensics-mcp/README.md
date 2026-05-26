# log-forensics-mcp

Stream-ingest very large log files (tested up to 8 GB on a 16 GB Mac), parse into structured records, and answer the questions a human asks during an incident: "what changed at 3:42am?", "which endpoints 5xx'd most?", "is this error new?", "show me every line around this request-id across all services."

## Why this is worth $1000

Incident cost scales with MTTR. A senior SRE billing at $250/hour spent 4 hours grep-piping 8 GB of nginx + k8s + application logs across three services during a Sunday morning outage is a $1000 problem. This tool ingests, indexes, and answers the four questions above in under 5 minutes per incident. That's the $1000. It does not call a cloud service, does not require a Splunk/Datadog license, does not leak logs off the machine.

## Install

```bash
cd "MCP tool/log-forensics-mcp"
npm install
```

## Tools (16)

### Ingestion

- `log_ingest_file` — stream a single file (plain / .gz / .bz2) into an indexed SQLite store. Streams line-by-line so 10 GB files do not blow memory. Returns row count, detected format, parse success rate.
- `log_ingest_dir` — recursively ingest a directory, auto-detecting format per file
- `log_ingest_stdin` — ingest a piped stream (e.g. `kubectl logs … | ingest`)
- `log_sources_list` — sources ingested in this workspace
- `log_source_delete` — drop a source and reclaim space

### Parsing / formats

Auto-detected formats: nginx combined, nginx JSON, Apache common/combined, syslog (RFC3164/5424), journald JSON, kubectl json, docker-logs, AWS CloudWatch JSON, generic `LEVEL TIMESTAMP MESSAGE`, arbitrary JSON with configurable `timestamp_field`/`message_field`, plain text (timestamp inferred from leading ISO-8601).

- `log_format_sniff` — inspect first 100 lines, return detected format + confidence
- `log_format_override` — attach a custom regex extractor to a source

### Query

- `log_search` — full-text search with time-range filter, source filter, regex support, max_results cap
- `log_tail` — last N lines per source
- `log_around` — N lines before + after a timestamp or a request-id
- `log_timeline` — bucketed count-per-minute/hour over a time range, grouped by level/status/source
- `log_correlate` — given a request-id or trace-id, find every line across every source that references it (chronologically ordered)

### Pattern mining

- `log_pattern_mine` — cluster lines by structural similarity (drain3-lite), return top N templates with counts and first/last occurrence
- `log_error_summary` — top N error patterns, their frequency, first seen, last seen — with "is this new since X?" flag
- `log_anomaly_detect` — per-minute rate of error/WARN/5xx against a rolling-7-day baseline, flag >3σ
- `log_endpoint_stats` — for nginx/apache: per-endpoint request count, p50/p95/p99 latency, 4xx rate, 5xx rate

## Safety

- Read-only by design — never writes back to ingested files
- SQLite index lives in `~/.log-forensics-mcp/<workspace>/` at 0600
- 10-minute hard timeout on any single ingest; partial index is retained
- SSRF / exfil concerns: the server never makes outbound network calls. Ingestion is local filesystem + stdin only.

## Example session

```
> log_ingest_file path="/var/log/nginx/access.log.5.gz"
Ingested 2,847,102 lines in 48s. Format: nginx_combined (confidence 0.98)

> log_timeline start="2026-04-23T03:30:00Z" end="2026-04-23T04:00:00Z" bucket="minute"
03:32  127 OK   0 err
03:33  134 OK   2 err
03:34  131 OK   1 err
03:35  498 OK  47 err   <-- spike
03:36 1201 OK 412 err   <-- spike continues
...

> log_correlate key="7a3f-9b21-e2c4"
[2026-04-23T03:35:14Z] nginx:  POST /api/checkout "7a3f-9b21-e2c4" 502 0.031
[2026-04-23T03:35:14Z] payments-svc: WARN acquiring db conn pool exhausted
[2026-04-23T03:35:14Z] postgres: connection refused: too many clients
```

## License

MIT
