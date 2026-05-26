---
name: prd-writing
description: Write a Product Requirements Document that engineering can actually build from and design can actually shape around.
trust: curated
version: 1.0.0
categories: [product, writing, planning]
---

# prd-writing

## When to use
Invoked when the user asks to draft, refine, or review a PRD, spec, feature brief, or product one-pager. Triggered by phrases: "write a PRD", "product spec", "feature brief", "product requirements", "shape this feature", "one-pager for".

## Procedure

1. **Lead with the customer pain, not the feature.** The first paragraph describes the user, the job-to-be-done, and the evidence the pain is real (interview quotes, support tickets, churn survey, analytics). If you cannot cite evidence, stop and go run `customer-discovery` first — the PRD is premature.
2. **State the single outcome metric.** One north-star number this feature moves. Current baseline + target delta + how you'll measure. If more than one metric moves, the scope is too broad — split the PRD.
3. **Define success gates.** What does "launch" look like? What does "kill" look like? Write the kill criteria explicitly — a number below which you retract the feature. Teams that skip this ship features nobody uses.
4. **Non-goals section.** Explicit list of what is NOT in scope. Each non-goal has a reason ("out of scope for v1 because X"). This is the load-bearing section — without it, scope creep eats the PRD.
5. **User journey, current vs proposed.** Two flowcharts or step lists side by side. The proposed journey shows screens, decisions, and system states. If you cannot draw it, the idea is not concrete enough.
6. **Functional requirements as testable statements.** Not "the system should be fast" — write "p95 list-load latency < 400ms at 10k rows". Every requirement is measurable or it doesn't count.
7. **Edge cases + error states.** Enumerate: empty states, loading states, offline, permission denied, rate limited, invalid input, race conditions. Design will thank you.
8. **Dependencies + risks.** External teams, legal review, vendor contracts, migrations. Each with owner + ETA. Risks tagged by likelihood × impact (use 3×3 grid, not 5×5).
9. **Rollout plan.** Internal → beta % → GA. Each gate has entry criteria and exit criteria. If you have a kill switch, name it.
10. **Open questions.** Un-resolved decisions with owners + decision-needed-by date. Better to surface than to hide.
11. **Appendix: research links, competitor screenshots, prior art.** Keep the body readable; park citations in the appendix.

## Pitfalls
- **Feature-first PRDs.** Writing "we will build X" before establishing why anyone needs X. The reader should be convinced before they see a screen.
- **Requirements that aren't testable.** "Intuitive", "delightful", "fast" are not requirements. They are aspirations. Engineering cannot QA them.
- **Missing non-goals.** Without them, every stakeholder assumes their pet feature is in scope.
- **Design-already-done PRDs.** If Figma mocks already exist, the shaping conversation didn't happen. Start from the problem.
- **Eternal PRDs.** If the PRD is longer than 6 pages, split it. Nobody reads 20-page PRDs; they skim and miss the important part.
- **Burying the kill criteria.** Put them in the success section, not an appendix.

## Verification
- The "why now" is answered in the first paragraph with evidence.
- One outcome metric with target delta is stated.
- Kill criteria are explicit and numeric.
- Non-goals list exists with reasons.
- Every functional requirement is measurable.
- Edge cases + error states are enumerated.
- Rollout plan has gates with entry/exit criteria.
- Document fits on 6 pages or fewer.

## Output format
Markdown document with these sections in order: Summary, Problem + Evidence, Outcome Metric, Success/Kill Gates, User Journey (current vs proposed), Functional Requirements, Edge Cases, Dependencies + Risks, Rollout Plan, Non-goals, Open Questions, Appendix.
