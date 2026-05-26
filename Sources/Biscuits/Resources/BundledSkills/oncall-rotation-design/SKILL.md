---
name: oncall-rotation-design
description: Design an on-call rotation people don't quit over — humane cadence, clean handoffs, coupled runbooks, paging thresholds tuned to signal, and explicit compensation.
trust: curated
version: 1.0.0
categories: [ops, management, reliability]
---

# oncall-rotation-design

## When to use
Invoke when establishing an on-call program for the first time, auditing a broken rotation (high burnout / attrition / missed pages), designing a new service's paging policy, or rolling out follow-the-sun. Triggered by: "on-call", "oncall rotation", "paging policy", "PagerDuty setup", "our oncall is broken", "who's primary this week".

## Procedure

1. **Rotation cadence — one-week primary is the default**. Shorter (4-day shifts) burns weekends faster; longer (two-week) causes on-call fatigue and context loss. One week starting Wednesday morning (NOT Monday — avoids handing off a fresh incident into someone's weekend) is the sweet spot for most teams.
2. **Team size — minimum 6 engineers per rotation**. 6 engineers on weekly rotation = on-call every ~6 weeks. 4 engineers = every 4 weeks = burnout. If you have fewer than 6, either pause the rotation, add contractors, or couple with another team. Never run a rotation of 3 or fewer.
3. **Primary + secondary model**. Primary takes all pages. Secondary takes the page if primary doesn't ack in 15 minutes (auto-escalation). Secondary is NOT a babysitter — they only get involved on escalation. Weekly rotation for both, offset so primary's prior week = secondary's this week (continuity).
4. **Handoff protocol — mandatory synchronous 15-min meeting**:
   - Outgoing primary walks the new primary through:
     - Any open incidents / follow-ups from the week
     - Noisy alerts that are firing but not real (with a note: "plan to fix next sprint")
     - Deployments landing in the next 24h
     - Any customer escalations routed to on-call
   - Handoff doc written into a persistent channel (Slack / Google Doc / wiki)
   - Missed handoff = incoming primary has no context = worse MTTR = team problem
5. **Runbook coupling — every paging alert MUST link to a runbook**. The alert payload includes a URL to a doc that answers:
   - What does this alert mean? (plain English)
   - What does the graph at {URL} normally look like?
   - First 3 things to check (with exact commands)
   - Escalation path if you can't fix in 30 minutes
   - Known false-positive conditions
   If the alert has no runbook, either write one or delete the alert.
6. **Paging threshold tuning — the 2-tier rule**:
   - **Tier 1 (page immediately, 24/7)**: customer-visible outage, data-loss risk, security incident, revenue loss > $X/minute. Must hit less than once per week per team. If it's pageable more often, tune it.
   - **Tier 2 (ticket in business hours)**: elevated error rate, growing queue depth, slow performance — anything that degrades but isn't an outage. Goes to a dashboard / ticket queue, not a page.
   - NEVER let warnings become pages. The single fastest way to destroy a rotation is paging for things that aren't actual incidents.
7. **Alert fatigue audit — review weekly**:
   - Every page from the past week goes in a shared doc. Columns: alert name, time, cause, action taken, was this real?
   - Any alert that fired 3+ times in a week without a real incident → tune or delete this week (not "someday")
   - Any alert that fires overnight without a real incident → critical priority to fix
   - Target: 80%+ of pages are real incidents. If below 70%, rotation is broken.
8. **Compensation — pay for on-call, don't pretend it's free**:
   - **Weekly flat fee** ($200-500/week is market rate for a tech-company SWE) OR
   - **Per-page fee** ($50-100/page after business hours) OR
   - **Time-off comp** (1 weekday off per on-call week)
   - Whatever you pick, write it down, say it publicly, make it consistent. The #1 reason on-call burns people out isn't the pages — it's resenting unpaid nights+weekends.
9. **Eligibility — NOT everyone pages at week 1**:
   - New hires: no on-call for first 60-90 days. Let them ramp, shadow an experienced on-call first.
   - Junior / mid engineers: mentored on-call (paired with senior for first rotation)
   - Managers: the argument goes both ways — some teams exclude managers (no hands-on), others require them (accountability). Pick one; be consistent.
   - NEVER force someone on-call in their first week.
10. **Follow-the-sun (only if geographically justified)**:
    - Requires 2+ teams in non-overlapping time zones (US + EU, or US + APAC)
    - Each region takes business-hours only for their local TZ
    - Handoff: 30-min overlap daily where both regions are online
    - This is 3× more operational overhead than a single team — only do it if a single team can't cover 24h without weekend paging
11. **Postmortem every real page that breached SLO**:
    - Not just "incidents" — any page that caused > 10 min of customer impact or > 30 min of engineer time
    - Blameless template: what happened / when / what we tried / what we learned / what we'll change
    - Assigned action items with due dates; track to completion
    - Write up within 5 business days of the incident; share team-wide
12. **Rotation health dashboard — measure monthly**:
    - Pages per rotation (target: ≤5 actionable, ≤2 after hours)
    - Time to acknowledge (target: ≤5 min for Tier 1)
    - MTTR (target: varies by severity)
    - Engineer NPS for on-call (quarterly survey, honest open-text)
    - Attrition rate of people who did on-call last 6 months (this is the leading indicator of broken rotation)

## Pitfalls
- Running a 3-person rotation "to save money." You'll pay it back 10× in attrition and incidents.
- Leaving the rotation schedule in someone's head. Use PagerDuty / Opsgenie / Grafana OnCall. The schedule is durable.
- Hero culture: "Oh, Sarah always fixes the DB issues." That's a rotation you've accidentally put on one person.
- Silent rotations: "Oh yeah, Alex is primary this week, did I not say?" Post the schedule in a public channel weekly.
- Paging ONE person for EVERY team's alerts. Rotation must match team ownership, not organizational convenience.
- No escalation path. When primary can't fix it in 30 min, who do they wake up? Write it down.
- Runbook in an outdated wiki no one can find. The runbook URL goes in the alert payload.
- On-call shift starting Monday morning. First incident arrives 30 min into your first day of a stressful week. Start shifts midweek.
- Silent burnout. If anyone says "I dread my on-call week" — that's not a personal problem, that's a rotation-design problem. Act on it.

## Verification
- Rotation has ≥6 engineers.
- Primary + secondary, 15-min auto-escalation.
- Every paging alert has a runbook URL.
- Tier 1 pages are <5 per week per team; most are real incidents (≥70%).
- Handoff doc written every week, read by incoming primary.
- Explicit compensation policy documented.
- Postmortem culture: blameless, shared, action items tracked.
- NPS survey on on-call run quarterly; results shared with the team.

## Output format
```
# <Team> On-Call Rotation

## Cadence
- Shift length: <1 week>
- Start day/time: <Wed 9:00 local>
- Primary + secondary model: <yes/no>
- Auto-escalation: <15 min>

## Roster
| Engineer | Eligible | Notes |
|----------|----------|-------|
| <name>   | ✅       | <senior / mentoring new hire> |
| <name>   | ❌       | <new hire — on-call starts MM-DD> |

## Compensation
- Policy: <weekly flat / per-page / comp day>
- Rate: $<>/week, paid through <payroll vendor>
- Holidays: <double rate, or extra comp day>

## Alert tiers
### Tier 1 — 24/7 page
- Pageable count last 30 days: <>
- Known alert list: <link to alert definitions>

### Tier 2 — business hours only
- Ticket queue: <link>
- Daily triage by: <role/team>

## Handoff
- When: <every Wed 9:00 synchronously>
- Doc template: <link>
- Who attends: <outgoing primary, incoming primary, tech lead optional>

## Runbooks
- Index: <link>
- Every paging alert points here: <yes/no>
- Review cadence: <monthly, owned by: >

## Postmortem policy
- Triggers: <criteria>
- Template: <link>
- Review meeting: <weekly / biweekly>
- Action-item tracker: <link>

## Health metrics (reviewed monthly)
- Pages/rotation: <>
- After-hours pages/rotation: <>
- Time-to-ack p50 / p95: <>
- MTTR p50 / p95: <>
- On-call NPS (0-10): <>
- 6-month attrition among past on-call engineers: <%>
```
