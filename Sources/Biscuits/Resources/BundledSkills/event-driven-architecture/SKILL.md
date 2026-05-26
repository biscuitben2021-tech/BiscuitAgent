---
name: event-driven-architecture
description: Design event-driven systems where publishers and consumers evolve independently without corrupting the shared ledger of facts.
trust: curated
version: 1.0.0
categories: [backend, architecture, reliability]
---

# event-driven-architecture

## When to use
Invoked when the user asks to design an event bus, pick a message broker, plan Kafka topics, move from synchronous HTTP to async events, or untangle a microservice fan-out. Triggered by phrases: "event-driven", "event bus", "Kafka topic", "pub/sub", "event sourcing", "CDC", "saga", "outbox pattern".

## Procedure

1. **Events are facts, not commands.** An event is "X happened" (past tense, immutable). A command is "do X" (imperative, targeted). Events go on the bus; commands go via RPC/HTTP. Conflating them creates a distributed-monolith where every producer needs to know every consumer.
2. **Name events by the business fact, not the technical effect.** `OrderPlaced` not `InsertOrderRow`. `PaymentAuthorized` not `ChargeCreditCard`. The technical effect belongs to the consumer; the fact belongs to the producer. If you rename your DB table, the event name should not change.
3. **One event, one topic, multiple consumers.** A topic is a stream of events of one type. Consumers subscribe; new consumers don't notify producers. If a new consumer requires a producer change, the event schema is too narrow — broaden the schema, not the topic count.
4. **Schema with evolution rules.** Every event has (a) an explicit schema (Avro / Protobuf / JSON Schema), (b) a version, (c) backward-compatibility rules (new fields optional with defaults; never remove or rename). Register schemas in a schema registry; reject publish on schema violation. Prevents the distributed deserialization-failure cascade.
5. **Outbox pattern for transactional publish.** Writing to the DB and publishing to the bus in two separate operations is a lost-message bug waiting to happen. Write the event to an `outbox` table in the same DB transaction as the business write. A separate worker polls the outbox and publishes to the bus. Delete (or mark sent) after confirmed publish. Guarantees at-least-once delivery even on broker outage.
6. **Idempotent consumers.** At-least-once delivery means duplicates will happen. Every consumer must handle the same event twice without double-effect. Use a dedup table keyed on `(source, event_id)` with TTL, or design operations to be naturally idempotent (upsert by business key, state-machine transitions that ignore no-op moves). See also the `idempotency-design` skill.
7. **Ordering — only where it matters, only at partition granularity.** Global ordering across a topic is expensive and often unnecessary. Order only within a partition key (e.g., `userId`) where the business cares about sequence. Cross-partition ordering is a consumer-side reconstruction problem if it's needed at all.
8. **Dead letter queue (DLQ) is mandatory.** A consumer that can't process an event must not retry forever — that poisons the partition. After N retries (typically 3-5 with exponential backoff), shunt to a DLQ. Alert on DLQ depth. A DLQ without alerting is just an invisible data-loss bucket.
9. **Replay capability.** Production incidents eventually require re-processing events. Store events long enough to replay (Kafka default: 7 days; consider 30+ for critical streams). Consumers must be replay-safe (idempotent + no "wall clock" dependencies that fail on old events).
10. **Events carry enough state to act, but not a full snapshot.** "Thin" events (just an ID) force consumers to fetch — couples them to the producer's API. "Fat" events (full entity) eliminate fetches but bloat the topic and encode consumer-specific needs. Default: include the ids + key fields + event-specific deltas. Consumers fetch what they need for edge cases.
11. **Saga for multi-step workflows.** A sequence of events spanning services (order → payment → inventory → shipping) is a saga. Each step emits an event; a saga coordinator listens and compensates on failure. Compensation is explicit: `PaymentAuthorized` → `PaymentRefunded` on downstream failure. Do NOT use distributed transactions (2PC); they don't work across independent services.
12. **CDC (change data capture) as a bridge, not a replacement.** CDC from a DB transaction log (Debezium, AWS DMS) is useful for bootstrapping events from a legacy system. It's not a substitute for domain events — CDC leaks schema; domain events encode intent. Use CDC to migrate; design domain events for the long run.

## Pitfalls
- **Events as commands.** `UserShouldBeEmailedWelcome` is a command with event syntax. Rename to `UserRegistered`; the email service subscribes and decides.
- **Breaking schema change.** Removing or renaming a field breaks every consumer. Schema registry + compatibility rules prevent this.
- **Publishing without outbox.** Broker outage or process crash between DB write and broker publish = silent data loss.
- **No DLQ.** Poison message blocks a partition forever. Consumer lag climbs; pager fires; one message takes down the stream.
- **Assuming global order.** Kafka guarantees order within a partition, not across. If your logic requires cross-partition order, the design is wrong.
- **No replay.** Production incident requires reprocessing the last 24h. Events were already garbage-collected. Data loss becomes permanent.
- **Fat event with PII.** Full-user-object events propagate PII to every subscriber, multiplying your compliance surface area.
- **Sync HTTP within an event handler.** Couples the consumer's availability to the producer. Use the bus all the way down, or accept bounded retries + DLQ for the sync call.

## Verification
- Every event name is in past tense, business-level.
- Every event has a registered schema with versioning + compatibility rules.
- Producers use the outbox pattern (or native transactional publish).
- Every consumer is idempotent (dedup table or naturally idempotent).
- Ordering requirements map to partition keys.
- DLQ exists + is alerted on depth.
- Replay window is documented.
- Multi-step workflows use a saga with explicit compensations.

## Output format
Event architecture document: Event catalog (name / schema / partition key / producer / consumers), Topic design (topics / partitions / retention), Schema governance (registry + compatibility rules), Outbox pattern integration, Idempotency contract for consumers, DLQ strategy + alerting, Replay runbook, Saga map for multi-step workflows, Rollout plan (topic-by-topic migration order).
