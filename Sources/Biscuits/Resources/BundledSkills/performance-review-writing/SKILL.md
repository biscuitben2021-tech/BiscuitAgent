---
name: performance-review-writing
description: Write a performance review that is specific, fair, and actionable — the document the employee will cite in their promotion packet or use as a growth plan, not HR boilerplate.
trust: curated
version: 1.0.0
categories: [management, writing, communication]
---

# performance-review-writing

## When to use
Invoke when you're writing a perf review for a direct report, a self-review, a 360 peer review, or a promotion packet justification. Triggered by: "write a perf review", "review for <name>", "self-review", "promotion packet", "write my review", "write this review for my report".

## Procedure

1. **Anchor to the level's rubric**. Every review is a comparison against a bar — the senior-engineer rubric, the EM bar, the staff-IC expectations. If your org has a rubric, paste it at the top of your working draft and write every paragraph against one of its bullets. If it doesn't, use Carta/Levels.fyi/Rands-in-Repose public rubrics as a reference; state which one.
2. **Collect evidence BEFORE writing**. Don't let recency bias write the review. For a 6-month cycle, build a list of:
   - Projects shipped (with outcomes, not just effort)
   - Incidents responded to (quality of response, not count)
   - Growth moments — new skills, expanded scope, harder problems owned
   - Interpersonal / collaboration signals from peers (not gossip; specifics)
   - Gaps vs level expectations — where they're not yet at bar, or where they've exceeded it
   For each: date, what they did, what the OUTCOME was (shipped; unblocked N people; reduced latency by X; mentored Y).
3. **Separate "impact" from "activity"**. Review writes that say "worked hard on the authentication refactor" get ignored. Writes that say "led the authentication refactor that eliminated a 7%/month session-loss bug, unblocking the mobile team's release" get promoted.
4. **Use the STAR frame for every claim**: Situation, Task, Action, Result. Cut anything without a Result.
5. **Separate three dimensions**, score independently:
   - **What they did** (impact, scope, outcomes)
   - **How they did it** (collaboration, trust, judgment)
   - **Growth** (trajectory, skills acquired this cycle)
   Many strong performers shine on one axis and need work on another; conflating them hides the signal.
6. **Calibrate against the level, not the team**. "Best on the team" is meaningless if the team is below bar. "Meets the staff-engineer bar in X; not yet meeting it in Y" is meaningful.
7. **Write concrete feedback, not vague adjectives**. "Needs to improve communication" is useless. "Engineering leads outside his team reported they didn't know about the database migration until 2 weeks before cutover; for similar cross-team work, write a short heads-up note 4-6 weeks ahead" is actionable.
8. **Forward-look is mandatory**. End with: "To reach the next level / to continue at bar, here's what I need to see in the next cycle." Three specific expectations, each with a way to measure.
9. **If the review is negative, write the PIP frame even if HR doesn't call it that**. Specific gaps, specific expectations, specific timeline, what support you'll provide. No surprises at review time — if something is negative here, you've said it in 1:1s for months. If you haven't, that's YOUR failure and the review should say so.
10. **Review the review from the employee's POV**. Would they feel seen? Would they know what to do Monday morning? Would they trust your judgment after reading this? If you'd be embarrassed to read it aloud to them, rewrite.
11. **For self-review**: same rules, plus — name ONE thing you wish you'd done differently. Self-reviews that only list wins lose credibility; everyone has trade-offs. And quantify. "I shipped the feature" is weaker than "I shipped the feature 3 weeks ahead of plan; saved the team ~$30K in contractor spend that would have been needed if it slipped."
12. **For 360 peer review**: focus on the 1-2 things you alone saw that their manager can't. Not "they're smart and kind" (manager knows). Yes "they repeatedly unblocked me by reviewing my PRs within 20 minutes when I pinged them; this pattern is rare and load-bearing for the team."

## Pitfalls
- Recency bias. The crisis 2 weeks ago dominates memory; the 10 months before it disappear. Kick against this by consulting your running notes.
- Halo/horn effect. One great quarter inflates everything; one bad incident deflates everything. Score each dimension separately.
- Softening negative feedback into meaninglessness. "Some have mentioned communication could be stronger" ≠ actionable. Name the situation.
- "Exceeds expectations" on every axis. If everyone exceeds, the scale is broken.
- Unfounded forward-looking claims. "Will be a senior engineer by Q3" without naming the behaviors you're watching for is a promise you can't keep.
- Writing the review as a legal document (CYA for HR). Write it as a growth document for the person. HR language is the wrong register.
- Copy-pasting between reports. Even if 80% is the same, the 20% that's specific to the person is the entire point.
- Anonymous "some people have said..." attribution. Either own the feedback yourself or source it in a way the employee can follow up on.

## Verification
- Every claim has a specific project, outcome, or observable behavior.
- What/How/Growth are scored separately.
- At least one concrete forward-looking expectation with a measurable target.
- If the review is negative, it contains no information the employee hasn't heard in 1:1s.
- The employee could take this review, highlight three lines, and walk into a promotion committee or a growth conversation.

## Output format
```
# Performance Review — <Name>, <Level>, <Cycle>

## Executive summary (2 sentences)
<Overall rating in one sentence. The one line the reader will remember.>

## Impact (What they did)
### Shipped
- <Project> — <outcome with numbers>.
- <Project> — ...

### Collaboration & reach
- <Specific cross-team example with named outcome>.

## How they worked (How they did it)
- **Strengths**: <specific behaviors observed with examples>.
- **Areas to develop**: <specific behaviors with situation examples and suggested next steps>.

## Growth
- <New skill / expanded scope / harder problem this cycle>.
- <Trajectory — are they accelerating, steady, or needs attention>.

## Calibration against level
- Meets <level> bar in: <list>
- Not yet at bar in: <list> (with what would close the gap)
- Exceeds bar in: <list>

## Forward-looking expectations (next cycle)
1. <Specific expectation with how it'll be measured>.
2. ...
3. ...

## Support I'll provide
- <What YOU will do to help them succeed in those expectations>.
```
