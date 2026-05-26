---
name: exec-hiring-interview
description: Interview and evaluate executive candidates (VPE, CTO, CPO, CFO, VP Sales) using structured competency loops, scorecards, back-channel diligence, and the specific failure modes that show up only at exec tier.
trust: curated
version: 1.0.0
categories: [hiring, leadership, operations]
---

# exec-hiring-interview

## When to use
Invoke when the user asks to plan an executive interview, evaluate a senior leadership candidate, design a C-level scorecard, or make a hiring decision for VP+ roles. Triggers: "interview this VP candidate", "evaluate this CTO", "design hiring loop for CFO", "reference check an exec", "we're hiring a head of X", "our first VP hire".

Do NOT use for individual-contributor or manager-level hiring. Exec hiring is categorically different — you're hiring someone whose judgment replaces yours in a domain, not someone who executes to your direction.

## Why exec hiring is different from IC hiring

1. **The work sample is indirect.** An engineer writes code in the interview. A VP of Engineering cannot ship an org in the interview. You're evaluating judgment, taste, and decision frameworks — all of which are easy to fake for one hour.

2. **The failure mode is delayed.** A bad IC hire surfaces in 60 days. A bad VP hire surfaces in 6-9 months, by which point they've made 20 other hires, set a direction, and embedded politically. Getting them out costs 6-12 months of company time.

3. **References lie more.** Former bosses of an exec are often doing them a favor by giving a warm reference. The people who would tell you the truth are former directs, former peers, and people 2 levels below.

4. **The signal is in the pattern, not the moment.** One great answer proves nothing. You need 5+ hours of interviewing across 3+ competencies plus back-channel references to form a judgment.

5. **Fit kills more exec hires than skill.** Most failed exec hires had the capability but mismatched on stage (early-stage vs scale-up), culture (metrics-first vs narrative-first), or CEO operating style (autonomy vs close collaboration).

## The 6 competencies every exec must pass (and how to test each)

### 1. Strategic judgment
**What it is:** Can they look at an ambiguous situation, identify the 2-3 things that matter, and make a defensible call?

**How to test:** Case interview. Give them a real situation from your company (anonymized) and ask how they'd diagnose and solve it. Push for 3 layers deep. Good answers include what they'd decide NOT to do and what evidence would change their mind.

**Red flags:** Playbook answers without company-specific reasoning. Inability to name a bad outcome or trade-off. Claims there's no trade-off.

### 2. People judgment & team building
**What it is:** Can they assess talent accurately, attract the right people, manage out underperformers, and build a team that's stronger than the sum of its parts?

**How to test:** Ask them to walk through their current team — who's a top performer, who's struggling, what they've done about each in the last 6 months. Ask about a low-performer they had to let go: why, how they handled it, what they'd do differently.

**Red flags:** Every team member is "great" or "solid" (inflates assessments). Can't articulate why a top performer is top. Has never fired anyone at the exec level — either they've avoided it or they don't remember (both bad).

### 3. Operational execution
**What it is:** Do they build the mechanisms (OKRs, 1:1 cadence, review ops, forecasting, post-mortems) that turn intent into results?

**How to test:** "Walk me through your first 90 days at your last company. What did you do week 1? Week 4? Week 12?" Look for concrete mechanisms, not just "I met with the team."

**Red flags:** Vague about process. All answers are "I rolled up my sleeves" — fine for a senior IC, inadequate for an exec who must operate at scale.

### 4. Communication & influence (internal + external)
**What it is:** Can they write a board memo, deliver hard news to a team of 200, sell a vision to skeptical investors, and push back on a CEO who's wrong?

**How to test:** Have them deliver a 10-minute presentation on a topic from their domain to 3-4 people. Ask them to write a 1-page memo to the CEO explaining why they'd do something unpopular. Pay attention to structure, concision, and ability to handle objections.

**Red flags:** Can't get to the point. Uses jargon instead of answering the question. Avoids conflict — crucial exec skill is disagreeing with grace.

### 5. Domain craft
**What it is:** Do they actually know the thing they're being hired to do at a level that inspires confidence?

**How to test:** Domain-specific deep dive — SQL query for a data leader, sales methodology for a VP Sales, unit-test strategy for a VPE, revenue recognition for a CFO. Two questions the candidate definitely doesn't expect, to see how they think on unfamiliar ground in their own domain.

**Red flags:** Bluffs technical questions. Cites a framework without being able to apply it to a concrete scenario. Outdated mental models (hasn't learned anything new in 5 years).

### 6. Stage fit & values fit
**What it is:** Are they wired for YOUR stage and YOUR culture, or for what they did before?

**How to test:** "What was it like going from a 500-person company to a 50-person one? What was surprising?" (for someone who's coming from bigger to smaller — which is the most common failure mode). "Tell me about a time you disagreed with your CEO. What did you do?"

**Red flags:** Nostalgia for their last company's processes. "At Google we would..." / "At Stripe we did..." — the candidate is trying to recreate their last job. Needs structure and resources you can't provide.

## Interview loop architecture

For a C-level hire, plan 8-12 hours of structured interviewing across 4-6 sessions over 3-4 weeks. Drag-out is deliberate — it shows how they operate under ambiguity and how they behave when they're not being interviewed.

**Session 1 — CEO first meeting (60 min):** Chemistry check. Are they someone you'd want in your life for 5 years? Discuss the mission and the hard version of the job. Probe for motivation.

**Session 2 — Competency deep dives (2-3 hours across 2-3 interviewers):**
- Strategic judgment (case interview)
- People judgment (team review from current role)
- Domain craft (technical deep-dive)

**Session 3 — Work sample (2-3 hours):**
- Give a real strategic document to critique
- Ask for a written 1-page memo on a topic they'll face in the first 90 days
- Have them present the memo to 3-4 people including at least one direct-report-level person they'd manage

**Session 4 — Operating style (60-90 min with a peer exec):**
- How do you run 1:1s, staff meetings, planning cycles?
- What's your decision-making cadence?
- How do you handle disagreement with the CEO / board?

**Session 5 — Reverse interview (60 min):**
- Let the candidate interview YOU. What questions do they ask? Serious candidates probe org health, CEO operating style, trajectory, and risks. Shallow candidates ask about office location and benefits.

**Session 6 — Final (60 min with CEO + at least one board member or senior adviser):**
- Discuss the offer, compensation, onboarding plan, and first-90-day outcomes.
- This is the close, not the evaluation. By this point the decision should be made.

## Scorecard (use consistently across candidates)

For each of the 6 competencies, score 1-5:
- **1 = Below bar.** Cannot do the job.
- **2 = Concerns.** Could do the job with significant support; has material gaps.
- **3 = Meets bar.** Solid, would hire if no better candidate exists.
- **4 = Strong hire.** Above the bar; team will be materially better with them.
- **5 = Exceptional.** Transformative; rare in the market.

**Decision rule:**
- All 6 scores ≥ 3 AND at least 2 scores ≥ 4 → hire
- Any score ≤ 2 → do not hire (no rescuing)
- All 3s → almost never hire (mediocrity at exec level destroys teams)
- 5s in isolation are suspect — probably scoring the person, not the signal

## Back-channel reference checks

The references the candidate gives you are a starting point, not the answer. Do 2 LAYERS of references:

**Layer 1 — Provided references (4-5 calls, 30 min each):**
- At least one former boss
- At least one former peer
- At least one former direct report
- Ask specific questions: "Would you hire them again? Why or why not?" / "Top strength? Top development area?" / "What do you wish someone had told YOU before hiring them?" / "How did they handle [specific hard situation]?"

**Layer 2 — Back-channel references (2-4 calls, 20 min each):**
- People you find via LinkedIn overlap — former directs they DIDN'T list, former peers they worked with at the same time.
- Warm intro through your network. Signal that conversation is off-the-record.
- The answer to "what am I not going to find out from the official references?" is where the signal is.

**Red flag patterns to listen for:**
- Vague answers about why they left (they may have been pushed out and no one will say)
- "Strong leader" with no specific examples (generic praise = weak signal)
- Silence or a pause after "would you hire again" (huge signal — the person can't lie comfortably but won't tell you the truth unprompted)
- Specific examples of micromanagement, ego, or conflict that the candidate didn't self-report
- Multiple references describe the same failure pattern

## The 8 traps that kill exec hiring

1. **Halo effect from pedigree.** Ex-Google / ex-Stripe / ex-Apple does not predict performance at your stage. Some of the worst hires I've seen came from top-tier companies where they were mediocre in a big machine.
2. **Confirmation bias after the first good interview.** Once you've decided you like them, every subsequent data point will confirm. Assign a designated skeptic who looks for disconfirming evidence.
3. **Over-indexing on likeability.** Warmth doesn't predict performance — sometimes it inversely correlates (likeable people avoid hard decisions). Ask: would you want this person to deliver you hard news?
4. **Under-indexing on stage fit.** A great VP at a 2000-person company can be a disaster at 30 people. They're used to infrastructure they won't have.
5. **Founder's ego hiring.** "Finally I can delegate X!" → You hire someone to make the discomfort go away, not to do the job. Red flag: you're more excited to NOT do the work than to hire this specific person.
6. **Not doing back-channel references.** The #1 predictor of exec hire success is the back-channel. If you can't get 2-3 off-reference calls, extend the process until you can.
7. **Rushing the close.** A candidate who says "I have another offer, I need to decide by Friday" is either testing you or genuinely has another offer — either way, call the other company if you can. Never shortcut a reference check to beat a deadline.
8. **Compensation anchor-and-adjust.** Deciding comp from what the candidate is currently making is wrong. Comp should be based on the role's market value at your stage, not the candidate's salary history.

## First-90-day plan (co-created with the candidate before they sign)

Have the candidate write a 1-page plan for their first 90 days. Review together in the offer stage. Before they sign, align on:

- **30 days:** Listening tour, diagnosis, 2-3 initial hypotheses about what needs to change, no public changes yet.
- **60 days:** Specific team assessments (who stays, who needs development, where the gaps are), 2-3 committed priorities, operating mechanism changes introduced.
- **90 days:** First visible impact (a hire, a reorganization, a metric move, a strategic shift), published 1-pager to the broader org, first written reflection on what was wrong in their 30-day hypotheses.

If the candidate can't write this plan clearly, they aren't ready. If they refuse to write it, that's a bigger red flag.

## Procedure

1. **Define the role precisely.** Not "we need a VPE" — what does VPE mean here? Are they hiring, deploying process, writing code, shaping architecture, fixing cross-team politics? Be specific about the 3 outcomes you need in year 1.

2. **Write the scorecard BEFORE interviewing.** Competencies + weights + what "meets bar" looks like. If you can't agree internally on what good looks like, stop hiring and align first.

3. **Source broadly.** Exec hires are won at the top of the funnel. 30+ candidates at first-contact stage, 8-10 at first interview, 3-4 at late stage, 1 offer.

4. **Run the 6-session loop consistently across all candidates.** Same questions, same interviewers, same rubric. Variability in the loop = bias amplification.

5. **Debrief after every stage.** Written scorecards from each interviewer BEFORE the group discussion. Discussion-first causes anchoring. Compare written notes, then discuss.

6. **Back-channel reference check.** Before making an offer, not after. Offers reduce the incentive to do hard diligence.

7. **Co-create the first-90-day plan.** Use it as both an evaluation tool and an onboarding agreement.

8. **Extend offer with clear terms.** Base, bonus, equity (4-year vest, 1-year cliff, potential double-trigger acceleration at C-level), signing bonus if relocating, exit provisions. Sign the offer with the candidate, don't email-and-wait.

9. **Integration plan.** First 30 days have a specific onboarding cadence with the CEO — 1:1 3× week for week 1-2, 2× week for week 3-4, weekly after. Lower the failure rate by catching drift early.

## Output format

When evaluating an exec candidate, produce:

```
# Exec Hire Evaluation: {candidate-name} / {role}
Date: {date}
Stage: [Sourcing | Interviewing | Final | Offer]

## Role Definition
- Outcomes in year 1: ...
- Competencies weighted: ...
- Stage fit profile: ...

## Competency Scorecard (1-5)
| Competency | Score | Notes | Evidence |
|---|---|---|---|
| Strategic judgment | ? | ? | ? |
| People judgment | ? | ? | ? |
| Operational execution | ? | ? | ? |
| Communication & influence | ? | ? | ? |
| Domain craft | ? | ? | ? |
| Stage & values fit | ? | ? | ? |

## Strengths (top 2)
- ...

## Risks / Gaps (top 2)
- ... with mitigation plan

## Reference Summary
- Official: [number] calls, net signal
- Back-channel: [number] calls, net signal
- Key new information from references: ...

## First-90-Day Plan Review
- Quality of plan: ...
- Alignment with company priorities: ...
- Missing elements: ...

## Recommendation
- [ ] Hire — strong fit
- [ ] Hire — with onboarding support on [gaps]
- [ ] Extend process — need more signal on [specific]
- [ ] Pass — [reason]

## Comp / Offer Structure
- Base: ...
- Bonus / STI: ...
- Equity: ... (vest schedule, acceleration terms)
- Sign-on: ...
```

## Pitfalls
- Deciding after 1 interview. Exec hiring is a pattern recognition over hours of data.
- Using the same interviewers for every candidate (introduces consistent bias).
- Letting the loudest interviewer dominate the debrief.
- Hiring to a gap you feel, not a role you've defined.
- Ignoring that references need to be chased down, not checked off.
- Closing on price when the candidate is negotiating on ambiguity (often the real concern is fit or role clarity).
- Not writing things down. Memory distorts; the written scorecard from interview day is evidence.
- Skipping the first-90-day plan as a pre-offer artifact.
- Hiring a "safe" candidate (all 3s). Safe exec hires destroy organizations more slowly than bold mistakes, but they destroy them just as surely.
- Failing to plan for the bad case. Always have a 6-month check-in with a concrete "what would success look like" and a willingness to act on it.

## Verification
- 6 competencies scored 1-5 with written evidence per score.
- At least 5 references contacted, including 2+ back-channel.
- A first-90-day plan has been co-created before offer.
- Stage-fit and values-fit have been explicitly evaluated, not assumed.
- The offer is for a defined role with year-1 outcomes, not just a title.
- Onboarding plan exists with a specific week-by-week cadence.
- A written post-offer check-in plan exists at 30/60/90 days.
