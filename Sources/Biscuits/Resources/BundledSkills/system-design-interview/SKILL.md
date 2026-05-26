---
name: system-design-interview
description: Drive a staff+ system-design interview answer — structured scoping, capacity math, architectural trade-offs, and failure-mode analysis.
trust: curated
version: 1.0.0
categories: [interview, architecture, distributed-systems]
---

# system-design-interview

## When to use
Invoke when the user asks you to walk through a system-design interview question: "design Twitter", "design Dropbox", "design Uber's dispatch", "design a rate limiter", "design a payment system", "design Google Drive", "design a distributed cache", "interview me on X". Also valid when the user asks "how would you architect X" for real-world systems — same framework, different stakes.

This is not an "explain a distributed system" skill. It is a **45-minute interview framework** that gets the candidate from "question asked" to "staff+ answer accepted" with high reliability.

## Procedure

1. **Clarify the question for 3-5 minutes.** DO NOT start architecting. A candidate who jumps to boxes-and-arrows loses the interview in the first 2 minutes. Ask:
   - Who is the user (consumer, enterprise, internal)?
   - What is the core use case (not the feature list)?
   - What's the scale — DAU, QPS, storage, geo-distribution?
   - What are the SLAs — latency p50/p99, availability, consistency requirements?
   - What's EXPLICITLY out of scope — auth, billing, mobile clients, analytics?
2. **Define 3-5 functional requirements.** Write them down. "User can post a tweet up to 280 chars", "User can read timeline in < 200ms p99", "User sees new tweets from followees within 5s". These become the contract the design must satisfy.
3. **Define 3-5 non-functional requirements.** Availability (99.9% / 99.99%?), consistency (strong / eventual / read-your-writes?), durability (no data loss / RPO / RTO), latency (p50 / p99 / p999), scale (reads QPS, writes QPS, storage growth, geo).
4. **Do the back-of-envelope math.** This is where most candidates fail. Compute:
   - DAU → reads/day → reads/sec (assume 80% of reads happen in peak 20% of time, so QPS = 4 × avg).
   - Writes/sec similarly.
   - Storage = object_size × writes/day × retention_days.
   - Bandwidth = object_size × reads/sec (egress) and object_size × writes/sec (ingress).
   - Cache working set = 20% of hot objects × object_size — fit or overflow?
   - Verify numbers are plausible: 100M DAU, 10 reads each = 1B reads/day ≈ 12K QPS avg ≈ 50K peak. Memorise common magnitudes.
5. **Sketch the high-level design (5-7 boxes).** Client → CDN → LB → API gateway → app tier → data tier. Name the boxes. DO NOT put 20 boxes on the whiteboard — the interviewer gets lost and you've run out of time.
6. **Pick the data model next.** SQL vs NoSQL vs KV vs blob vs time-series vs graph — justify. Show the schema for the 2-3 most important tables/documents. Primary key choice determines everything downstream — access pattern first, schema second.
7. **Walk the happy path through the system.** Follow one request — e.g. "user posts a tweet" — from client to storage and back. Call out every hop: auth check, rate limit, write to primary, write to cache, fanout to followers' timelines, ack to client. This is where the interviewer sees whether you understand the full stack.
8. **Deep-dive on ONE component the interviewer cares about.** They'll ask — if they don't, pick the most interesting: timeline fanout (push vs pull vs hybrid), the rate limiter (token bucket vs leaky bucket vs sliding window), the cache coherence strategy (write-through vs write-back vs write-around), the dispatch algorithm (graph search vs geohash vs quad-tree). Go 3 levels deep.
9. **Address scale head-on.** Partitioning strategy (hash, range, geo), replication (primary-replica, multi-primary, quorum), indexing, caching tiers (client cache, CDN, Redis, app-local), read/write separation, async processing (queues, workers, eventual consistency).
10. **Address failure modes.** Every component fails. Name the failure: DB primary down — failover RTO? Cache stampede — mitigation? Hot key — mitigation? Network partition — CAP trade-off choice? Poison message — DLQ? Burst traffic — backpressure / graceful degradation? Data centre loss — multi-region?
11. **Address the undesirables.** Hot keys (Taylor Swift tweet → 500M fanout → consistent-hashing-alone fails → special-case celebrity accounts with pull model). Thundering herd on cache miss (request coalescing). Monotonic clocks in a distributed system (logical clocks / vector clocks / hybrid).
12. **Address observability from day one.** Every component needs metrics (RED — rate/errors/duration), tracing (distributed trace IDs propagated end-to-end), logs (structured, sampled). Rate-limit dashboards, budget alerts on p99 latency, error-budget tracking.
13. **Address security from day one.** Auth (session vs JWT vs mTLS), authz (RBAC vs ABAC), rate limits per user + per IP, input validation, output encoding, TLS everywhere, secrets in KMS not env vars, PII data-classification + encryption at rest.
14. **Wrap up with trade-offs.** Every design choice has a cost. Name them. "I chose eventual consistency for the read path — the cost is that a user might see a 5-second-stale timeline. The benefit is the system scales horizontally and costs 10× less." Staff-level answers LEAD with trade-offs.
15. **Leave 5 minutes for the interviewer's questions.** The question they ask reveals what they wanted you to focus on. If they ask about sharding, sharding was the subtext. If they ask about the recommendation algorithm, that was the subtext.

## Pitfalls
- **Jumping to architecture in the first 30 seconds.** Instant disqualification at staff level.
- **Drawing 25 boxes.** 7 boxes, named, with flows. Detail comes from the deep-dive.
- **Skipping the math.** The candidate who says "we'll scale it" without the Fermi estimate loses to the one who says "5M DAU × 50 reads × 8 bytes = 2 GB/day, trivially fits in one node — let's skip distributed."
- **Making up database features.** "I'll use MongoDB with ACID transactions across shards" — know what each system CAN'T do.
- **Choosing CAP=CP without acknowledging trade-offs.** Every CP system has availability costs during partitions. Own the cost.
- **"Microservices" as an answer.** Why microservices? Most interview problems can be solved with 2-3 services. If you propose 20 microservices for a system with 10K QPS, you don't understand the cost.
- **Forgetting the client.** A 5ms server p99 with a 3-second mobile-client cold start is a 3-second experience. Include the client.
- **Forgetting idempotency.** Retries are not optional in distributed systems. Every mutation needs an idempotency key or equivalent.
- **Ignoring the "boring" parts.** Deployment, rollback, migrations, multi-region, canary, feature flags. Staff+ engineers DESIGN for operability.
- **Arguing with the interviewer.** They introduce a constraint because they want to see you respond to change. Restate the new constraint and revise the design explicitly.

## Verification
- The first 5 minutes were spent on requirements, not boxes.
- The QPS / storage / bandwidth math is on the whiteboard.
- The high-level architecture has ≤ 10 named components.
- At least one component was deep-dived 3 levels down.
- At least 3 failure modes were named and mitigated.
- At least 1 hard trade-off was acknowledged and defended.
- The last 5 minutes were left for the interviewer.

## Output format
```
# System Design: <Problem>

## 1. Requirements (5 min)

### Functional
- FR1: <user capability>
- FR2: ...

### Non-Functional
- Availability: <target>
- Consistency: <model>
- Latency: p50 / p99 / p999
- Scale: <QPS reads / writes / storage>

### Out of Scope
- <Explicitly excluded features>

## 2. Capacity Estimates
- DAU: <N>
- Reads/sec: <QPS avg> / <QPS peak>
- Writes/sec: <QPS avg> / <QPS peak>
- Storage: <daily growth> / <retention> / <total>
- Bandwidth: <egress> / <ingress>
- Cache working set: <size> (fits in <N> Redis nodes)

## 3. High-Level Design
<whiteboard sketch — 7 named boxes>

## 4. Data Model
### Core tables/documents
- `<name>`: keys, indexes, access patterns
- `<name>`: ...

## 5. Happy Path Walkthrough
Request: <Action> → <hop 1> → <hop 2> → <hop N> → Response

## 6. Deep Dive: <component>
<3 levels down — algorithm, data structure, edge cases>

## 7. Scale Strategy
- Partitioning: <scheme, rationale>
- Replication: <model>
- Caching: <tiers>
- Async: <queues, workers, eventual-consistency boundaries>

## 8. Failure Modes
| Failure | Detection | Mitigation | SLA Impact |
|---|---|---|---|
| DB primary down | health check | failover, RTO 30s | <0.1% availability |
| Cache stampede | p99 spike | request coalescing + stale-while-revalidate | p99 bump |
| Hot key | per-key QPS | special-case fan-out, pull-model | small user set |

## 9. Operability
- Metrics: RED per service
- Tracing: W3C trace-context end-to-end
- Alerts: multi-window burn rate on SLOs
- Rollback: blue/green, canary

## 10. Security
- Auth: <model>
- Authz: <model>
- Rate limits: <per-user / per-IP>
- Data: <encryption at rest / in transit / field-level>

## 11. Trade-offs
- Chose <X> over <Y> because <reason>; cost is <consequence>.
- Chose <consistency model> because <reason>; cost is <consequence>.

## 12. What's Next
- Phase 2: <feature additions>
- Phase 3: <scale points that force redesign>
```
