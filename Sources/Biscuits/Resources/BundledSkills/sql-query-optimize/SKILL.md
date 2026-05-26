---
name: sql-query-optimize
description: Tune slow SQL queries — read EXPLAIN, add the right index (not any index), rewrite JOINs in the right order, validate on production-scale data.
trust: curated
version: 1.0.0
categories: [database, performance, engineering]
---

# sql-query-optimize

## When to use
Invoke when the user says "this query is slow", "p95 query latency", "full-table scan", "N+1", "add an index", "EXPLAIN", "why is the optimizer doing X", "table lock timeout", "long-running query". Works for PostgreSQL, MySQL/MariaDB, SQLite, and with caveats for SQL Server / Oracle. Not a substitute for rearchitecting — but solves 80% of "slow query" tickets before rearchitecting is justified.

## Procedure

1. **Get EXPLAIN on the actual query with production-representative data first.** Don't tune on dev data — a 10k-row dev table and a 10M-row prod table have different plans. The #1 cause of "the fix worked in staging and failed in prod" is plan divergence from data-volume divergence. If you can't touch prod, get a PROD-SCALE REPLAY dataset or an anonymized snapshot; a 10% sample of prod beats a 100% copy of dev.
2. **Read EXPLAIN for TWO things: cost AND row estimate.** The cost number alone means nothing; the row estimate is what betrays bad plans. If EXPLAIN says "estimated rows: 50" but `COUNT(*)` says 500K, the optimizer is making decisions on fiction. Fix: run `ANALYZE <table>` (Postgres) / `ANALYZE TABLE <table>` (MySQL) / `UPDATE STATISTICS` (SQL Server). Stale statistics are the second most-common cause of bad plans after missing indexes.
3. **Use EXPLAIN ANALYZE, not just EXPLAIN, for the real numbers.** `EXPLAIN` is the planner's GUESS; `EXPLAIN ANALYZE` actually runs the query and returns measured timings and row counts per operator. Compare estimated rows to actual rows — a 10x discrepancy is the optimizer's cry for help (usually statistics, sometimes correlated predicates the planner can't see).
4. **Classify the bottleneck before touching anything.** Read the plan top to bottom and find the operator with the largest `actual time`. One of:
   - **Seq scan / table scan on a large table** — missing index OR the index exists but can't be used (leading column, function wrap, type coercion). See step 5.
   - **Nested loop with many outer rows** — the optimizer thought the inner side was small; actual isn't. Usually a statistics problem; occasionally join order.
   - **Hash join spilling to disk** — `work_mem` too small OR the build side is larger than estimated. Increase memory or rewrite to reduce build-side cardinality.
   - **Sort spilling to disk** — need an index to satisfy ORDER BY, or need more memory. `EXPLAIN ANALYZE` reports "external merge sort: xK kB" — that's disk.
   - **Filter after scan** — index exists but predicate isn't sargable. See step 7.
   - **Hash aggregate / group spilling** — similar to sort spill; either memory or pre-aggregation.
   Name the bottleneck out loud before proposing a fix. "The query is slow" is not a diagnosis.
5. **If a table scan is the issue, the fix is not always "add an index."** Four sub-questions before hitting `CREATE INDEX`:
   - Would an index even be selective? An index on a boolean column with 50/50 distribution is useless — the planner will (correctly) seq-scan. Selectivity rule-of-thumb: index is only useful if the predicate filters to <10% of rows.
   - Does an index already exist that should be usable? Check with `\d <table>` (Postgres) or `SHOW INDEX FROM <table>` (MySQL). If one exists and ISN'T being used, move to step 7 (sargability).
   - Is the column a JOIN column or a WHERE column? Both benefit from indexes, but the composite-index ordering matters — put WHERE columns before JOIN columns in multi-column indexes, and highest-selectivity column first.
   - Would a COVERING index (INCLUDE clause, or just adding the SELECT columns to the index) turn this into an index-only scan? Often a 10x win on read-heavy workloads at the cost of write throughput.
6. **Design the index for the query's three sorted sections: WHERE, ORDER BY, SELECT.** Order within a composite index:
   1. Equality predicates in WHERE (`col = ?`)
   2. Range predicates in WHERE (`col > ?`, `BETWEEN`, `IN (...)`)
   3. ORDER BY columns (in the same direction — or use per-column DESC)
   4. SELECT columns that aren't already above (as INCLUDE in Postgres, or as trailing index columns in MySQL for covering)
   Put highest-selectivity equality first. `WHERE customer_id = ? AND created_at > ?` wants `(customer_id, created_at)` — never `(created_at, customer_id)`, which loses the equality selectivity to a range.
7. **Sargability checklist.** A predicate is "sargable" (Search ARGument ABLE — uses the index) only if the indexed column appears WITHOUT wrapping. Common destroyers:
   - `WHERE UPPER(email) = 'X'` — wraps the column. Fix: functional index `ON tbl (UPPER(email))`, or fix the data/query.
   - `WHERE date(created_at) = '2026-01-01'` — wraps the column. Fix: `WHERE created_at >= '2026-01-01' AND created_at < '2026-01-02'`.
   - `WHERE created_at + INTERVAL '1 day' > NOW()` — arithmetic on the column. Fix: move the arithmetic to the parameter: `WHERE created_at > NOW() - INTERVAL '1 day'`.
   - Implicit type coercion: `WHERE varchar_col = 123` — coerces every row. Fix: pass the parameter as the right type.
   - `WHERE col LIKE '%foo%'` — leading wildcard. Fix: full-text index, or trigram index (`pg_trgm`), or rethink the requirement.
   - `WHERE col = ANY(...)` with implicit cast on each value. Fix: explicit cast on the array.
8. **Rewrite JOINs to reduce cardinality early.** The optimizer is smart but not magic. If you JOIN three tables and filter hard on the first, make sure the filter is in the JOIN ON clause or a subquery that's projected first — not in a WHERE that the optimizer might move after the join. PostgreSQL 12+ and MySQL 8+ are usually good at this; older versions are not. Verify with EXPLAIN.
9. **Be suspicious of ORDER BY + LIMIT without a matching index.** Common pattern: `ORDER BY created_at DESC LIMIT 50`. Without an index on `created_at DESC`, the planner sorts the ENTIRE filtered set to return the top 50. An index on the ORDER BY column turns this into a "scan the top of the index, stop at 50" — often 100-1000x faster.
10. **Pagination with OFFSET is a trap.** `LIMIT 50 OFFSET 100000` scans 100050 rows and throws away 100000. Switch to keyset pagination: `WHERE (created_at, id) < (:last_created_at, :last_id) ORDER BY created_at DESC, id DESC LIMIT 50`. Requires a stable tiebreaker column (usually id). Fixes the per-page slowdown that accumulates over deep pagination.
11. **Measure before and after on representative data.** Record the EXPLAIN ANALYZE output BEFORE the change. Apply the change. Record AFTER. If the `actual time` on the bottleneck operator didn't drop, the fix didn't work — even if the total query is faster (you got lucky on cache warmth). The diff in actual time on the targeted operator is the signal.
12. **Check that the new index doesn't hurt writes more than it helps reads.** Every added index adds write overhead (INSERT / UPDATE / DELETE all maintain all indexes). For hot write tables, verify: (a) the index is selective enough to be worth it (step 5), (b) the index is used by ≥1 production query pattern (check `pg_stat_user_indexes.idx_scan`, `sys.dm_db_index_usage_stats`), (c) no redundant index already covers this predicate.

## Pitfalls
- Adding indexes speculatively. Every index costs writes and disk; redundant indexes cost both with no read benefit. Drop indexes that aren't used (Postgres: `idx_scan = 0` over a week).
- Optimizing a query that runs 3 times a day. Opportunity cost — the slowest-query list has others that run 3 per second.
- Trusting the optimizer without `ANALYZE` after bulk-loading. Fresh data has no statistics; plans are based on whatever was there before.
- `SELECT *` in ORM code. Prevents covering indexes and pulls wide rows over the wire. Pull only the columns you need.
- Ignoring correlated predicates. The optimizer assumes `P(A) * P(B)` = `P(A AND B)`, which is wrong if A and B are correlated (city and country, for example). Postgres 10+ supports multivariate statistics: `CREATE STATISTICS <name> (dependencies) ON col_a, col_b FROM tbl`.
- Long-running transactions holding locks. A 10-second query during a migration can block every writer. Always have a kill switch (statement_timeout, idle_in_transaction_session_timeout).
- Bloat on heavy-update tables. `VACUUM` regularly; autovacuum isn't aggressive enough by default on write-heavy tables. `pg_stat_user_tables.n_dead_tup` tells you the truth.
- ORM-generated queries that JOIN too many tables. Inspect the emitted SQL; don't assume the ORM did the right thing. Many ORMs emit a 7-table JOIN where a 2-query approach would be 100x faster.
- CTEs in older PostgreSQL (<12) are optimization fences — materialized before use. Subqueries / views are inlined. Same query, 100x difference. Check your version.
- "Scan the index, look up the row" (index scan + heap fetch) is slower per row than a seq scan when you need >30% of rows. There's a crossover point; the optimizer knows it; trust it unless you have evidence otherwise.
- Not testing the fix on production-scale data. The #1 silent failure mode for query tuning.

## Verification
- EXPLAIN ANALYZE output captured before and after the change.
- The bottleneck operator's `actual time` dropped measurably (>30% is a real win; <10% is noise).
- Statistics are fresh (`ANALYZE` run within last 24h on the affected tables).
- New indexes are used by ≥1 production query pattern (verify with index-usage stats after 24-72h of production traffic).
- Write-amplification of the new index is acceptable (measure pre/post insert/update/delete latency on the table).
- No unused indexes introduced; one duplicate-coverage index removed for each new one added, if applicable.
- Query no longer appears in slow-query log / pg_stat_statements top-10 by total time.

## Output format
```
# Query Optimization: <query name / route / report>

## Query
```sql
<the query, formatted>
```

## Workload
- **Frequency:** <calls/sec or calls/day>
- **p50 latency:** <before>ms
- **p95 latency:** <before>ms
- **p99 latency:** <before>ms

## Diagnosis
- **Bottleneck operator:** <seq scan on tbl / nested loop / hash join spill / sort spill / ...>
- **Actual time on bottleneck:** <X>ms (<Y%> of total)
- **Estimated rows vs actual:** <planner said N, got M — factor of <ratio>>
- **Root cause:** <stale stats / missing index / non-sargable predicate / correlated predicates / bad join order / ...>

## Fix

### Step 1 — <e.g., Refresh statistics>
```sql
ANALYZE <table>;
```

### Step 2 — <e.g., Add index>
```sql
CREATE INDEX CONCURRENTLY <name> ON <table> (col1, col2) INCLUDE (col3, col4);
```

### Step 3 — <e.g., Rewrite predicate for sargability>
```sql
-- Before
WHERE date(created_at) = '2026-04-23'
-- After
WHERE created_at >= '2026-04-23' AND created_at < '2026-04-24'
```

## After
- **p50 latency:** <after>ms (<Δ%>)
- **p95 latency:** <after>ms (<Δ%>)
- **p99 latency:** <after>ms (<Δ%>)
- **EXPLAIN ANALYZE (after):** attached / linked

## Write-Impact Check
- **Insert latency (same table):** <before → after>ms
- **Indexes on table (before / after):** <N / M>
- **Redundant indexes identified for removal:** <list or "none">

## Rollback
```sql
DROP INDEX CONCURRENTLY <name>;
```

## Follow-ups
- [ ] Verify index is used after 72h production traffic (`pg_stat_user_indexes.idx_scan > 0`)
- [ ] Remove obsolete index <name> if redundancy confirmed
- [ ] Add this query pattern to slow-query regression test suite
```
