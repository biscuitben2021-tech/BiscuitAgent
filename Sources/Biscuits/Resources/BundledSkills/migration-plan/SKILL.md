---
name: migration-plan
description: Plan a database, API, or system migration with dual-write / shadow-read / cut-over stages, rollback at every phase, and zero silent data loss.
trust: curated
version: 1.0.0
categories: [engineering, data, reliability]
---

# migration-plan

## When to use
Invoke when the user says "migrate the database", "move from Postgres to X", "rewrite the service", "swap the vendor", "decommission the old system", "zero-downtime migration", "strangler fig", "dual-write plan", "cut over traffic". Use for schema migrations on large tables, system-of-record swaps, API version transitions, or cloud-region / cloud-provider moves. Do NOT use this procedure for a 10-row schema change on a low-traffic table — the ceremony costs more than the risk.

## Procedure

1. **Name the source of truth at EVERY moment of the migration.** The #1 cause of migration data loss is a window where it's unclear which system the truth lives in. Write a timeline: "T+0 to T+X: old is truth. T+X to T+Y: dual-write, old is truth. T+Y to T+Z: dual-write, new is truth. T+Z onward: new is truth, old deprecated." Every ambiguous moment is a data-loss window.
2. **Reversibility is the planning currency.** Every phase must have an explicit rollback. "Roll back by flipping the flag" is acceptable. "Roll back by restoring from backup" is acceptable for the cut-over phase only. "Roll back by writing a script to reverse all the writes" is not a rollback — it's a post-incident recovery. If a phase has no rollback, redesign the phase.
3. **Dual-write, shadow-read, cut-over, decommission — in that order.** This is the generic skeleton for system-of-record migrations:
   - **Dual-write:** writes go to both old and new; reads come from old. Old remains truth.
   - **Shadow-read:** reads come from old AND new, compared, differences logged; old still serves the response. This is the validation phase.
   - **Cut-over:** reads come from new; writes still go to both. New is truth; old is safety net.
   - **Decommission:** writes stop going to old; old is deleted/archived.
   Each transition is a scheduled event with rollback, not a drift.
4. **Shadow-read is where you discover everything the dual-write plan missed.** Run shadow-read for WEEKS, not days, on any large system. Compare every read: if new ≠ old, log it. Categorise the diffs — "timezone handling", "default value mismatch", "race condition in dual-write". Do not cut over until the diff rate is <0.01% AND every remaining diff is understood.
5. **Backfill is a distinct phase, with its own runbook.** Existing rows need to be in the new system before cut-over. Backfill characteristics: (a) idempotent — can be re-run without duplicating, (b) throttled — doesn't overwhelm the target, (c) observable — you can see progress per million rows, (d) restartable — crash recovery from a checkpoint, not from zero. Use the same code path as the dual-write — don't write a separate "backfill writer" that diverges in subtle ways.
6. **Schema migration via expand → migrate → contract.** Never flip column names / data types in one deploy. Three phases:
   - **Expand:** add new column / new structure alongside the old. Code writes both.
   - **Migrate:** backfill old rows to new structure; code now reads from new, writes both.
   - **Contract:** stop writing to old; drop the old column.
   Each phase is independently deployable and rollback-able. The pattern applies beyond DB — API versions, cache schemas, queue-payload formats.
7. **Write the data contract BEFORE the schema migration.** What invariants must hold in the new system? "Every order has a user. Every order has a total ≥ 0." Write them as assertions / constraint checks / periodic audits. The #2 cause of migration bugs is a subtle invariant the old system enforced (via code or by accident) that the new schema doesn't.
8. **Load-test the new system at 2-5× the current peak before cut-over.** The old system has years of load-induced optimization (indexes, caches, tuned queries). The new system has none. "It was fast on staging" means nothing. Synthetic load at production scale is mandatory.
9. **Design the "nothing changed" fallback.** During cut-over, a feature flag toggles the read source (old vs new). A single flag flip re-routes 100% of traffic back to old if new breaks. This is the only way to survive the cut-over moment. Without this flag, you're committing to the new system and hoping.
10. **Cut-over at a specific time, not "sometime next week".** Tuesday 10am in the primary timezone. Team paged, dashboards open, rollback flag wired, comms channel pinned. Announce internally 24h ahead. If you can't commit to a specific time, you're not ready.
11. **Backfill queue / dead-letter for writes that fail on the new system.** During dual-write, the new system will occasionally reject a write the old accepts (new invariant, new field-length limit, network blip). These must not be silently dropped — every rejected write goes to a DLQ, gets hand-analysed, and either re-driven or handled as a known exception.
12. **Monitor drift for 30+ days post-decommission.** The old system stays in READ-only mode for 30-90 days after decommission. Every day, run a sample-compare against the new system — "Are the same queries returning the same results?" When drift goes to zero for 30 consecutive days, archive the old system. Decommissioning on cut-over day + 1 is how silent data loss escapes.
13. **Write the post-migration audit BEFORE the migration begins.** The audit is a set of SQL queries / API calls / reports that verify the new system has every record, every field, every invariant from the old system. It runs at T+Z+1d, T+Z+7d, T+Z+30d. If any check fails, you have a known gap — fix before removing the old system.
14. **Communicate status daily during dual-write and cut-over.** Team channel post: "Day 5 of dual-write. Total writes: X. Diff rate: 0.03%. Top 3 diff categories: tz, default, race. Unknowns: 0. Blockers: 0." This forces ownership and surfaces problems. Silent migrations fail the loudest.

## Pitfalls
- "We'll just take a maintenance window." For systems with 24/7 customers this often isn't an option, and when it is, it trains the team away from zero-downtime patterns that they'll need for the next migration.
- Fire-and-forget dual-write. If a write to new fails and you just log-and-continue, you have silent data loss. Wire a DLQ.
- Reading from new too early (pre-backfill). You'll serve 404s / incomplete data / empty pages. Read from old until backfill is complete AND shadow-read agrees.
- No idempotency key on dual-write. Restarts / retries cause duplicate records. Every write needs a deduplication identifier.
- Schema migration with a single "flag day". Expand/migrate/contract is safer.
- Assuming load-test parity. Production has cold caches, fan-out patterns, and customer-specific hotspots staging doesn't. Canary the new system with 1-5% of real read traffic before cut-over.
- Cut-over on Friday. Never.
- Archiving the old system same-day. 30-90 days minimum of read-only old-system retention.
- Silent drift acceptance. If shadow-read shows a 0.1% diff rate and you haven't explained each category, cutting over ships those diffs as bugs.
- Decommission happens via "did anyone notice it's down?" Instead: decommission is announced, dashboards for both old and new compared, and a verified audit precedes it.
- No post-migration audit. "It worked for a week" is not verification. Run structured sample-compares at +1d / +7d / +30d.
- Rolling back incrementally without considering data that flowed during the forward phase. If you rolled back after 2 hours of dual-write, the new system has 2 hours of data the old doesn't. Plan the backfill-to-old strategy too.

## Verification
- Source-of-truth timeline is documented with specific timestamps.
- Every phase has an explicit rollback that is FAST (flag flip or single-command).
- Dual-write is idempotent (identifier-based dedup) and writes to DLQ on failure.
- Shadow-read has run for a defined window; diff categories are enumerated and explained.
- Backfill is idempotent, throttled, observable (% complete), restartable from checkpoint.
- Schema migration is expand/migrate/contract, each deployable independently.
- Data contract (invariants) is written and verified by periodic audits.
- Load test at 2-5× peak has run on the new system.
- Cut-over is scheduled for a specific time (Tue-Wed, business hours, primary timezone).
- Read-source flag is wired before cut-over.
- Monitoring and dashboards cover both old and new for 30+ days.
- Post-migration audit (+1d, +7d, +30d) is defined with specific queries/metrics.

## Output format
```
# Migration Plan: <From System> → <To System> — <YYYY-MM-DD>

## Scope & goal
- **Systems involved:** <old> vs <new>
- **Scale:** <row count / request rate / dataset size>
- **Business goal:** <why we're migrating>
- **Success definition:** <specific measurable outcome>
- **Non-goals:** <what this migration is NOT fixing>

## Source-of-truth timeline
| Phase | Start | End | Source of truth | Notes |
|---|---|---|---|---|
| Pre-migration | — | T+0 | old | baseline |
| Dual-write | T+0 | T+W | old | writes to both |
| Shadow-read | T+W | T+X | old | reads compared |
| Cut-over | T+X | T+Y | new | reads from new; writes to both |
| Decommission | T+Y | T+Z | new | writes stop going to old |
| Archive | T+Z+30d | — | new | old deleted/archived |

## Data contract (invariants)
- <invariant 1: "every order has a non-null user_id">
- <invariant 2: "totals are non-negative">
- <invariant 3: "foreign keys resolve">
- **Verification query/check:** <sql/api>

## Dual-write design
- **Write path:** <code module / service>
- **Idempotency key:** <field / hash>
- **Failure handling:** writes to <dlq-name>; alert if DLQ rate > X/min
- **Rollback:** disable flag `dual_write.new_system` (re-routes writes to old-only)

## Backfill
- **Batch size:** <N rows>
- **Throttle:** <rate limit>
- **Checkpoint strategy:** <offset table / cursor>
- **Observability:** <% complete dashboard URL>
- **Restart:** <how to resume>
- **Estimated duration:** <hours / days>

## Shadow-read design
- **Comparison code:** <module>
- **Diff-logging destination:** <table / log>
- **Sampling rate:** <100% / X% if read rate is too high>
- **Categorisation taxonomy:** <tz / defaults / race / other>
- **Exit criterion:** diff rate < 0.01% AND all diff categories explained

## Schema migration (if applicable)
### Expand phase
- Migrations: <files>
- Deploy window: <YYYY-MM-DD HH:MM>
- Rollback: drop new columns (safe — nothing reads them yet)

### Migrate phase
- Backfill runbook: <link>
- Read-path switch: <flag name>
- Rollback: flip flag back (reads from old column)

### Contract phase
- Drop-column migration: <file>
- Prerequisite: zero reads from old column for 7+ days (check monitoring)
- Rollback: restore from pre-drop snapshot (slower path)

## Load test
- **Target:** <2-5× current peak>
- **Tool:** <k6 / locust / wrk / vendor>
- **Scenarios:** <list>
- **Pass criteria:** <p95 latency, error rate>

## Cut-over plan
- **Scheduled time:** <YYYY-MM-DD HH:MM tz>
- **Command / flag change:** <flag name → value>
- **Rollback command:** <flag name → previous value>
- **Participants:** <on-call, owner, SRE>
- **Dashboards open:** <links>
- **Comms channel:** <slack channel>
- **Checklist:**
  - [ ] Backfill complete; verified row count matches.
  - [ ] Shadow-read diff rate < 0.01%.
  - [ ] All diff categories explained in writing.
  - [ ] Load test passed at 2× peak.
  - [ ] Rollback flag wired and tested.
  - [ ] Team briefed.
  - [ ] Incident channel prepped.

## Post-cut-over monitoring
- **Dashboards (compare old vs new):** <URLs>
- **SLIs to watch:** <list>
- **Alert thresholds:** <list>
- **Daily standup until T+Y:** yes

## Post-migration audit schedule
| When | What | Who | Pass criterion |
|---|---|---|---|
| T+Z +1d | Row-count reconciliation | <name> | Δ < 0.01% |
| T+Z +7d | Invariant checks | <name> | Zero violations |
| T+Z +30d | Sample-level deep audit | <name> | All samples match |

## Decommission checklist
- [ ] 30+ days of T+Z monitoring clean.
- [ ] Post-migration audit passed at +1d, +7d, +30d.
- [ ] Old system in READ-only mode for 30 days.
- [ ] Final backup taken and archived.
- [ ] Stakeholders notified.
- [ ] Code pointing at old system removed.
- [ ] Infrastructure for old system torn down.

## Rollback matrix

| Phase | Trigger | Action | Data loss risk | Estimated time |
|---|---|---|---|---|
| Dual-write | DLQ rate high | Disable dual-write flag | None | <1 min |
| Shadow-read | Unexplained diff rate | Pause ramp; investigate | None | — |
| Cut-over | Error rate regression | Flip read flag back to old | Writes since cut-over need backfill to old | <5 min |
| Post-cut-over | Latent bug discovered | Reinstate old as read path; backfill deltas | Potentially significant | Hours |

## Open risks
- <risk> — mitigation
- <risk> — mitigation
```
