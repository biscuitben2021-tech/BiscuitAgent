---
name: rfc-authoring
description: Write engineering RFCs that get reviewed, decided, and then referenced for years — structured for async decision making.
trust: curated
version: 1.0.0
categories: [engineering, writing, architecture]
---

# rfc-authoring

## When to use
Invoked when the user asks to write, review, or structure a Request for Comments, design doc, or tech spec. Triggered by phrases: "write an RFC", "design doc", "tech spec", "architectural decision", "propose a change", "technical proposal".

## Procedure

1. **Identify the decision being made.** The RFC exists because a decision needs to be made between ≥2 options. If there's only one option, you're writing a README, not an RFC — stop.
2. **Title = problem, not solution.** "RFC: Reduce ingest latency below 500ms" — not "RFC: Add Kafka". The title names the goal; the body debates how.
3. **TL;DR in 4 lines.** Problem, proposed solution, cost (eng weeks + runtime $), single key tradeoff. A senior reviewer decides whether to read the rest based on this block.
4. **Context + goals + non-goals.** Why now? What are we optimizing for? What are we explicitly not optimizing for? Non-goals prevent bikeshedding.
5. **Options considered (≥3).** Each option gets: one-paragraph description, estimated eng cost, operational cost, key risk, and why it might be the right choice. Enumerate option 0 (do nothing / status quo) explicitly — it's always an option.
6. **Recommendation with reasoning.** Pick one option and explain why — not "option B is best" but "option B is best given the constraint that we ship before Q3". The constraint is the real decision maker.
7. **Detailed design of the recommendation.** Data flow, API surface, state machines, storage schema, failure modes. Enough that a competent engineer can start implementing without asking questions.
8. **Migration + rollback.** How do you get from today to the proposed state? What does "oh no, revert" look like? If the answer to revert is "we can't", flag it as a red-line risk.
9. **Testing strategy.** What new tests? What breaks? Chaos/load plans if this touches perf.
10. **Observability.** New metrics, new alerts, new dashboards. If this change is invisible to operators after it ships, you've written a time bomb.
11. **Security + privacy review.** Data classifications crossed, authn/authz changes, new network paths. If any of these are yes, the RFC needs a security reviewer on the approvers list.
12. **Open questions.** Resolved / unresolved / deferred. Each unresolved with an owner + decision-needed-by date.
13. **Approvers + reviewers.** Name the people who must say yes. Distinguish from "opinions welcome" reviewers. Set a decision deadline (≥ 5 business days for complex RFCs).
14. **After approval, a "Decision" section is appended** with date, final call, and the version of the doc that's authoritative.

## Pitfalls
- **Solution-first RFCs.** Writing the design before you've stated the problem. Readers can't evaluate a solution without knowing what it solves.
- **Options that aren't real.** Listing three options but two are strawmen. Readers sniff this and disengage. Every option must be defensible.
- **Infinite RFCs.** >10 pages means the problem isn't scoped. Split or reduce.
- **No deadline.** RFCs without decision dates rot for weeks. Set one.
- **Too many approvers.** >5 approvers means nobody's accountable. Pick 2-3 with real authority.
- **Missing rollback plan.** The most important section after "what are we doing" is "what if we're wrong".

## Verification
- Title names the problem, not the solution.
- TL;DR fits in 4 lines.
- ≥3 options considered with option 0 = status quo.
- Recommendation cites the deciding constraint.
- Migration + rollback plans exist.
- Observability plan includes new alerts.
- Decision deadline is set.
- Approvers are named with roles.

## Output format
Markdown document with these sections: Title (problem statement), Status (Draft/Review/Approved/Implemented), TL;DR, Context, Goals, Non-goals, Options Considered, Recommendation, Detailed Design, Migration + Rollback, Testing, Observability, Security + Privacy, Open Questions, Approvers, Deadline. After approval, append Decision section with date + final call.
