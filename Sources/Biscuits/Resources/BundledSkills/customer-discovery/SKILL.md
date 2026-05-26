---
name: customer-discovery
description: Run jobs-to-be-done customer interviews that produce decision-grade signal instead of flattery, and synthesise the results into a ranked demand map.
trust: curated
version: 1.0.0
categories: [product, research, strategy]
---

# customer-discovery

## When to use
Invoke when the user says "talk to users", "customer interviews", "validate this idea", "find product-market fit", "JTBD", "discovery calls", "are people willing to pay", "what do customers actually want". Use for pre-build validation, post-launch churn investigation, pricing/packaging research, or feature prioritisation when analytics alone cannot explain user behaviour.

## Procedure

1. **Reject the question "would you use this?"** Interviews that ask about the future produce hypothetical answers with zero predictive power. Every question must point to the PAST (what they actually did, last time, with names and dates) or to the PRESENT (what they are doing right now, today). Hypotheticals get cut from the script.
2. **Pick the right cohort.** Separate 4 groups: (a) current happy users, (b) current unhappy users, (c) churned users (the single highest-signal group, always undersampled), (d) considered-but-didn't-buy. Interview at least 3 from each — conclusions drawn from only (a) are marketing copy, not research.
3. **Write a script, not a questionnaire.** The script is 6-8 open questions ordered: setup (context) → trigger (what made you start looking) → journey (what did you try) → anxiety (what almost stopped you) → habits (what do you do now) → value (if this disappeared tomorrow, what breaks) → demographics (as a final sweep, never first). Questionnaires get yes/no answers. Scripts get stories.
4. **Ask "tell me about the last time you…"** The single most-productive question pattern in all discovery. Last time you bought a tool like ours. Last time you tried to solve problem X. Last time you pushed back on spending budget. Concrete events unlock memory; abstract preferences produce confabulation.
5. **Time it to 30 minutes, not 60.** People underestimate their availability by 2x. A booked 60-minute call that runs 25 minutes is worse than a booked 30-minute call that ends on time — you don't get to cancel a planned 60-minute block.
6. **Silence is a tool.** After a user finishes answering, wait 4 seconds before the next question. The best single sentence of the interview usually comes in seconds 3-5 of that silence. Trained interviewers practice this; untrained ones fill the silence and lose the signal.
7. **Listen for switch moments.** "I was using X and then switched to Y because…" is the highest-signal utterance. Record the trigger (what event made them look), the anxiety (what almost stopped them from switching), and the job (what progress they were trying to make). These three together are the JTBD forces map.
8. **Capture willingness-to-pay with the "Van Westendorp 4".** Near the end, ask: at what price would this be (a) so cheap you'd question quality, (b) a bargain, (c) getting expensive but still worth it, (d) too expensive to consider. Four numbers per person; the intersection of b/c curves across the cohort is the optimal price band. Free-text "how much would you pay" returns noise.
9. **Record (with consent), transcribe, tag.** Tag every quote with: persona, job, pain, gain, anxiety, switch-trigger, desired-outcome. Tags feed the synthesis. Unrecorded interviews lose 70% of signal within 24 hours.
10. **Synthesise after N=5 per cohort, not after each call.** Early synthesis biases later interviews. Run all calls in a cohort first; then synthesise. Look for the quotes that appeared verbatim from 3+ independent users — those are the real signals. One-off observations are hypotheses for the next round.
11. **Produce the demand map.** Ranked list of jobs-to-be-done with: (a) frequency in the cohort, (b) severity when the job goes unmet, (c) how well current alternatives serve it, (d) evidence quotes. Frequency × severity ÷ existing-solution-quality = opportunity score. Build against the top 3.
12. **Write the "where we were wrong" section.** The hypothesis going in, vs what the interviews showed. If nothing changed, the interviews probably weren't deep enough — the observer-expectancy effect is strong here. Discovery rounds without surprises are suspicious.

## Pitfalls
- Leading questions: "Don't you agree that X is painful?" is marketing research. "Tell me about the last time you dealt with X" is customer research.
- Talking about the solution. If you demo, you've ended discovery and started sales. Keep the solution out of the room until the demand map is built. Dedicate the first round of calls to demand; run solution calls separately after.
- Recruiting from your warm network. Friends-of-friends lie politely. Pay $50-100 for strangers from the actual target segment; the signal is 10x better.
- Recruiting only users who responded to outreach. The people who DIDN'T respond are the majority — and the response bias makes your survey optimistic. Churned users especially require persistent, personal outreach.
- Scoring by "number of people who said X". Two enterprise buyers saying the same thing outweighs ten free-tier users saying something else — weight by economic segment.
- Treating willingness-to-pay as a single number. It's a distribution. Report the 25th/50th/75th percentiles, not the mean.
- Skipping the switch-trigger. Without it, you know there's a problem but not what causes someone to act on it. The trigger is usually what you'd put in the marketing copy.
- Going straight to action items. The synthesis produces HYPOTHESES, not conclusions. The hypotheses feed the next round of interviews or an A/B test — they are not a product roadmap on their own.
- Anchoring the interview on demographics. "Tell me about your role" as question 1 produces scripted answers. Put demographics at the end; ask for stories first while the person is still relaxed.

## Verification
- At least 3 interviews per cohort (happy / unhappy / churned / passed-on), minimum 12 total.
- Each call has a recording + transcript + tagged quote log.
- Every "signal" in the synthesis has ≥3 supporting quotes from ≥3 separate interviews.
- Willingness-to-pay is reported as a distribution with N, p25, p50, p75.
- A "where we were wrong" section exists and is non-trivial.
- Demand map is ranked by opportunity score, not by loudness.
- Raw quotes appear inline in the synthesis; no paraphrasing without the verbatim backing it.

## Output format
```
# Customer Discovery: <segment / feature> — <YYYY-MM-DD>

## Cohort & recruiting
- Happy users: <N> interviewed, recruited via <channel>, compensated <amount or none>.
- Unhappy users: <N>, via <...>
- Churned: <N>, via <...>
- Considered-but-passed: <N>, via <...>
- Total interviews: <N>

## Going-in hypothesis
- <The thing we believed before we talked to anyone. Keep this honest.>

## Jobs-to-be-done (ranked by opportunity score)

### 1. <Verb + object + context> — opportunity: <HIGH/MED/LOW>
- **Frequency in cohort:** <N/total users mentioned>
- **Severity when unmet:** <quote evidence>
- **Current alternative(s):** <list>, satisfaction <1-5>
- **Switch trigger:** <specific event that makes someone act>
- **Anxiety:** <what almost stops them from switching>
- **Desired outcome:** <stated in their words>
- **Evidence quotes:**
  > "<verbatim>" — <user tag>, <cohort>
  > "<verbatim>" — <user tag>, <cohort>
  > "<verbatim>" — <user tag>, <cohort>

### 2. <next job>
...

## Pricing signal (Van Westendorp)
| Price point | p25 | p50 | p75 | N |
|---|---|---|---|---|
| Too cheap | $ | $ | $ | |
| Bargain | $ | $ | $ | |
| Getting expensive | $ | $ | $ | |
| Too expensive | $ | $ | $ | |

- **Acceptable range** (intersection of bargain↑ and getting-expensive↓): $<low> – $<high>
- **Point of marginal cheapness** (too-cheap↑ ∩ bargain↓): $<>
- **Point of marginal expensiveness** (getting-expensive↑ ∩ too-expensive↓): $<>
- **Optimal price point** (too-cheap ∩ too-expensive intersection): $<>

## Where we were wrong
- **Hypothesis:** <going-in belief>
- **Reality:** <what the interviews showed>
- **Implication:** <what changes in the roadmap / positioning>

## Recommendations (hypotheses for next round, NOT product backlog)
1. <hypothesis> — test via <interview round 2 / A/B test / prototype>
2. ...

## Unknowns / next round targets
- <segment we didn't talk to>
- <job we heard hints of but couldn't validate at N=3>
```
