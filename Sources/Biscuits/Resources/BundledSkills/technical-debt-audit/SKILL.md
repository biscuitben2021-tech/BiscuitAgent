---
name: technical-debt-audit
description: Quantify, prioritize, and communicate technical debt so leadership can fund the fix — not a code review, a portfolio of debt with interest rates and paydown plans.
trust: curated
version: 1.0.0
categories: [engineering, strategy, communication]
---

# technical-debt-audit

## When to use
Invoke when the team is about to do a planning cycle, when a new EM/Director asks "what's on fire", after an incident that exposed systemic weakness, or when you need to defend engineering time against feature work. Triggered by: "tech debt audit", "what should we refactor", "engineering health", "eng planning", "what's the cost of not fixing X".

## Procedure

1. **Define debt precisely — not "ugly code"**. A debt item has four properties:
   - **Principal**: the work required to fix it, in person-weeks.
   - **Interest**: the ongoing cost of NOT fixing it (hours/week lost to workarounds, slower velocity, incidents, onboarding friction).
   - **Risk**: probability × impact of a bad outcome if untouched (incident, security breach, can't ship feature).
   - **Trigger**: the external event that will force the fix (e.g., "when we hit 10k tenants", "when iOS 19 ships", "next SOC 2 audit"). Debts with imminent triggers get paid first.
2. **Inventory, don't explore**. Do ONE pass listing every candidate. Don't investigate anything deeply yet. Sources:
   - Incident retros from the last 12 months — recurring root causes are debt.
   - `// TODO`, `// HACK`, `// FIXME` comments, with author + age (`git blame`).
   - Test coverage gaps in critical paths.
   - Dependency pins that block ecosystem upgrades (old Node, old Python, old SDK).
   - CI times over 10 min.
   - Onboarding time for a new engineer to first PR. Longer than 2 weeks = debt.
   - Any module a specific person is "the only one who understands."
   - Feature flags that should have been retired 6+ months ago.
3. **Estimate principal + interest for each item**. Principal is engineering judgment (1d / 1w / 1mo / 1quarter buckets). Interest is measured, not guessed:
   - Time spent on on-call incidents attributable to this debt.
   - PRs blocked or slowed by it in the last quarter (grep `git log` for "workaround", "temporary", "until we fix").
   - Hours spent explaining it in onboarding.
4. **Compute the ratio: interest / principal**. This is your debt payoff rate. Sort by ratio descending — highest ratio first. A 1-week fix that saves 4 hours/week pays back in 10 weeks.
5. **Group into 4 categories**:
   - **🔥 Active bleeding** — causing incidents or blocking revenue NOW. Fix this sprint.
   - **📈 Compounding** — interest grows over time (test suite slowness, dependency rot). Fix before it doubles.
   - **🎯 Unlock** — paydown unblocks a specific roadmap feature. Align with feature planning.
   - **💤 Dormant** — ugly but cheap to live with. Document and defer unless trigger fires.
6. **Present to leadership as a portfolio, not a list**. Framework:
   - Top 3 items you'll fix this quarter (with % of team capacity required).
   - Top 3 items you're watching (with the trigger that would escalate them).
   - 1 item you're explicitly NOT fixing (with why — clarity on what's OK to let rot is as important as what you fix).
7. **Tie every debt item to a paydown plan**. "We should refactor X" is not a plan. "We will delete the legacy auth module by migrating its 3 remaining callers in Q3, with 1 engineer for 4 weeks, and success = auth module deleted from repo" is a plan.
8. **Track paydown in a visible place**. Same board as feature work. If it lives in a wiki no one reads, it will not get done.

## Pitfalls
- Listing every rough edge as "debt". Real debt has measurable interest; stylistic preferences do not.
- Counting principal without interest — reformatting a file is 2 hours; the interest is zero; it's not debt, it's tidying. Do it in spare cycles.
- Padding estimates to get permission to refactor. Leadership notices. Be honest about "this is 2 weeks principal with uncertain interest" — that's the real trade.
- "We need to rewrite X." Rewrites rarely succeed. Incremental paydown with measurable milestones does. If your only answer is rewrite, you haven't thought about it enough.
- Fixing the loudest debt instead of the highest-interest debt. The module the senior engineer hates isn't always the costly one.
- Not cleaning up AFTER paydown. Delete the old code, retire the flag, remove the shim. Debt that's "paid" but still on disk is still accruing interest.
- Treating debt audit as a one-time exercise. Run it quarterly. Debt accrues whether you look or not.

## Verification
- Every item has principal (weeks), interest (hours/week), and a trigger.
- Top 3 items are ranked by interest/principal ratio, not by loudness.
- One item is explicitly NOT being fixed, with reasoning.
- Paydown plans have owners, dates, and definition of done.
- Current sprint reflects the chosen top-3 with allocated capacity.

## Output format
```
# Technical Debt Audit — <Team / Quarter>

## Portfolio Summary
- Total identified items: N
- Estimated total principal: X person-weeks
- Estimated weekly interest: Y engineer-hours
- Annual interest: ~Z person-weeks (if unpaid)

## 🔥 Active Bleeding (fix this sprint)
| Item | Principal | Interest/wk | Trigger | Owner | DoD |
|------|-----------|-------------|---------|-------|-----|

## 📈 Compounding (fix next 1-2 sprints)
...

## 🎯 Unlock (align with roadmap)
...

## 💤 Dormant (watching only)
| Item | Principal | Trigger that would escalate |

## Explicitly Not Fixing
- <item>: why we're letting it rot (accept the interest; we have bigger fish)

## Paydown Commitments (this quarter)
- [ ] Item A — <owner> — target <date>
- [ ] Item B — <owner> — target <date>
- [ ] Item C — <owner> — target <date>
```
