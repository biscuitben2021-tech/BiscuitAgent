---
name: feature-flag-rollout
description: Roll out features behind flags with cohort gates, success metrics, automated kill switches, and rollback criteria defined before traffic hits.
trust: curated
version: 1.0.0
categories: [engineering, reliability, release]
---

# feature-flag-rollout

## When to use
Invoke when the user says "ship behind a flag", "progressive rollout", "gradual release", "canary", "dark launch", "kill switch", "roll back safely", "gate this to X% of users", "LaunchDarkly / Unleash / Statsig / GrowthBook plan", "I want to release without risk". Use for any feature where a bad bug would affect >1% of users, any change to money/auth/data paths, or any rollout the team hasn't rehearsed before.

## Procedure

1. **A flag is not a feature toggle — it's a risk-management instrument.** The flag exists so you can turn the feature off in the 30 seconds after a pager fires, not so marketing can choose the launch date. Flag lifecycle is: dark (0% real traffic) → canary (1-5%) → cohort (ramped %) → default-on (100%) → cleanup (code deleted). Each transition has a criterion. If you can't name the criterion to advance from canary to cohort, you are not ready to ramp.
2. **Write the rollback criteria BEFORE writing the feature flag.** "If the new-flow conversion rate drops >2% relative to control for 15 minutes, auto-disable." Numbers. Thresholds. Time windows. Write them in the ticket so they can't migrate after the data arrives. The single biggest cause of bad flag outcomes is a team inventing the rollback criterion AFTER seeing ambiguous data.
3. **Tag every flag with an owner and an expiration date.** Flags without owners become permanent tech debt — "oh, I think Priya added that flag two years ago, not sure if we can delete it." Set an expiration of 30-60 days after 100% rollout. Every flag over expiration is a cleanup task. Unowned/expired flags are the #1 source of config-drift incidents.
4. **Separate the control plane from the data plane.** Control plane = "who sees the feature?" (flag evaluation, user cohort, % rollout). Data plane = "what does the feature do?" (the code inside the flag). If the feature writes different data when on vs off, the flag must gate the WRITE, not the read. Otherwise a user who flips in/out of the cohort mid-session has corrupted state.
5. **Define the minimum-observable metric for the flag.** Not "did the feature work" — a specific numeric SLI you can plot per flag variant. Examples: checkout completion rate (treatment vs control), API p95 latency (treatment vs control), error count per 1k requests. If you can't plot two lines with the flag as the dimension, the flag is blind and you won't know whether to roll forward or back.
6. **Canary on low-blast-radius traffic first.** Options, in order of preference: (a) synthetic traffic / internal employees, (b) a single low-value region or small country, (c) 0.5-1% of real users for 1-24 hours, (d) 5-10% for 24-72 hours. Each stage is a GATE — you advance only when the canary's SLI matches control within tolerance. Skipping canary for a "simple" feature is how simple features take production down.
7. **Cohort selection — user ID hash, not random.** `hash(userID + flagKey) % 100 < rolloutPercent` gives you (a) deterministic assignment (same user always in or out), (b) uniform distribution, (c) reproducibility in incident investigation. Random selection per request causes users to flip in and out within a session — the worst possible UX and the hardest bug to diagnose.
8. **Default OFF if the flag evaluation fails.** Network partition to the flag service, deserialisation error, unknown flag key — every error path must resolve to the "safe" variant (typically off / control). A flag that defaults to ON on failure is actively dangerous: the first outage of the flag service becomes a release event for every in-flight rollout.
9. **Wire the kill switch to ONE click, not a code deploy.** The whole point of flags is rollback-without-deploy. If disabling the flag requires a PR + merge + CI + deploy, you've lost the property. The flag admin UI (or a CLI against the flag service) must be reachable by on-call within 60 seconds. If your flag service is behind a VPN that pages you when on-call, that's not a kill switch.
10. **Dashboards side-by-side, flag variant as the dimension.** Build the dashboard BEFORE the rollout begins. Same plot, two lines: treatment and control. Conversion, latency, error rate, cost. Tight y-axis so deltas are visible. If you build the dashboard after traffic hits, the first 10 minutes of signal are gone and your rollback decision is guesswork.
11. **Ramp schedule is a document, not a vibe.** Write it down: "T+0h: 1%, T+4h: 5%, T+24h: 25%, T+48h: 50%, T+72h: 100%, T+7d: flag default-on, T+30d: flag deleted." Every step lists the advance criteria. Post the schedule in the team channel. The schedule keeps advancing even if the person who authored the flag is on PTO — or it gets paused explicitly, not drift-paused.
12. **"Holdback" cohort stays small — 1-5% — past 100% rollout for 30-90 days.** This is the long-tail bug hunter. A feature can look great for two weeks and then collide with a quarterly billing cycle, a timezone rollover, or an edge case that takes a month to surface. A small holdback gives you a clean A/B control after the "rollout" ends.
13. **Cleanup is part of "done". Flag-on-forever is not success.** Once the flag is at 100% and stable for 30 days, the cleanup PR is filed: remove the flag gate, remove the control-path code, remove the flag from the flag service. Mark the task done only after the cleanup PR merges. "Shipped the feature" and "removed the flag" are two tasks, not one.
14. **Incidents while ramping: pause first, diagnose second.** If the SLI crosses the rollback threshold, disable the flag immediately — you can always re-enable. Then investigate. Engineers instinctively want to diagnose first ("maybe it's not the flag"); this costs minutes you don't have during a regression. Build the muscle: threshold crossed → flag off → investigate.

## Pitfalls
- Using a flag as a long-term configuration switch. That's a config file or a feature setting, not a rollout flag. Don't mix.
- Evaluating the flag deep inside the request handler where a failure will cascade. Evaluate once at request boundary, pass the decision down.
- Flag-of-flags. "If flag A AND flag B AND flag C." The combinatorial explosion produces untested cohorts. Collapse into a single flag with variants.
- Holdback of >10%. You're leaving revenue/UX improvements on the table for spurious long-tail hunting. Keep the holdback tiny.
- Rolling out during a freeze / on Friday / before a holiday. Roll out on Tue-Wed, 10am-2pm in the primary ops timezone. Nothing ships Friday that matters.
- Canary on low-traffic regions where the sample size is too small to detect the regression you care about. If the canary can't catch a 1% regression, it's not a canary — it's decoration.
- "We'll ramp to 100% after lunch and delete the flag tomorrow." Flags deleted same-day often hide bugs that only appear at real load. Wait 30 days of 100%.
- Customer-visible kill switch that requires a support ticket + human to flip. Flags should kill in seconds; manual intervention is minutes-to-hours.
- Flag tests mock the flag to TRUE only. Half of your code paths are untested. Tests must assert both variants, including weird combinations.
- Using flags to hide half-finished features ("dark dev branch on main"). Valid, but the flag then MUST have an expiration — otherwise main accumulates dead code.
- Experiment flags (A/B testing) and release flags (rollout) in the same system without distinction. They have different lifecycles and owners. Separate tags or separate services.
- Reusing a flag key for a new feature after deletion. Some flag-service schemas cache keys and clients may get stale values. Use a new key.

## Verification
- Flag has: name (verb+feature), owner (single human), expiration date (<=60d post-100%), default value (off), variant list.
- Rollback criteria written in the ticket/design doc BEFORE any ramp.
- Dashboard comparing treatment vs control is live before canary starts.
- Flag evaluation fails closed — confirmed by chaos-testing the flag service (or mocked equivalent).
- Cohort selection uses deterministic user-ID hash, not random.
- Kill switch reachable from on-call in ≤60 seconds without a deploy.
- Ramp schedule documented with advance criteria per stage.
- Holdback cohort (1-5%) retained for 30-90 days.
- Cleanup PR filed within 30 days of 100% rollout.

## Output format
```
# Rollout Plan: <Feature Name> — <YYYY-MM-DD>

## Flag metadata
- **Flag key:** `feature.<domain>.<name>.v1`
- **Owner:** <single human + backup>
- **Service:** <LaunchDarkly / Unleash / GrowthBook / in-house>
- **Variants:** `off` (control), `on` (treatment)
- **Default on evaluation failure:** `off`
- **Created:** <YYYY-MM-DD>
- **Expiration (auto-cleanup):** <YYYY-MM-DD — target 30-60d post-100%>

## Why now
<One paragraph: what this feature does, why it ships gated, what could break.>

## Minimum-observable metric (SLI)
- **Primary:** <metric, e.g. "checkout completion rate per session">
- **Guardrail 1:** <e.g. "API p95 latency">
- **Guardrail 2:** <e.g. "error count per 1k requests">
- **Data source:** <dashboard URL, datasource>
- **Sample-size target for decision:** N = <>; time-to-decision: <>

## Rollback criteria (written BEFORE ramp begins)
Auto-disable the flag if any of:
- Primary SLI regresses >X% relative to control over <N> minute window.
- Guardrail 1 regresses >Y ms at p95 over <N> minute window.
- Guardrail 2 increases by >Z% relative to control.
- Any P0/P1 customer report tagged to the flag variant.

Manual disable if:
- <qualitative signal, e.g. "user complaints in support volume">

## Ramp schedule

| Stage | % users | Duration | Advance criteria | Who approves |
|---|---|---|---|---|
| Dark | 0% (internal only) | 24-72h | No errors in synthetic + internal usage | Owner |
| Canary | 1% | 4-24h | SLI matches control within tolerance | Owner + on-call |
| Early | 5% | 24-72h | Guardrails steady, no user reports | Owner |
| Broad | 25% | 48-72h | SLI steady or improved | Owner |
| Majority | 50% | 72h-7d | No regressions | Owner + manager |
| Full | 95-100% (holdback 1-5%) | 30-90d | Steady at scale | Owner |
| Cleanup | Flag removed | — | Cleanup PR merged | Owner |

## Cohort selection
- **Strategy:** deterministic hash — `hash(userID || "feature.<name>") % 100 < rolloutPercent`
- **Overrides:** internal employees (100%), QA accounts (100%), sticky-holdback cohort (<list of user IDs>)
- **Regions/countries included:** <list>
- **Regions/countries excluded until later:** <list + reason>

## Kill switch
- **Path:** <service URL / admin UI>
- **Auth:** on-call role, no extra privilege
- **Expected time to disable:** <seconds>
- **Tested:** YES / NO (if NO, test before ramp)

## Dashboard
- **URL:** <dashboard link>
- **Comparison:** treatment vs control, same axes
- **Auto-refresh:** <every N seconds/minutes>
- **Alerting:** <paged alert on rollback-criterion breach>

## Holdback plan
- **Size:** <1-5%>
- **Duration:** <30-90 days>
- **Analysis:** <who reviews, when, what happens when holdback removed>

## Cleanup checklist (post-100%)
- [ ] Remove `if flag.on` gates from code.
- [ ] Remove control-path code (if no longer needed).
- [ ] Remove flag from flag service.
- [ ] Update docs/runbooks referencing the flag.
- [ ] Announce in team channel.

## Known risks / open questions
- <risk> — mitigation
- <risk> — mitigation
```
