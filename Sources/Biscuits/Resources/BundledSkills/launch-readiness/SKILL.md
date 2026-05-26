---
name: launch-readiness
description: Run a pre-launch readiness review — operational, legal, marketing, support, and technical gates with Go/No-Go call per gate.
trust: curated
version: 1.0.0
categories: [product, operations, release]
---

# launch-readiness

## When to use
Invoke when the user says "we're launching X on <date>", "launch checklist", "pre-launch review", "what do we need before we ship", "GA readiness", "Go/No-Go". Works for product launches, feature rollouts, marketing campaigns, beta → GA transitions.

## Procedure

1. **Pin the launch in one line.** "<Product/feature> launches to <audience> on <date> for <goal>." If any of those four fields is vague, the readiness review will be vague too. Push back once for specificity.
2. **Define what "launch" means concretely.** "Public on homepage at 9am PT with a tweet thread" is actionable; "we're launching" is not. List the specific public signals (press release? blog post? push notification? app-store update? billing-enabled flag flip? dev.to post?). Each signal has its own prep.
3. **Map to the 7 readiness gates.** Walk each one. Default to "NOT READY" until evidence proves otherwise.
   - **Product:** feature complete, regressions resolved, scope frozen at least 5 business days out.
   - **Technical:** load-tested to 3x expected launch-day traffic; monitoring + alerting live; rollback plan written and rehearsed; feature flags in place; database migrations done or safely-in-progress.
   - **Legal/compliance:** T&C updated if applicable, privacy policy updated if data-collection changed, DPA/SOC2/HIPAA check if enterprise, export-controls check if international, open-source licences checked if packaging changed.
   - **Support:** CS team trained with FAQ; in-product help updated; expected top-5 questions have documented answers; on-call rotation for launch week scheduled.
   - **Marketing:** landing page approved, copy editor-reviewed, OG images made, demo video rendered at final resolution, analytics UTM tagging applied.
   - **Sales/Success** (if B2B): enablement deck ready, pricing in the CPQ, Salesforce fields created for the new SKU, partners briefed under NDA if relevant.
   - **Communications:** internal all-hands briefed, customer email drafted + legal-reviewed, press contacts drafted + embargoed, community/Discord/Slack announcement staged, social posts scheduled.
4. **For each gate, demand evidence, not status.** "Support is ready" is not a gate answer. "FAQ article published at <URL>, CS lead <name> signed off 2026-04-20, top-5 answered in <doc>" is. If evidence is absent, the gate is not ready — regardless of how confident the owner sounds.
5. **Identify the critical path.** Some gates can fail and the launch still happens (marketing OG image can be fixed after); some cannot (payment processor not live = no launch). Separate blocking from non-blocking gates explicitly.
6. **Build the rollback plan.** If the launch goes sideways within 24 hours, what's the rollback? It must have: (a) a single-button trigger or documented command, (b) the owner, (c) a communication template for what to say publicly, (d) a known-safe prior state. If any of these is missing, the launch is not ready — this is the single most-skipped item.
7. **Run a pre-mortem.** 30 minutes: imagine the launch was a disaster. Name the 5 most-plausible reasons. For each, ask: is it prevented, detected, or accepted? Convert unprevented/undetected ones into action items.
8. **Review the blast radius.** Who gets affected if this launch goes bad? Existing users on the old flow? Enterprise customers on a long contract? A partner that integrates with the changing API? Launch decisions should be blast-radius-weighted, not feature-excitement-weighted.
9. **Identify the "launch day" owner.** One human, not a team. They have the authority to pull the trigger at T-0, and the authority to abort at T-30m if a gate flips red. This is a role, not a vote.
10. **Set the kill criteria.** Before launch, write down the conditions that trigger a rollback. "Error rate >2% sustained for 5 minutes", "Stripe decline rate >5% on the new plan", "CSAT complaints >10 in the first hour". Predefined is the only kind that works — in the heat of the launch, ad-hoc criteria always lose to hope.
11. **Produce the Go/No-Go matrix.** One row per gate, one column per status (GO / NO-GO / RISK). The decision-maker signs this, not a slide deck.

## Pitfalls
- Confusing "feature complete" with "launch ready". Feature complete is ~30% of the work.
- Gates run by the same team. If engineering grades its own technical readiness, you're reading engineering's optimism back to itself. Cross-functional sign-off required.
- Rollback plans that only work during business hours. Launches go sideways at 2 AM.
- Missing the communication cascade. Engineering knows → support doesn't know → customer emails with a question → support says "I don't know" → bad day.
- Legal at T-2. Legal reviews always take longer than projected. If legal hasn't signed off 5 business days out, slip the launch.
- Launch-day scope creep ("while we're at it, let's also ship X"). Hard freeze at T-5 business days. Every exception costs 4 hours of the launch owner's time.
- Vanity metrics as success criteria. "Twitter impressions" tells you nothing; "activation rate within 24 hours of signup" is the thing.
- Post-launch debrief skipped. The biggest learning from a launch happens in the 72 hours after, before memory decays.

## Verification
- Every gate has: status (GO/NO-GO/RISK), owner, evidence URL, last verified date.
- Rollback plan exists with: trigger command, owner, comms template, prior-state definition.
- Kill criteria section is non-empty and each line is quantified.
- Pre-mortem produced ≥5 risks with prevention/detection status.
- A single launch-day owner is named.
- Blocking vs non-blocking gates are labelled distinctly.
- T-5-day freeze is explicit and dated.

## Output format
```
# Launch Readiness: <Product/Feature> (<Date>, <Time> <TZ>)

## One-Line Frame
<Product/feature> launches to <audience> on <date> for <goal>.

## Launch Signals (what "launch" actually means)
- <Signal 1>: <owner> — prep status <READY / IN PROGRESS / NOT READY>
- <Signal 2>: ...

## Readiness Gates

### [<GO / NO-GO / RISK>] Product
- **Owner:** <name>
- **Evidence:** <URL / doc / bug tracker filter>
- **Notes:** <scope frozen? regressions? backlog items deferred?>

### [<GO / NO-GO / RISK>] Technical
- **Owner:** <name>
- **Evidence:** load test report, dashboard, alert policy
- **Load tested to:** <N> req/s (<M>x expected)
- **Rollback:** <command + owner>
- **Feature flag:** <name + default state>

### [<GO / NO-GO / RISK>] Legal / Compliance
- ...

### [<GO / NO-GO / RISK>] Support
- ...

### [<GO / NO-GO / RISK>] Marketing
- ...

### [<GO / NO-GO / RISK>] Sales / Success
- ...

### [<GO / NO-GO / RISK>] Communications
- ...

## Blocking vs Non-Blocking
**Must-go (blockers):** <list>
**Nice-to-have (non-blockers):** <list>

## Rollback Plan
- **Trigger command / button:** <...>
- **Owner:** <name, 24hr contact>
- **Prior safe state:** <commit SHA / version / flag state>
- **Customer comms template:** <link to draft>
- **Internal comms cascade:** <channels to notify, in order>
- **Rehearsal date:** <YYYY-MM-DD — when was rollback tested?>

## Kill Criteria (auto-rollback triggers)
- <quantified metric> exceeds <threshold> for <duration>
- <quantified metric> ...
- <quantified metric> ...

## Pre-Mortem (top 5 failure modes)
1. **<Failure>** — prevention: <...>; detection: <...>; accepted risk: <yes/no>
2. ...

## Blast Radius
- <affected population>: <impact description>

## Launch Owner
**<Name>** — has authority to go and to abort through T-0 + 24h.

## Timeline
- T-5 business days: scope freeze
- T-3 business days: final legal sign-off
- T-2 business days: final rehearsal
- T-1 day: pre-launch sync @ <time>
- T-0: launch
- T+24h: health check
- T+72h: debrief scheduled <date/time>

## Go/No-Go Decision
**Overall:** [ GO / NO-GO / CONDITIONAL ]
**Sign-off:** <decision-maker name>, <date>
**Conditions (if CONDITIONAL):** <what must flip green before launch>
```
