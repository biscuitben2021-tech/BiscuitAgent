---
name: data-pipeline-build
description: Build an idempotent, observable, restartable data pipeline from source to warehouse with schema evolution and data quality checks.
trust: curated
version: 1.0.0
categories: [data, etl, backend]
---

# data-pipeline-build

## When to use
Invoke when the user asks to ingest, transform, load, or move data between systems. Triggered by phrases: "ETL pipeline", "load data into", "ingest from", "sync to warehouse", "dbt model", "data pipeline", "CDC", "backfill".

## Procedure

1. **Identify the source of truth**. Is this a transactional DB (OLTP), a SaaS API, a file drop (S3/GCS), a Kafka topic, or a webhook? The source dictates the extraction pattern.
2. **Pick an extraction mode**:
   - **Full refresh** — small tables (<1M rows), dimension data. Simple, slow, always correct.
   - **Incremental by timestamp** — append-only or updates tracked by `updated_at`. Needs a high-water-mark state store.
   - **CDC (change data capture)** — logical replication / WAL / Debezium. For large mutable tables where you need deletes.
   - **Event stream** — Kafka/Kinesis topic is the source. Pipeline consumes with an offset.
3. **Write to a staging layer first**. Raw data lands in `stg_<source>_<table>` with source schema preserved + `_loaded_at`, `_source`, `_batch_id` metadata columns. Never transform during load.
4. **Make every step idempotent**. Re-running step N with the same inputs must produce the same outputs. Use `MERGE`/`INSERT ON CONFLICT`/partition-swap — never `INSERT` without a conflict rule. Tag every batch with a unique `_batch_id`.
5. **Define a schema contract**. Versioned. Breaking changes force a new `_v2` staging table + dual-write + downstream migration + old-table drop. No silent schema drift.
6. **Transform in the warehouse with dbt (or equivalent)**. Build `stg_ → int_ → fct_/dim_` layering. Tests on every model: `not_null`, `unique`, `accepted_values`, `relationships`. Custom tests for business invariants.
7. **Data quality gates**. Before promoting data, run: row-count delta (<20% day-over-day unless flagged), null-rate on key columns, referential integrity, freshness (max_loaded_at within SLA).
8. **Observability is non-negotiable**. Every run emits: start/end time, rows in, rows out, bytes, errors, cost. Ship to a job-runs table. Alert on failure AND on silent staleness (no run in N minutes).
9. **Make it restartable**. Idempotency + per-step checkpoints = resuming from failure is just "re-run the failed step." Never write state that can only be recovered by a human.
10. **Backfills are a first-class command**. Parameterise the pipeline on a date range. `run --from 2026-01-01 --to 2026-01-07` must work and produce identical output to the original runs.

## Pitfalls
- Storing API keys in DAG source. Put them in a secrets manager, reference by name.
- `SELECT *` in transformation queries — schema changes break you silently.
- No timezone discipline. Store all timestamps as UTC. Convert at the edge.
- Using `NOW()` in a deterministic pipeline. Pass `run_timestamp` as an argument.
- Transforming in staging. Staging is raw. One responsibility per layer.
- No dead-letter queue for bad rows. They get dropped and you never know.
- Pulling from a production OLTP during business hours with no read replica.
- Assuming your source is append-only when it isn't — test with a row-level hash comparison.

## Verification
- Rerun the last 24h of the pipeline — output is byte-identical (check row hashes).
- Drop a row in source mid-pipeline; next run repairs it.
- Freshness alert fires when you pause the extractor for longer than SLA.
- Schema-evolution test: add a non-nullable column to source, confirm pipeline fails loudly (not silently).
- Backfill 7 days — total cost, rows, and result matches the daily runs summed.

## Output format
Deliver: (1) architecture diagram (source → stg → int → fct), (2) dbt project or Airflow/Prefect DAG, (3) schema contract YAML, (4) runbook with backfill command + incident playbook.
