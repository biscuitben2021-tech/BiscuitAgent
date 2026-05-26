---
name: idempotency-design
description: Design idempotent writes so retries, network failures, and duplicate events can't corrupt state or double-charge customers.
trust: curated
version: 1.0.0
categories: [backend, reliability, api]
---

# idempotency-design

## When to use
Invoked when the user asks to design a payment API, event handler, webhook receiver, message-queue consumer, or any write endpoint that might be retried. Triggered by phrases: "idempotency", "idempotent", "at-least-once", "exactly-once", "duplicate events", "retry-safe", "Stripe-style idempotency key", "webhook dedup".

## Procedure

1. **Classify the write.** (a) Naturally idempotent — upserts keyed by a business identifier, state-machine transitions that ignore no-op moves. (b) Needs dedup — anything that issues side effects (charge, send email, create resource). (c) Non-idempotent by construction — operations that consume state (decrement counters, pop from queues). Category drives the design.
2. **Idempotency key is client-chosen, not server-generated.** The client passes an `Idempotency-Key` header (UUID or deterministic content-hash). Server-generated keys defeat the point — the client can't retry the same key after a timeout.
3. **Store key → (response status, response body, timestamp).** First request computes the result and writes both the side effect AND the response to the idempotency table atomically. Subsequent requests with the same key return the stored response WITHOUT re-executing.
4. **Scope the key.** The key is scoped per (customer_id, endpoint). Different endpoints with the same key from the same customer are independent. Two customers using the same key string are independent. State this in the API contract.
5. **Retention window.** 24 hours is a reasonable default. Long enough that client retries always hit; short enough that the table stays manageable. Document the window; clients time their retry logic against it.
6. **Parameter-mismatch detection.** If a second request arrives with the same key but DIFFERENT parameters, return 422 (semantic error) — not the cached response. This catches client bugs where keys are reused incorrectly. Store a hash of the parameters alongside the response for comparison.
7. **In-flight collision.** Two concurrent requests with the same key race. Pick ONE strategy: (a) lock — the second request blocks until the first completes (use a DB row-level lock or Redis SETNX). (b) 409 — return conflict to the second, let the client retry after the first finishes. Pick one and implement consistently.
8. **Atomicity of write + key.** The side effect and the idempotency record MUST be written in a single transaction. If you write the side effect first, a crash leaves a replayable state; if you write the key first, a crash leaves a ghost key. Put both in the same transaction or use a staged-write pattern with outbox.
9. **For external side effects (payment, email, webhook), use an outbox.** Commit the intent to the outbox in the same transaction as the idempotency key. A separate worker delivers the side effect. The worker itself must be idempotent against the downstream API.
10. **Downstream idempotency.** When you call an external API (Stripe, SendGrid, Twilio), pass their own idempotency key. Stripe accepts `Idempotency-Key`; most modern APIs do. Chain keys: your customer's key → your outbox record ID → the downstream provider's key. One coherent trace.
11. **Event-stream consumers — dedup by (source, event_id).** Kafka / Kinesis / SNS at-least-once delivery means you WILL see duplicate events. Store a high-water mark per partition, or a Bloom filter of recent event IDs, or a dedup table with TTL.
12. **Make the happy path cheap.** Idempotency lookups run on every request. Use an indexed lookup (primary key on idempotency_key). Don't add latency to the 99% case.

## Pitfalls
- **Server-generated keys.** Defeats retry-safety. The client can't re-request if the first response was lost.
- **Key-per-request (timestamp or UUID-per-retry).** The client must generate the key once and reuse on retries.
- **Returning stored response on parameter mismatch.** Hides client bugs. Return 422.
- **Side-effect-then-key ordering without atomicity.** A crash between leaves an inconsistent state — retrying the request repeats the side effect.
- **Retention too short.** 1-hour retention means a flaky client with long backoff will re-execute. Default 24h.
- **Forgetting event-stream dedup.** At-least-once sources always duplicate. Downstream must dedup or accept corruption.
- **Downstream API without chained keys.** Your API is idempotent but your call to Stripe creates two charges because you didn't pass their idempotency key.
- **Locks without timeouts.** A crashed first request holds the lock forever. Always time-bound.

## Verification
- Each write endpoint is classified (naturally idempotent / needs-dedup / non-idempotent).
- Idempotency key is client-chosen via header.
- Key is scoped per (customer, endpoint).
- Retention window is documented.
- Parameter-mismatch returns 422 with stored-hash comparison.
- In-flight collision strategy is chosen and documented.
- Side-effect + key are atomic (transaction or outbox).
- External side effects pass downstream idempotency keys.
- Event-stream consumers dedup by (source, event_id).

## Output format
Design document with: Classification table (endpoint → category), Idempotency contract (key format, scope, retention, response semantics), Storage schema (idempotency_keys table), Collision resolution strategy, Outbox pattern (if external effects), Downstream chaining, Event-stream dedup approach, Test matrix (happy path / retry / concurrent collision / parameter mismatch / downstream failure).
