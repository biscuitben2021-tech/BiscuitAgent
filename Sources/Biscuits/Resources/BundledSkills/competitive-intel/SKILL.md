---
name: competitive-intel
description: Produce a competitor teardown — pricing, positioning, feature matrix, moat analysis, and a defensible "where we win" summary.
trust: curated
version: 1.0.0
categories: [research, strategy, product]
---

# competitive-intel

## When to use
Invoke when the user asks for a competitor analysis, market map, "how do we compare to X", teardown, feature gap analysis, or positioning work. Triggered by phrases: "competitor", "alternatives to", "compare us to", "feature matrix", "teardown", "who else does this", "positioning".

## Procedure

1. **Lock the frame in one sentence.** "This brief is for <decision>: <who> needs to <do what> by <when>." Without a decision frame, a competitive report is trivia.
2. **Enumerate the competitive set.** Direct (same job, same buyer), indirect (different job, same budget), and substitutive (the status quo the buyer defaults to if nobody wins). Miss the substitute and the whole analysis is wrong — most losses are to "do nothing" and to spreadsheets.
3. **Pull primary sources per competitor.** In this order: pricing page, docs/changelog, public case studies, job board (reveals team composition + what they're building), recent founder/CEO interviews (last 12 months), GitHub + issue tracker if open source, app store reviews if consumer, G2/Capterra reviews if B2B. Ignore marketing blog posts and analyst slideware — they describe the best day the product ever had.
4. **Build the feature matrix last, not first.** A matrix assembled before the frame is set becomes feature-checklist theatre. Build it only after step 1 and 2 so columns reflect the decision, not exhaustive capability coverage.
5. **Score on outcomes, not outputs.** "Has SSO" is an output. "Can a 500-seat buyer deploy in <2 weeks" is an outcome. Rows of the matrix should be outcomes the target buyer actually pays for.
6. **Find the moat, not the feature list.** For each competitor, name the ONE thing that is genuinely hard to copy: distribution (sales channel, embedded in a bigger product), data (proprietary corpus with network effects), switching cost (deep integration depth), brand/trust (regulated market), unit economics. If you can't name a moat in one sentence, they probably don't have one — note this, it's the attack surface.
7. **Map pricing to packaging, not just price.** A $99/mo product with a 100-seat minimum is a different product than $99/mo billed individually. Capture: seat floor, usage metering, contract term, self-serve cutoff, enterprise-only features, published-vs-negotiated discount room.
8. **Find what they WON'T build.** Read 12 months of changelog and public roadmap. What's conspicuously absent? That's the wedge. Every product is a set of tradeoffs; find the tradeoff they're publicly committed to.
9. **Triangulate reviews.** Read the 3-star reviews, not the 5- or 1-star ones. 5-star is often seeded; 1-star is often unusable edge cases. 3-star contains the actual gripes of paying users.
10. **Draft "where we win" as 3 claims with evidence per claim.** If a claim needs a conditional ("we win when the buyer is X AND needs Y"), state the conditional — honest positioning beats universal claims that break on contact with a real buyer.
11. **Draft "where we lose" honestly.** The consulting trick of hiding this section is how every incumbent gets blindsided. Name the 3 scenarios where the competitor is genuinely the right choice.
12. **Close with a decision-first summary.** The reader should know what to do in the first paragraph: "Target <segment>; position on <axis>; concede <segments>; ship <feature> before <deadline> to close <gap>."

## Pitfalls
- Feature-matrix maximalism. A 40-row matrix reads as thorough and is read by no one.
- Marketing-site literalism. Never state a competitor's claim as fact — attribute it: "Vendor X states <Y> (pricing page, 2026-04-23)."
- Ignoring the substitute. If the buyer's current answer is "Excel + Zapier", that's the competitor to beat.
- Overweighting public noise. Reddit/HN sentiment is not buyer sentiment; the people who post are not the people who pay.
- Scoring competitors on features you care about. Score them on features the TARGET BUYER cares about.
- Treating a 10-person startup and a 10 000-person incumbent as peer competitors in one matrix. Split the analysis — they play different games.
- "They don't have X yet" without asking "why not". Absence is either a gap, a deliberate choice, or about-to-ship. The last case embarrasses you in 6 months.

## Verification
- Every competitor has a named moat (or an explicit "no durable moat" note with evidence).
- Every pricing claim is dated and cites the source URL observed.
- At least one primary source per competitor beyond the homepage.
- "Where we win" has 3 claims, each with a buyer segment + a piece of evidence.
- "Where we lose" is non-empty. If it is, the analysis is flattering, not useful.
- The decision-first summary is <=4 sentences. If it's longer, the frame (step 1) was too vague.

## Output format
```
# Competitive Brief: <Space> (<Date>)
_Decision frame: <one sentence>_

## TL;DR (decision-first)
<<=4 sentences: who, where, concede, ship-by.>

## Competitive Set
- **Direct:** <Vendor A>, <Vendor B>
- **Indirect:** <Vendor C>
- **Substitute:** <what buyers do today without any of us>

## Per-Competitor Teardown
### <Vendor A>
- **Positioning:** <one sentence, their words>
- **Target buyer:** <segment, size, budget>
- **Moat:** <one sentence; "none durable" if honest>
- **Pricing & packaging:** <floor, metering, contract, gotchas>
- **What they won't build:** <from 12mo changelog analysis>
- **3-star review themes:** <top 3 gripes>
- **Evidence:** [URL, date] x N

### <Vendor B>
...

## Outcome Feature Matrix
| Outcome | Us | A | B | Substitute |
|---|---|---|---|---|
| <outcome 1> | Yes | No | Partial | No |
| <outcome 2> | ... | ... | ... | ... |

## Where We Win (claims with evidence)
1. **<Claim>** — when buyer is <X> and needs <Y>. Evidence: <...>
2. ...

## Where We Lose (the honest section)
1. <Scenario> — competitor <X> is the right answer because <reason>.
2. ...

## Recommended Actions
- [ ] <Ship/change/position — with owner + deadline>

## Sources
[1] <Title> — URL (observed <date>)
[2] ...
```
