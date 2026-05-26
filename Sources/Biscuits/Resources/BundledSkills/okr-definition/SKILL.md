---
name: okr-definition
description: Write Objectives and Key Results that are outcome-measurable, ambitious, and force prioritisation — not sandbagged activity lists rebranded as OKRs.
trust: curated
version: 1.0.0
categories: [management, strategy, planning]
---

# okr-definition

## When to use
Invoke when the user says "write OKRs", "quarter planning", "team objectives", "define key results", "our OKRs aren't working", "OKR review", "goal setting". Use for team/company quarterly or annual planning, or when an existing OKR set has degenerated into a status-update template.

## Procedure

1. **Objective ≠ Key Result ≠ Initiative.** Three different things, different grammars, different purposes:
   - **Objective** = qualitative direction (verb + strategic outcome). "Become the default AI agent for developer workflows."
   - **Key Result** = quantitative outcome that proves the objective is happening. Numbers. Thresholds. Dates. "MAU among professional developers grows from 4k to 20k by Q4."
   - **Initiative** = activity you'll run to move the KR. "Ship VS Code extension." These belong in the roadmap, NOT in the OKR doc.
   Most broken OKRs I see have Initiatives masquerading as Key Results ("Ship feature X by date"). That's a deliverable, not an outcome.
2. **An OKR is a bet, not a plan.** A plan is something you commit to execute. A bet is something you set a stretch target on, fund an attempt at, and judge the result honestly. If the team is 100% confident of hitting the KR, it's sandbagged and not an OKR. Target 70% confidence: challenging, not delusional.
3. **One organisation = 3-5 objectives. One team = 2-4. One person = max 2.** More than that, and none of them are the priority. Prioritisation is subtraction; if the list isn't short enough to be painful, you haven't prioritised.
4. **Outcome KRs, never output KRs.** "Ship 10 features" = output. "Retention of shipped features > 60% D30" = outcome. Output is in your control; outcome is what actually matters. Yes, outcomes are scarier and harder to measure — that's the point. Output-OKRs become a task list where success = busyness, not impact.
5. **Every KR has a baseline and a target.** "Grow MAU" is not a KR. "MAU from 4,000 (Q3 ending) to 20,000 by Dec 31" is. Without baseline, you can't measure progress; without target, there's nothing to hit. Include units.
6. **Every KR has a confidence score that gets updated weekly.** 0-10 scale. Starting at 5 ("50/50"). At each check-in, owner updates: 7 = on track, 3 = in trouble, 1 = not going to happen. Trend matters more than absolute — three weeks of 3→2→1 is an emergency; three weeks of 5→6→7 is healthy.
7. **KRs should pull in different directions.** A good set of KRs creates tension. If all 4 KRs are "grow X", the team optimises for growth at all costs. Pair one growth KR with one quality KR with one efficiency KR — then the hard decisions about prioritisation surface naturally. Classic pattern: usage ↑, quality (NPS, error rate) ↑, cost per ↓ all in the same set.
8. **Define the "definition of scored".** Before the quarter starts, specify how each KR will be measured: data source, query, owner, refresh cadence. At quarter end, there should be zero ambiguity about whether the KR hit. The most common failure mode is a KR that couldn't be measured because the instrumentation wasn't in place.
9. **Don't tie compensation to OKR scoring.** This is heresy in some shops but non-negotiable: if comp is tied to OKR hit rate, every team sandbags the targets to 90% confidence. OKRs become a negotiation, not a bet. Use them to align and signal, not to pay. Performance review is a separate conversation.
10. **Cascade loosely, not literally.** Team OKRs should support the company OKRs but don't have to be 1:1 child rows. A team's best contribution to the company objective might be a completely different KR than what's written at the top. Over-cascading makes teams optimise for making their row green, not for moving the company metric.
11. **The weekly check-in is 15 minutes.** Not 60. Per-KR: confidence score (1-10), one-line update, one-line blocker. If the check-in is longer, the OKRs have too many KRs. Cut.
12. **At quarter end, score honestly.** 1.0 = hit the target; 0.7 = most of the way; 0.3 = partial; 0.0 = missed. A team averaging 0.7 is in the healthy stretch zone. A team averaging 1.0 is sandbagging. A team averaging below 0.3 is either attempting something genuinely hard (fine) or systemically broken (investigate).

## Pitfalls
- Restating the roadmap as OKRs. The OKRs should be the top of the pyramid; the roadmap serves them, not the other way around.
- "Launch <feature>" as a KR. That's an initiative. The KR is the OUTCOME of the launch — revenue, adoption, retention — not the launch itself.
- More than 5 KRs per objective. Nobody can prioritise 5 equally-weighted outcomes. Cut.
- KRs that are 100% backstopped by a team other than the KR owner. Ownership splits produce diffusion; one throat to choke per KR.
- A vague objective that could be recycled any quarter. "Improve the product" is a brand value, not an objective. Objectives should be time-bounded and strategic — something that makes sense this quarter and would look weird next quarter.
- No baseline. "Grow X by 30%" without a number is aspirational; "from 1,200 to 1,560" is a KR.
- Measuring at the end of the quarter only. Without weekly check-ins, a red KR only surfaces in week 12 with no time to act.
- Tying OKR scoring to bonuses. Every single shop that has tried this has ended up with sandbagged OKRs within 2 quarters. Don't.
- Leaving "how we'll measure this" undefined. The KR "NPS > 40" with no source, cohort definition, or methodology is a wish. Specify the instrument.
- Cross-functional KRs with nobody accountable. "Engineering AND Marketing hit X" means nobody runs it. Pick one owner; the other team is a contributor.
- Running OKRs but not removing anything from the backlog. OKRs are a priority-setting tool; if nothing gets deprioritised, they're theater.
- Declaring OKRs at the start of the quarter and then never revisiting. Without weekly confidence updates, OKRs are decorative.

## Verification
- Every Objective is qualitative, ambitious, and time-bounded (this quarter / year).
- Every KR has: baseline value, target value, unit, owner, measurement method, data source.
- ≥1 KR is quality-leaning and ≥1 is efficiency-leaning (not all growth).
- Number of objectives: org ≤ 5, team ≤ 4, individual ≤ 2.
- Initiatives (things to DO) are separated from KRs (things to HIT) and live in a separate list.
- Weekly check-in ritual is scheduled and owners know their cadence.
- Scoring criteria documented: what counts as 1.0, 0.7, 0.3, 0.0.
- Confidence is tracked as a weekly series, not a one-shot declaration.

## Output format
```
# <Team / Org> OKRs — <Quarter, Year>

## Context
- **Strategic horizon this quarter:** <one paragraph — what this quarter is ABOUT>
- **Non-goals:** <what we are explicitly NOT doing, to make the "no" easier later>

## Objective 1: <Verb + strategic outcome — qualitative, ambitious, time-bounded>

**Why this objective now:** <one sentence>
**Owner:** <one human, not a team>

### KR 1.1: <Outcome metric from baseline to target by date>
- **Baseline:** <value + as-of date>
- **Target:** <value + date>
- **Measurement:** <SQL query / dashboard / vendor report>
- **Data source:** <system of record>
- **Owner:** <name>
- **Confidence (Week 1):** <n/10>

### KR 1.2: <second KR, pulling in a different direction from 1.1>
- **Baseline:** ...
- **Target:** ...
- (etc.)

### KR 1.3: <third>
- ...

### Initiatives feeding this objective (tracked separately in roadmap, NOT scored as KRs)
- <project / feature>
- <project / feature>

## Objective 2: <...>
...

## Scoring rubric
- **1.0:** Target hit or exceeded.
- **0.7:** Stretch hit; landed in the healthy "we aimed high and mostly made it" zone.
- **0.3:** Partial — moved the needle meaningfully but well short of target.
- **0.0:** Missed. Diagnose cause: wrong bet, bad execution, external event, or instrumentation failure.

## Check-in cadence
- **Weekly:** per-KR confidence update (0-10), 1 line note, 1 line blocker. Max 15 minutes total.
- **Mid-quarter:** recalibrate if >50% of KRs have confidence <3 for 3 consecutive weeks.
- **Quarter-end:** score + debrief + lessons for next quarter.

## Weekly tracking (updated throughout the quarter)
| KR | W1 | W2 | W3 | W4 | W5 | W6 | W7 | W8 | W9 | W10 | W11 | W12 | Final score |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1.1 | | | | | | | | | | | | | |
| 1.2 | | | | | | | | | | | | | |
| ... | | | | | | | | | | | | | |
```
