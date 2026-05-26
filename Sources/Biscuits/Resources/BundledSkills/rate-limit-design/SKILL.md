---
name: rate-limit-design
description: Design rate limiters that protect the system without strangling legitimate users — pick the right algorithm, scope, and response semantics.
trust: curated
version: 1.0.0
categories: [backend, reliability, api]
---

# rate-limit-design

## When to use
Invoked when the user asks to add rate limiting to an API, design abuse protection, throttle a consumer, or pick between token bucket / leaky bucket / fixed window / sliding window. Triggered by phrases: "rate limit", "throttle", "token bucket", "leaky bucket", "429", "quota", "abuse protection".

## Procedure

1. **Name the threat model.** Rate limiting is a control — it must correspond to a threat. (a) Cost control — expensive LLM / compute calls. (b) Abuse prevention — scraping, credential stuffing, spam. (c) Fairness — prevent one tenant from starving others. (d) DoS mitigation — absorb bursts without falling over. The algorithm and limits follow the threat, not the other way around.
2. **Pick the scope.** Per-IP, per-user, per-API-key, per-tenant, per-endpoint, or a composite (`user × endpoint`). Per-IP alone is broken behind NAT/CGNAT (mobile carriers share IPs across thousands of users). Default to per-authenticated-principal; fall back to per-IP only for unauthenticated traffic, and expect collateral damage.
3. **Pick the algorithm against the traffic shape.** (a) Token bucket — bursty traffic with sustained rate; refills continuously. (b) Leaky bucket — smooths output rate; good for downstream protection. (c) Fixed window — simple, cheap, has boundary-effect spikes at window edges (2× limit in a 2-second straddle). (d) Sliding window log — exact, memory-hungry. (e) Sliding window counter — approximation of log with constant memory. Default to token bucket for user-facing, sliding window counter for aggregate caps.
4. **Choose limits from real traffic, not intuition.** Measure p50 / p95 / p99 of legitimate traffic over a representative window. Set the limit at ~2× the p99 of legitimate traffic. Lower → false positives; higher → no protection. If you don't have data, start permissive (10× your intuition) and tighten with observation.
5. **Two-tier limits.** Short-window (per-second, protects against bursts) AND long-window (per-hour or per-day, protects against slow-drip abuse). A single window is evadable: a fast limit lets a drip attacker extract all day; a slow limit doesn't stop a burst.
6. **Centralized store for multi-instance.** In-memory per-instance counters do not share state — a 10-instance fleet with a 100 req/s per-user limit becomes a 1000 req/s limit in practice. Redis with atomic `INCR` + `EXPIRE` (or `CL.THROTTLE` from redis-cell) is the standard. Keep the TTL short; large keyspaces blow up Redis memory.
7. **Return 429 with `Retry-After` and `X-RateLimit-*` headers.** `Retry-After: <seconds>` (or HTTP-date) tells the client when to retry. `X-RateLimit-Limit`, `X-RateLimit-Remaining`, `X-RateLimit-Reset` let clients self-throttle. Missing these headers makes clients retry immediately, burning the limit.
8. **Fail open under partial outage.** If Redis is down and you fail closed, legitimate users see 429s. If you fail open, abusers get through during the outage. For most APIs, fail open is correct — outages are rare and short, abuse during an outage is bounded. Log every fail-open decision so ops can quantify exposure.
9. **Distinguish deny from throttle.** Rate limiting returns 429 (client slows down and retries). Authorization failures return 403 (client stops trying). A WAF-style block returns 403. Don't conflate these — monitoring and client UX diverge.
10. **Cost-aware (weighted) rate limiting.** Not all endpoints are equal. A search endpoint that fans out to 10 databases costs more than a health-check. Assign a weight to each endpoint; decrement the bucket by the weight. `POST /search` might cost 10 tokens; `GET /ping` costs 1.
11. **Whitelist + quota overrides.** Internal services, partners, admins bypass or get elevated limits. Store overrides in config; never in code. Default: internal traffic is out-of-scope for rate limiting, but measure it so it doesn't hide a regression.
12. **Expose the limit in the API contract.** Documentation states the limit, the scope, the window, the response semantics. Undocumented limits are a client-relations bug — they find out by getting 429, which never becomes a good conversation.

## Pitfalls
- **Per-IP limits behind CGNAT.** Mobile carriers NAT thousands of devices to one IP. Per-IP limits = all mobile users share a quota.
- **Fixed window boundary spike.** A 100 req/min limit allows 100 requests at t=59s and another 100 at t=60s — effectively 200 req in 2 seconds. Use sliding window if bursts matter.
- **Per-instance in-memory counter.** Multiplies the limit by the instance count. Works in dev; fails in prod.
- **No `Retry-After` header.** Clients retry in a tight loop. 429 response count goes up, limit stays saturated.
- **Fail-closed when the store is unreachable.** A Redis outage becomes a service outage.
- **Same limit on all endpoints.** A read-heavy endpoint shares budget with a write endpoint that costs 100× more.
- **Rate-limit response blocked by CORS.** Preflight OPTIONS gets 429 with no CORS headers; browser swallows the 429 and the app shows "network error". Add CORS headers to the 429 response.
- **Resetting on deploy.** Counters in in-memory store reset on every deploy, nullifying long-window limits. Redis (or equivalent) persists across deploys.

## Verification
- Threat model is named and drives the chosen algorithm.
- Scope is per-principal (not per-IP) for authenticated traffic.
- Algorithm is picked against measured traffic shape, not default.
- Two-tier limits (short + long window) are in place.
- Centralized store is used for multi-instance deployments.
- 429 responses include `Retry-After` + `X-RateLimit-*` headers.
- Fail-open behavior on store outage is decided and logged.
- Endpoint weights reflect cost asymmetry.
- Limits documented in the API contract.

## Output format
Rate-limit design document: Threat model, Scope, Algorithm choice + rationale, Limits table (endpoint / window / cap / weight), Response schema (status + headers + body), Store choice (Redis / in-memory / DB), Fail-mode (open / closed) + rationale, Whitelist/override mechanism, Client-facing documentation snippet, Test matrix (burst / sustained / cross-window / store-outage).
