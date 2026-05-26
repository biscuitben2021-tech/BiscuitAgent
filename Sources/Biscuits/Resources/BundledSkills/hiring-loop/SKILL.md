---
name: hiring-loop
description: Design a structured hiring loop with calibrated scorecards, work-sample interviews over brainteasers, and a debrief protocol that surfaces signal instead of consensus.
trust: curated
version: 1.0.0
categories: [management, hiring, operations]
---

# hiring-loop

## When to use
Invoke when the user says "we're hiring for X", "design an interview loop", "interview rubric", "our hiring is broken", "how should we interview for this role", "debrief protocol", "scorecard template", "reduce false positives/negatives", "reference check questions". Use for a new role, a broken loop that's producing bad hires, or calibrating inconsistent interviewers.

## Procedure

1. **Define the role in outcomes, not activities.** "Senior engineer, 5+ years, Node.js" is a keyword match. "Ships backend features with >95% first-merge CI pass rate, mentors at least 2 junior engineers, owns on-call rotation for checkout service" is an outcome spec. Write three to five year-one outcomes before opening the req. If you can't, the role isn't defined enough to hire for.
2. **Derive the scorecard from the outcomes, not from a generic template.** For each year-one outcome, pick the 1-2 SIGNALS that predict success at it. A signal is a behaviour you can observe in an interview (not a trait). "Decomposes ambiguous problems into smaller testable units" — observable in a work sample. "Good communicator" — not a signal, it's a platitude.
3. **Pick 4-5 interview stages, each measuring DIFFERENT signals.** Redundancy in signal = waste of candidate time + high false-negative rate. Classic loop: (a) recruiter screen (logistics + deal-breakers), (b) hiring manager screen (motivation + outcome fit), (c) work sample (craft), (d) collaboration interview (how they think with someone else), (e) bar raiser / values (culture + honesty). Shorter is often better than longer.
4. **Every interview has an owner, a goal, and a time box.** One human owns the stage, scores it, and is accountable. The goal is what specific signal this stage proves or disproves — written down, not assumed. Time box ≤ 60 min. A 90-min interview is 60 min of signal + 30 min of fatigue noise.
5. **Replace brainteasers with work samples.** The single highest-validity predictor of job performance is a well-designed work sample (0.54 correlation vs 0.25 for unstructured interview). Ask the candidate to do a small version of the actual job: review a pull request, debug a stack trace, write a 1-pager on a trade-off, take-home code < 2 hours (MUST compensate — $100-300 depending on role — if >1 hour, or it signals disrespect for their time). If you've never written the work sample down and calibrated it on your own team, don't use it yet.
6. **Structured interview, not structured script.** Every interviewer uses the same MAIN question, probes follow the candidate's response, scores against the same rubric. Don't read from a script — that's a phone interview, and it tells you nothing about how the person thinks on their feet. Prepare the main question, the rubric, and 3-5 predetermined probes.
7. **Write the rubric with behavioural anchors.** 1-5 scale per signal, with behavioural anchors: "1 = unable to decompose the problem, jumps straight to code; 5 = explicitly names the ambiguity, asks 2-3 clarifying questions, sketches the decomposition before any code". Without anchors, 4 interviewers give 4 different scores on the same candidate and debrief becomes a vibes argument.
8. **Debrief BEFORE reading other interviewers' notes.** Every interviewer submits written scorecard within 24 hours of the interview, BEFORE the group debrief. Without this, the first voice anchors everyone. Reading ahead of time is the single biggest source of false consensus in a debrief.
9. **Run the debrief as a scored decision, not a consensus discussion.** At the debrief, each interviewer reads their score + one-line rationale. Then discussion. A single strong veto ("I would not work with this person because of X specific observation") should stop the hire; unanimous "yes" from every interviewer is a pass. Split vote = investigate, don't average.
10. **Calibrate against outcome, not against feeling.** Every 6 months, pull the list of hires made. For each, grade year-one outcomes. For hires that worked: which signals in the interview predicted it? For hires that didn't: what did the loop miss? Update the rubric. If you never revisit the rubric, your hiring is driven by vibes.
11. **Reference checks: ask about failure, not success.** Everyone's reference says nice things. The useful questions: "Tell me about a time this person disappointed you" / "What would you coach them to improve if they joined?" / "On a scale of 1-10, how strongly would you recommend — and what would make it a 10?" Scale questions uncover the missing signal.
12. **Decide on a timeline and stick to it.** Average loop should be ≤ 10 business days from first recruiter call to offer. Every additional week drops the close rate ~20%. Faster, structured loops beat slower, thorough-feeling loops. Shorter loop ≠ shallower loop.
13. **Write the offer with a close date.** 5-7 business days to decide. No open-ended offers — they produce backdoor negotiation with competitors and a decision frame of scarcity (for them) instead of mutual fit. If the candidate needs more time, give a short extension once, not twice.
14. **Onboarding is part of the hiring loop.** A great hire who gets 2 weeks of "just figure it out" leaves in 6 months. Define the 30/60/90-day plan before the offer is sent. It goes IN the offer conversation, not after signing.

## Pitfalls
- Hiring for pedigree. Previous company/school correlates with previous opportunity, not with future performance. School-ranking filters produce a biased funnel and miss great candidates who took non-linear paths.
- Brainteasers. "How many piano tuners in Chicago." You learn how fast someone can make up numbers under pressure — not whether they can do the job.
- Take-home projects that are 10+ hours and unpaid. Disrespectful; filters out the best candidates (who have other offers) and selects for desperate ones.
- Culture fit as a vibes check. "Culture fit" unbounded often degrades into "like the existing team" — which means "homogeneous". If you're going to evaluate culture, write down 3-5 concrete values and ask for observed behaviours per value; otherwise delete the category.
- Reading other interviewers' notes before writing your own. The single biggest source of false consensus; also the easiest habit to break — just disable the read permission until after submission.
- "They were a strong maybe" in the debrief. A strong maybe is a no. Hiring on strong maybe produces regret hires. If the signal isn't clearly positive, default to no and look for a better match.
- Running a loop so long that candidates ghost. 10 business days is the benchmark. Every additional stage should justify its existence.
- No closer call. The last 15 minutes with the would-be manager, making it personal, asking what's on their mind, addressing concerns. This moves more offers than any recruiter script.
- Negotiating on one axis only (salary). Candidates also care about equity refresh, sign-on, work-from-X, title, responsibility, onboarding support. Expand the axes to find a close.
- Hiring the first acceptable candidate because the role has been open a long time. Sunk-cost; bad hires cost 3-6 months × team cost, far more than waiting another month.
- Skipping references. References catch 10-20% of offers that the loop didn't. Do them. On finalists, three min each, focus on the deltas.
- Letting HR / recruiter make the decision. Recruiters source and coordinate; hiring manager decides; bar raiser has veto. Decision rights should be written into the loop.

## Verification
- Written outcomes (3-5 year-one outcomes) exist for the role.
- Scorecard is derived from outcomes, with 4-8 signals, each with behavioural anchors (1-5 scale).
- Work sample exists and has been run on your own team to calibrate difficulty.
- Each stage has: owner, time box, signals measured, rubric, escape hatch ("deal-breaker if…").
- Pre-debrief rule: scorecards submitted in writing before discussion, no cross-reading.
- Debrief protocol: reads → discussion → decision. Unanimous yes or strong veto; split vote = investigate.
- Offer has a close date; 30/60/90 plan is drafted before offer sent.
- Compensation is set based on market band + leveling calibration, not starting salary ask — avoids salary-history bias.
- Reference check template exists and uses failure-probing questions, not "tell me something great about X".
- Calibration review scheduled for 6 months post-hire (retroactive grading of prior hires).

## Output format
```
# Hiring Loop: <Role Title> — <Level> — <Team>

## Year-one outcomes (what "good" looks like at +12 months)
1. <Outcome, measurable>
2. <Outcome>
3. <Outcome>
(3-5 total)

## Non-goals for this role (what this role is explicitly NOT)
- <e.g., "Not a people manager. Direct reports come in 18-24 months if promoted.">
- <e.g., "Not a 20% research role.">

## Scorecard

| Signal | Why it matters | 1 (below) | 3 (expected) | 5 (exceptional) |
|---|---|---|---|---|
| <Signal, e.g. "Decomposes ambiguous problems"> | <tie to outcome> | <anchor> | <anchor> | <anchor> |
| <Signal> | ... | ... | ... | ... |
| (6-8 signals) |

## Deal-breakers (any of these = auto-reject)
- <e.g., "Cannot produce a single specific past example of shipping an end-to-end feature.">
- <e.g., "Describes former colleagues in patterns that only blame others.">

## Loop stages

### Stage 1 — Recruiter screen (30 min)
- **Owner:** <recruiter>
- **Goal:** Confirm basic fit (comp expectations, work auth, availability, location). Disqualify deal-breakers.
- **Output:** Green-light to Stage 2, or decline.

### Stage 2 — Hiring manager screen (45 min)
- **Owner:** <hiring manager>
- **Goal:** Motivation, outcome-fit, arc of career. Probe for ownership stories.
- **Main question:** "Walk me through the single project you're most proud of in the last 2 years — what was the outcome, what was your role, what would you do differently?"
- **Predetermined probes:** (5)
- **Signals measured:** <which rows of the scorecard>

### Stage 3 — Work sample (60 min live OR 90 min async)
- **Owner:** <senior IC>
- **Goal:** Craft. How do they think through a real problem in the shape of the role.
- **Prompt:** <exact problem; calibrated by running on 2+ current team members at mid-level>
- **Rubric:** <3-5 scored dimensions>
- **Time box:** 60 min (live) or 90 min (async, compensated $<X>)

### Stage 4 — Collaboration interview (45 min)
- **Owner:** <peer IC>
- **Goal:** How do they think WITH someone else? Disagreements, accepting feedback, proposing trade-offs.
- **Main question:** <a prompt that REQUIRES back-and-forth, not presentation>

### Stage 5 — Bar raiser / values (45 min)
- **Owner:** <bar raiser, rotated across teams>
- **Goal:** Culture and values. VETO-CAPABLE stage.
- **Approach:** 3-4 behavioural questions tied to company values, with specific follow-ups.
- **Values and probes:**
  - <Value>: "Tell me about a time you…" + 2 follow-up probes

### (Optional Stage 6) — Closer call (15 min)
- **Owner:** <founder / exec sponsor / skip-level>
- **Goal:** Address remaining questions, make it personal, create emotional close.

## Pre-debrief protocol
1. Each interviewer submits written scorecard within 24 hours.
2. No cross-reading of scorecards before debrief.
3. Recruiter collates but does NOT summarise.

## Debrief protocol (30 min)
1. Round-robin reads: each interviewer reads their score + 1-line rationale.
2. Discussion: delta-hunting (where did scores diverge, why?).
3. Decision rule:
   - Unanimous yes (all ≥ 4 average): advance to offer.
   - Any strong veto with specific behavioural observation: decline.
   - Split 3-2 or worse: decline unless extenuating; DO NOT average.

## Reference checks (finalists only)
- **Call 1:** Former manager — "In what situation would you rehire them? In what situation would you NOT?"
- **Call 2:** Former peer — "On a scale of 1-10, how strongly would you recommend them? What would make it a 10?"
- **Call 3 (optional):** Former report / junior colleague — "What's one thing you wish they did differently as your <manager/peer>?"

## Offer
- **Base:** $<X> (band: $<lo>–$<hi>)
- **Equity:** <shares / % / units>
- **Sign-on:** $<Y>
- **Close date:** <YYYY-MM-DD — 5-7 business days>

## 30/60/90-day plan (drafted before offer sent)
- **Day 30:** <concrete deliverable>
- **Day 60:** <concrete deliverable>
- **Day 90:** <concrete deliverable — first independent contribution>

## Calibration review schedule
- **T+6 months:** Manager rates year-one-outcome progress; compare against loop scores; update scorecard anchors.
- **T+12 months:** Full performance review; add to calibration dataset; cross-reference which signals predicted outcome.
```
