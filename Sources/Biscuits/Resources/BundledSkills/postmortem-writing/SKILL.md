---
name: postmortem-writing
description: Turn an incident into a blameless postmortem — timeline from logs not memory, contributing factors (plural), action items with owners and acceptance criteria.
trust: curated
version: 1.0.0
categories: [operations, reliability, writing]
---

# postmortem-writing

## When to use
Invoke after any P0 / P1 incident, customer-visible degradation lasting >30 minutes, security event (even a near-miss), data loss of any size, or when the user says "write up the incident", "postmortem", "PIR", "blameless review", "RCA doc", "5 whys". Pair with the `incident-response` skill (that one handles the live fire; this one handles the artifact after).

## Procedure

1. **Wait 24-72 hours after resolution before writing the final doc.** Adrenaline distorts timelines and blame-shifts narratives. Produce a skeleton + timeline in the first 4 hours while memory is sharp, then the analysis after a sleep cycle. Postmortems written the same night are reliably worse than ones written Tuesday about Monday's incident.
2. **Reconstruct the timeline from logs, not memory.** Pull: deploy log, feature-flag change log, config-repo commits, chat (Slack/Teams) with UTC timestamps, on-call paging history, monitoring alert firing times, customer ticket volume, error-rate dashboards. Memory fills in gaps with plausible-but-wrong details — a wrong timestamp is the cheapest way to lose the doc's credibility.
3. **Write timestamps in UTC and include the time zone.** Teams span zones; "2:14 PM" means six different things. Format: `2026-04-23 14:02 UTC` everywhere. Note conversions only once in a "local time" footnote if relevant.
4. **Distinguish four classes of timeline event and tag each one.**
   - `[CHANGE]` — a deploy, config flip, flag toggle, DNS update, infra change. These are the rocks most incidents start with.
   - `[SIGNAL]` — alert firing, customer report, oncall paged, error spike observed.
   - `[ACTION]` — a human took action (rollback initiated, scaled up, drained node, escalated).
   - `[MILESTONE]` — state transitions: detected, mitigated, resolved, comms sent, all-clear.
   Every timeline line gets exactly one tag. Makes the gap between `[CHANGE]` and `[SIGNAL]` (detection time) and between `[SIGNAL]` and `[ACTION]` (response time) calculable at a glance.
5. **Compute the four canonical intervals.** Time to Detect (TTD = first `[SIGNAL]` − `[CHANGE]`). Time to Acknowledge (TTA = oncall acks − first `[SIGNAL]`). Time to Mitigate (TTM = `[MILESTONE] mitigated` − first `[SIGNAL]`). Time to Resolve (TTR = `[MILESTONE] resolved` − first `[SIGNAL]`). These four numbers are the unit currency of reliability conversations; include them at the top of the doc.
6. **Never say "root cause" — say "contributing factors" (plural).** Every non-trivial incident has at least 3 contributing factors. A single-cause narrative is almost always wrong and structurally prevents the most important class of fix: the one that removes the SECOND contributing factor so the same cause next time doesn't cascade. Force yourself to list ≥3; if you can't, you haven't thought hard enough yet.
7. **Run "5 whys" with discipline, not ritual.** The 5-whys technique is abused into surface-level chains. Do it right: each "why" must name a MECHANISM, not a mood. "Because the engineer forgot" is not a why — it's a restatement. "Because the deploy checklist did not require running the migration dry-run" is a why. Stop when you hit a SYSTEMIC factor (a process, a policy, a tool) — not a human.
8. **Write the narrative in three paragraphs, not headings.** One paragraph each for: what happened (user impact first), what we did to stop it (intervention), what made it hard (the stuck points). Narrative beats bullet points for the reader who needs context — senior leaders, regulators, customer-success. The bullet-pointed analysis goes AFTER the narrative, not instead of it.
9. **Classify action items into three buckets.** Every action must be one of:
   - **Prevent:** removes or mitigates a contributing factor so this can't happen again.
   - **Detect:** reduces TTD for a future recurrence (better alert, better signal, better dashboard).
   - **Mitigate:** reduces TTM for a future recurrence (better runbook, faster rollback, more capacity headroom).
   Healthy distribution: ~40% prevent, ~30% detect, ~30% mitigate. If all items are prevent, you're building a fortress; if all are detect, you've given up on prevention.
10. **Every action item has: owner (one human), acceptance criteria (observable, not aspirational), due date, and a tracking issue.** "Improve logging" is not an action item — it's a mood. "Add request-id to all payment-service logs so a single customer session can be traced end-to-end; merged PR closing ticket OPS-4321; due 2026-05-15; owner @alicia" is an action item. Unowned + undated items are ritual theater and never ship.
11. **Surface the near-miss trail.** "What almost-happened but we got lucky on" is more valuable than what did happen. If a rollback script had a bug but wasn't needed because of an unrelated mitigation — capture it. The next incident will need the rollback script.
12. **Include an explicit "we got lucky" section.** Forced reflection on the counterfactual. "If the on-call engineer had been in a different time zone the TTM would have been 2 hours not 20 minutes." "If the database had been on the old instance class this would have OOMed within 3 minutes instead of being survivable for 45." Naming the luck makes the next review prioritize its removal.
13. **Write the customer-facing summary as a separate, shorter document.** Different audience, different vocabulary. 3-5 paragraphs. No internal service names, no person names, no action items with internal tracking IDs. State: what was impacted, when it started, when it was resolved, what you're doing about it, how to follow up. Legal / comms reviews this one; not the internal doc.
14. **Schedule the review meeting BEFORE starting the doc.** Calendar pressure produces better docs. A postmortem that will sit in a Notion page forever has no deadline, so it never gets finished. 30-minute review, 5 engineers max, within 5 business days of the incident.

## Pitfalls
- "Human error" as a root cause. Always a process failure in disguise — find the process.
- Blame language: "the engineer did", "they should have", "ops failed to". Use system language: "the deploy pipeline permitted", "the alert did not fire", "the runbook did not cover". This is not cosmetic — blame language stops contributors from being honest about what they saw, which starves the next postmortem.
- Hindsight bias. "Obvious in retrospect" is a flag. If it were obvious, it wouldn't have happened. What information was ACTUALLY available to the operator at the moment they made the call? Write from that perspective.
- Action items that are re-statements of the problem. "Fix the bug" is not an action. "Add a unit test for the off-by-one case in `checkout/v2.handleRefund`, plus an integration test that exercises refund+partial-refund in the same session" is an action.
- Overloading action items onto the person who was oncall. They were already having a bad day — don't assign them 8 follow-ups. Distribute across the on-call-next rotation or the owning team.
- Timeline holes filled with speculation. If nobody knows what happened between 14:32 and 14:47, the timeline says `GAP — no events recorded; see open question Q3`. Don't invent.
- Skipping the review meeting because "the doc is done". The meeting IS the postmortem — the doc is the artifact. Without the discussion, action items never get owners and the learnings never reach the broader team.
- Letting the action-item list close without verification that the items actually shipped. Postmortem hygiene = revisiting the action list at the NEXT postmortem and gating new ones until the prior ones are closed.
- Customer-facing summary written by engineers. It will use internal terms, downplay severity, and make legal nervous. Pair with comms.
- Claiming "this won't happen again" in the customer summary. It will. Claim "we've made the following specific changes to reduce the likelihood and impact" — same promise, survives reality.

## Verification
- Every timeline line has UTC timestamp + one of the 4 tags.
- TTD, TTA, TTM, TTR are computed and shown at the top.
- Contributing factors section has ≥3 items, none of them a named human.
- Action items: each has owner (1 person), due date, acceptance criteria, tracking issue.
- Action items are classified: ≥1 prevent, ≥1 detect, ≥1 mitigate.
- "We got lucky" section is non-empty.
- Near-miss section lists ≥1 item OR says "no near-misses identified" explicitly.
- Customer-facing summary exists as a separate document, uses no internal names.
- Review meeting is on the calendar with date, attendees, doc link.

## Output format
```
# Postmortem: <Short title> (<Incident ID>)

**Status:** Draft / Review / Final
**Incident severity:** <P0 / P1 / P2 / P3>
**Customer impact:** <one sentence: who / how many / what they experienced>
**Author:** <name>  **Review date:** <date>

## Summary (three paragraphs)
<Paragraph 1 — what happened from the user's POV>
<Paragraph 2 — what we did to stop it>
<Paragraph 3 — what made it hard or surprising>

## Intervals
- **Time to Detect (TTD):** <HH:MM>
- **Time to Acknowledge (TTA):** <HH:MM>
- **Time to Mitigate (TTM):** <HH:MM>
- **Time to Resolve (TTR):** <HH:MM>

## Timeline (all times UTC)
- `2026-04-23 13:02 UTC` [CHANGE] Deploy of `checkout@v4.12.3` to production (rollout: 10%)
- `2026-04-23 13:04 UTC` [CHANGE] Rollout widened to 50%
- `2026-04-23 13:07 UTC` [SIGNAL] Alert `checkout.5xx_rate > 2%` fires; oncall paged
- `2026-04-23 13:08 UTC` [SIGNAL] First customer ticket ("cart errors")
- `2026-04-23 13:11 UTC` [ACTION] Oncall @alicia acks page, starts investigation
- `2026-04-23 13:18 UTC` [ACTION] Rollback initiated via `deploy rollback checkout`
- `2026-04-23 13:22 UTC` [MILESTONE] Mitigated — error rate returns to baseline
- `2026-04-23 13:25 UTC` [ACTION] Status page updated; Slack #incidents notified
- `2026-04-23 13:45 UTC` [MILESTONE] Resolved — no further errors observed for 20 min

## Contributing Factors
1. <Factor 1 — a system/process, not a human>
2. <Factor 2>
3. <Factor 3>
4. <(optional) Factor 4>

## 5 Whys (mechanisms, not moods)
- Why did the checkout service 500? <...>
- Why did the migration not run before rollout? <...>
- Why did the deploy pipeline not gate on the migration? <...>
- Why did the pre-deploy checklist not catch it? <...>
- Why is the pre-deploy checklist trusted to catch it at all? <systemic factor surfaced>

## We Got Lucky
- <Counterfactual 1 — what could have made this worse>
- <Counterfactual 2>

## Near-Misses
- <thing that almost broke, or that would have broken but for an unrelated lucky factor>

## Action Items

### Prevent
- [ ] <Action> — owner @name — due <date> — tracking <issue> — acceptance: <observable criterion>

### Detect
- [ ] <Action> — owner @name — due <date> — tracking <issue> — acceptance: <observable criterion>

### Mitigate
- [ ] <Action> — owner @name — due <date> — tracking <issue> — acceptance: <observable criterion>

## Open Questions
- Q1: <thing we don't yet know>
- Q2: ...

## Customer-Facing Summary (separate doc)
<link to the external version — reviewed by comms/legal>

---

_Draft review scheduled: <date> / <time> UTC — attendees: <names>._
```
