---
name: observability-setup
description: Stand up observability for a service — SLIs from the four golden signals, SLOs with error budgets, burn-rate alerts, layered dashboards, structured logs with request IDs.
trust: curated
version: 1.0.0
categories: [operations, reliability, infrastructure]
---

# observability-setup

## When to use
Invoke when the user says "add observability", "set up monitoring", "we have too many alerts", "we have no alerts", "SLI / SLO", "our dashboards are useless", "we got paged but nothing was wrong", "define our error budget", "instrument this service", "golden signals". Works for greenfield services, services inheriting chaos from a predecessor, and services trying to reduce alert fatigue.

## Procedure

1. **Decide the SLIs from the four golden signals.** For every user-facing service, four questions answer the "is it working" problem. Pick an SLI for each:
   - **Latency** — how long requests take. Use p95 or p99 of the request duration, split by endpoint class. NEVER use average — one 10-second tail request cancels out a thousand fast ones in the average.
   - **Traffic** — how much the system is being asked to do. Requests per second, messages per second, sessions per second. Usually not an alert source but essential for context.
   - **Errors** — how often the system fails. Ratio of failed requests to total requests, not raw count (raw counts scale with traffic and become meaningless).
   - **Saturation** — how full the system is. CPU utilisation, memory, queue depth, connection-pool usage. "Full" is a function of the resource — CPU >80% is dangerous; memory >80% is fine unless it's climbing; queue depth should be near-zero in steady state.
   These four map to every production system. If you can't name one per category, you don't have observability yet — you have telemetry noise.
2. **Define SLOs FROM the SLIs, in user-facing terms.** An SLI is a measurement; an SLO is a promise: "99.9% of requests complete in under 200ms over a 28-day rolling window". SLOs must be (a) achievable, (b) aspirational, (c) budget-defining. Don't set 99.99% if you ship code daily; you'll be out of budget by Tuesday. Start with a month of actual measurement, pick a number the service has been hitting 80% of the time, and set the SLO at a value ~one step better. Ratchet up quarterly.
3. **Every SLO defines an error budget.** 99.9% SLO = 0.1% error budget = 43.2 minutes per month. That budget is the unit currency of reliability conversations. Use it: "Can we ship this risky change? We have 30 minutes of budget left this month." If the team burns budget every month without consequences, the SLO is theater.
4. **Alert on SLO BURN RATE, not on raw thresholds.** "Alert if p95 > 200ms for 5 minutes" = noisy; p95 bounces around. "Alert if we've burned 2% of the monthly error budget in the last 1 hour" = signal. Use multi-window multi-burn-rate (MWMBR) alerts per Google SRE:
   - **Fast burn:** consuming 14.4x the normal burn rate over 1h (= 2% of budget in 1h) AND 2.16x over 5m. Page immediately.
   - **Slow burn:** consuming 6x the normal rate over 6h (= 5% of budget) AND 3x over 30m. Ticket (not a page).
   This catches both sudden outages AND slow leaks. Single-window threshold alerts catch neither well.
5. **Structured logs, never free-text.** Log lines should be JSON with a consistent schema: `timestamp, level, service, request_id, user_id, trace_id, event, message, attrs{...}`. Free-text logs are searchable by grep only; structured logs are queryable by field. The investment pays back the first time a log-aggregation query takes 30 seconds instead of 30 minutes.
6. **Every request gets a request ID, propagated end-to-end.** Accept an incoming request-id header (W3C `traceparent` preferred; `X-Request-ID` as a fallback). Generate one if absent. Attach it to every log line and every downstream request. A production incident with request IDs is an afternoon of work; without them it's a week.
7. **Distributed tracing only for >2 hop services.** A 2-service system benefits modestly from distributed tracing but the data volume overhead isn't great. A 5+ service system CANNOT be debugged without tracing — the request path is unknowable from logs alone. Sample at 1-10% for normal traffic; oversample (100%) requests with `status >= 500` and requests slower than p99. Head-based sampling is cheap and easy; tail-based requires a collector but catches the tails you actually need.
8. **Dashboards are layered, not flat.** Three tiers:
   - **Service overview** (one screen): four golden signals over the last 24h, error budget remaining for the month, deploys overlaid as annotations. Designed for "is it on fire right now" at a glance.
   - **Service detail:** per-endpoint breakdowns, per-dependency breakdowns, per-version breakdowns (canary vs stable). Designed for "where is the problem".
   - **Deep-dive:** per-query SQL histograms, per-cache hit rate, per-queue consumer lag. Designed for "why is this endpoint slow".
   If a dashboard has more than ~12 panels, it's a deep-dive. Overview dashboards should be scannable in 5 seconds.
9. **Log levels that match ops reality.** Four useful levels only:
   - **ERROR:** a user request failed OR a background job failed. Always actionable. Every ERROR should be investigatable; if an ERROR fires thousands of times per minute and nobody investigates, it's not an ERROR.
   - **WARN:** something is degraded but recovered (retry succeeded, fallback path used). Not individually actionable but the RATE is — alert on WARN rate changes.
   - **INFO:** state transitions (service started, config reloaded, user logged in). Useful for audit / forensics.
   - **DEBUG:** everything else. Disabled in production by default; toggled on per-request via a header for targeted debugging.
   Skip TRACE, FATAL, NOTICE, CRITICAL. They're noise that every team invents its own meaning for.
10. **Configure retention differently per data type.** Metrics: 13 months (for year-over-year comparison). Logs: 30 days hot, 90 days warm, delete at 1 year (longer if regulated). Traces: 7-14 days; traces are huge and mostly noise after the incident is resolved. Match cost to the query-frequency curve.
11. **Synthetic monitoring catches what real traffic doesn't.** A single `GET /health` from an external location every 30s catches: DNS failures, cert expiry, global CDN routing issues, load-balancer misconfigs. Real-user monitoring (RUM) catches client-side issues (slow pages, JS errors) that your backend metrics don't see.
12. **Test the alerts before you ship them.** A new alert that fires during a synthetic failure and pages the right oncall is a real alert. A new alert that "should" fire and has never been tested is theater. Run a chaos drill: kill a pod, flip a flag, partition the network. If the expected alert doesn't fire within its SLO for detection, the alert is broken.

## Pitfalls
- Alert on CPU %. CPU is a saturation signal, not a failure signal. High CPU with zero errors and low latency = everything is fine, the service is doing work. Alert on the user-visible symptom, not the cause.
- Metrics-based alerts on rare events. "Alert if any 5xx fires" on a service that does 10 req/sec produces false positives every deploy. Alert on RATE, not COUNT.
- "We have logs, we have metrics" as a substitute for SLOs. Having data doesn't mean you have observability; having the RIGHT data answering the RIGHT questions does.
- Alerts that are "FYI" or "informational". If it doesn't require action, it's a dashboard panel, not an alert. Every alert should have a documented runbook. Alerts without runbooks are debt.
- Too many dashboards. Each team creates their own; nobody can find anything. Curate: one canonical overview per service; everything else is "scratch" and labeled as such.
- Unbounded cardinality in metric labels. Tagging a metric by `user_id` blows up the time-series count into millions. Hard cap at O(100) values per label; use logs (low-cost per event) for high-cardinality attribution.
- "Log everything" as a policy. Log volume is not a reliability signal. Log at the granularity you'll actually query. Logging every request's response body in production is a security risk AND a cost sink.
- Sampling logs instead of sampling traces. Logs are per-event; if you sample them, you lose the rare-event signal that matters most. Sample traces (head or tail); log everything that matters.
- Deploys not annotated on dashboards. Correlation between a deploy and a latency spike is invisible if the deploy isn't on the chart. Free fix; consistently skipped.
- Silent rate-limiting or quota exhaustion. If your metrics backend drops points because you exceeded cardinality or ingestion quota, your dashboards LIE. Alert on the ingestion path itself.
- On-call rotation with no handoff doc. On-call who doesn't know the runbooks is on-call in name only. Incident response requires ramp.

## Verification
- Four SLIs defined per service (latency, traffic, errors, saturation).
- SLOs set per SLI with explicit rolling window and error budget.
- Multi-window multi-burn-rate alerts configured per SLO (at least 2 burn rates).
- Every alert has a runbook URL in its annotations.
- Service overview dashboard fits on one screen and renders in <3s.
- Structured logging is on with request_id propagation verified end-to-end.
- Distributed tracing is enabled for services with ≥3 hops; sampling rates documented.
- Deploys appear as annotations on the overview dashboard.
- A chaos drill has fired each critical alert within the last quarter.
- Retention policies match data type (metrics 13mo, logs 30d hot, traces 14d).

## Output format
```
# Observability Setup: <Service name>

## Service Overview
- **Owner:** <team>
- **Criticality:** <tier 0 / 1 / 2>
- **Traffic profile:** <RPS peak / avg>
- **Dependencies (downstream):** <list>
- **Dependents (upstream):** <list>

## SLIs (Golden Signals)

### Latency
- **Definition:** p95 of request duration, excluding status 4xx, over 5-minute windows
- **Query:** `<PromQL / LogQL / SQL>`
- **Current baseline:** <value>ms

### Traffic
- **Definition:** successful requests per second
- **Query:** `<...>`
- **Current baseline:** <RPS>

### Errors
- **Definition:** (requests with status 5xx) / (all requests), over 5-minute windows
- **Query:** `<...>`
- **Current baseline:** <error rate>

### Saturation
- **Definition:** <resource-specific; e.g., connection pool utilisation, queue depth, CPU>
- **Query:** `<...>`
- **Current baseline:** <value>

## SLOs
| SLI | Target | Window | Error Budget |
|---|---|---|---|
| Latency (p95) | <200ms | 28d rolling | 43.2 min/mo |
| Error rate | <0.1% | 28d rolling | 43.2 min/mo |
| Availability (health endpoint) | 99.9% | 28d rolling | 43.2 min/mo |

## Alerts (multi-window multi-burn-rate)

### Latency SLO fast burn
- **Condition:** p95 latency exceeding threshold such that we burn 2% of monthly budget in 1h AND 2.16× rate in 5m
- **Severity:** page
- **Runbook:** <URL>

### Latency SLO slow burn
- **Condition:** ... 5% of budget in 6h AND 3× rate in 30m
- **Severity:** ticket
- **Runbook:** <URL>

### Error-rate SLO fast burn / slow burn
- <same pattern>

### Availability SLO fast burn / slow burn
- <same pattern>

## Dashboards
- **Overview:** <URL> — one screen, four golden signals, 24h view, deploys annotated
- **Service detail:** <URL>
- **Deep-dive:** <URL>

## Logging
- **Format:** JSON structured, shipped via <agent>
- **Schema:** `timestamp, level, service, env, request_id, user_id, trace_id, event, message, attrs`
- **Retention:** 30d hot, 90d warm, 365d cold
- **PII policy:** no payload bodies; user IDs hashed; email / phone filtered at source

## Tracing
- **Backend:** <Jaeger / Tempo / Honeycomb / ...>
- **Propagation:** W3C traceparent, fallback X-Request-ID
- **Sampling:** 1% head-based; 100% of errors and slow requests via tail
- **Retention:** 14 days

## Runbooks Linked
- [ ] <alert name> → <runbook URL>
- [ ] <alert name> → <runbook URL>
- [ ] ...

## Chaos Drills
- **Last drill:** <date> — <outcome>
- **Next drill:** <scheduled date> — scenario: <e.g., kill primary DB>

## Known Gaps
- <gap 1 — e.g., no SLO yet on async job latency>
- <gap 2 — e.g., trace sampling is head-only, missing tail-based for errors>
```
