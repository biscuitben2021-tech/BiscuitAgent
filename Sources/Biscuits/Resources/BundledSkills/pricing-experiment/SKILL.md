---
name: pricing-experiment
description: Design and analyze price tests (A/B, geo holdout, regression discontinuity) with the statistics, guardrails, and common traps that kill most pricing changes before they reach conclusion.
trust: curated
version: 1.0.0
categories: [pricing, experimentation, growth, finance]
---

# pricing-experiment

## When to use
Invoke when the user asks to "test a price change", "raise prices", "run a pricing experiment", "price sensitivity test", "willingness-to-pay study", "pricing A/B test", "discount test", or any variant of "should we charge more for X". Also applies to packaging changes (feature bundling) and free-trial length tests, which are pricing in disguise.

Pricing tests are the single riskiest class of experiments most companies run. A bad price test can permanently churn a customer segment, poison your brand, or produce a false positive that leads to long-term revenue loss. The goal of this skill is to prevent that.

## Why pricing tests fail most of the time

1. **The metric they move in the short term is not the metric they will move in the long term.** A 20% price cut spikes conversion in week 1 but attracts lower-quality customers who churn in month 2. A 10% price increase raises ARPU but silently increases 90-day churn. Short-term revenue changes are leading indicators, not truth.

2. **You can't randomize properly.** Showing different prices to different users for the SAME product is legally risky (price discrimination claims), SEO-risky (crawlers see multiple prices), and screenshot-risky (a user takes a screenshot of the cheaper price and complains on Twitter).

3. **Contamination.** Existing customers see new-customer pricing. New-customer pricing is scraped by competitors. Sales team sees a lower price in the experiment and starts offering it as a discount.

4. **Underpowered.** Pricing effects on revenue and retention take 60-180 days to resolve. Most companies run the test for 2 weeks, declare a winner, and ship it.

## The 5 experiment designs (pick the right one)

### 1. New-customer-only A/B (the default)
Randomize NEW visitors to control price vs. treatment price, measure conversion + 90-day LTV. Existing customers are untouched.
- **Pros:** Clean randomization, no existing-customer contamination.
- **Cons:** Still has price-discrimination/screenshot risk; can't measure effect on existing-customer retention.
- **When to use:** First test, low-consideration product, high traffic (>10k visitors/week).

### 2. Geo holdout (when A/B is infeasible)
Pick matched-pair regions (e.g., US states or countries). Apply new price to one half, keep old price in the other. Run for 60-180 days.
- **Pros:** No within-region price discrimination. Handles long-term retention effects.
- **Cons:** Regional effects can contaminate (economic conditions, competitor launches). Requires 8+ pairs for statistical power.
- **When to use:** B2C SaaS, ecommerce, when A/B has screenshot/legal risk.

### 3. Regression discontinuity (for annual contract pricing)
Set a threshold (e.g., companies >50 employees pay $X; <50 pay $Y). Study the behavior just above and below the threshold over time.
- **Pros:** Uses existing pricing logic; no new randomization.
- **Cons:** Only works if you already have a threshold.
- **When to use:** Enterprise B2B with tiered pricing.

### 4. Feature flag / in-app discount
Show a discount or upsell prompt to a random subset. Don't change list price — change the offered price.
- **Pros:** Zero screenshot risk (price only shown to eligible users). Reversible.
- **Cons:** Only measures discount response, not baseline price elasticity.
- **When to use:** Testing promotional discounts, churn-save offers, upsell prompts.

### 5. Panel / survey (WTP research, not a live test)
Van Westendorp price sensitivity meter, Gabor-Granger, or conjoint analysis on a sample of 200+ respondents.
- **Pros:** Cheap, fast, no customer risk.
- **Cons:** Stated WTP ≠ actual WTP (people lie). At best a starting point for a live test.
- **When to use:** Pre-launch, before you have enough users to A/B test.

## Pre-flight checklist (before you run the test)

- [ ] **Have you stated a hypothesis in terms of a SINGLE metric + effect size?** "I expect +10% conversion at -15% price" is testable. "See if pricing works better" is not.
- [ ] **Have you calculated the minimum detectable effect?** If you have 1000 visitors/week and want to detect a 5% conversion lift with 80% power, you need ~8 weeks at p<0.05. If you can't afford 8 weeks, you can't run this test.
- [ ] **Have you pre-committed to the analysis window?** "We'll decide after 14 days" not "We'll check the dashboard daily and stop when it looks good." Peeking inflates false-positive rate.
- [ ] **Have you defined the guardrail metrics?** ARPU, churn, CSAT, refund rate, support ticket volume — if ANY of these worsen meaningfully, you rollback even if the primary metric moved.
- [ ] **Have you aligned finance / legal / sales?** Sales needs to know how to handle prospects who see the test price. Finance needs to know the forecast impact. Legal needs to approve any geographic or segment-based pricing.
- [ ] **Is existing-customer messaging ready?** If an existing customer asks why their renewal is different, what does support say?
- [ ] **Is the rollback plan concrete?** "Revert feature flag X, email pattern Y, update page Z" — not "we'll figure it out."

## Statistical methodology

1. **Power calculation first, randomization second.** Use the existing conversion rate and expected lift to compute minimum sample size. If the sample is infeasible, do not run the test.

2. **Use Bayesian or frequentist consistently.** Don't switch mid-experiment. For pricing, Bayesian with an uninformative prior is often better because it's robust to peeking.

3. **Measure the full funnel, not just conversion.** A price cut that increases visits → signup but decreases signup → paid is worse than no change. Track: impression → click → cart → pay → activation → 30-day retention → 90-day retention → 180-day LTV.

4. **Bootstrap confidence intervals on LTV.** LTV is long-tailed (a few whale customers dominate), so parametric confidence intervals are wrong. Bootstrap resample 10,000× to get honest CIs.

5. **Don't compare averages — compare the right quantile.** A pricing change can leave the mean flat while crushing the top decile (your most valuable customers). Always report p25 / p50 / p75 / p95 of LTV, not just the mean.

6. **Novelty effects.** First 7-14 days of a price change show inflated response (existing traffic reacts to novelty). Exclude the first two weeks from the primary analysis if your traffic is mostly returning users.

7. **Holiday / seasonal adjustment.** A test running over Thanksgiving / Black Friday / Christmas needs year-over-year adjustment. Either shift the test window or run a matched control from the same period last year.

## The 12 traps that kill pricing tests

1. **Anchoring bias from the dashboard.** Once the team sees a +20% signal on day 3, they cannot un-see it. Run the test blind — only the analyst sees the data until the pre-committed stop date.
2. **Simpson's paradox.** Aggregate shows a win, but every segment loses. Always report by segment (plan, region, source, vintage).
3. **Selection bias from who sees the price.** If the test is shown only to paid-ad traffic, the result doesn't generalize to organic.
4. **Rollout contamination.** New price leaks to existing customers via renewal email, billing CSV, sales deck. Audit every surface.
5. **Multiple-comparisons inflation.** Testing 3 prices simultaneously means 3 chances to get a false positive. Apply Bonferroni or only declare the best variant winner, not each individually.
6. **Forgetting the counterfactual.** "We raised prices and revenue went up" — but did it go up LESS than it would have without the raise? Need the control group.
7. **Survivorship bias in retention analysis.** A 10% price increase churns out low-payers, leaving behind high-payers, whose average retention is higher. That's composition change, not a retention improvement.
8. **Ignoring competitive dynamics.** If a competitor matches or undercuts mid-test, the test is contaminated.
9. **Deprecated variants in cache / CDN.** A visitor sees price A in one session and price B in the next because the feature flag re-rolled. Use sticky assignment (hash of user_id).
10. **Discount stacking.** Promo code discounts apply on top of test price, breaking randomization.
11. **Analytics instrumentation drift.** Mid-test, someone changes how "conversion" is measured. Freeze the definition.
12. **The 0-decimal price heuristic.** Humans react differently to $99 vs $100. Always test a prices where only the last digit differs before extrapolating the elasticity curve.

## Procedure

1. **State the question as a falsifiable hypothesis.** "If we raise monthly price from $19 to $29 for new signups, 90-day LTV will not decrease by more than 8%."

2. **Pick the experiment design** (A/B / geo / RDD / flag / survey) from the list above based on traffic, legal, and contamination constraints.

3. **Compute the power calculation.** Needed sample size, expected test duration. If infeasible, stop and redesign.

4. **Define metrics upfront:**
   - Primary: 90-day LTV per new signup (or proxy: 30-day revenue per new signup if you can't wait 90 days)
   - Secondary: Visit → signup conversion, signup → activation, ARPU, immediate revenue
   - Guardrails: Refund rate, CSAT, churn within 30 days, support tickets, NPS

5. **Define stopping rules:**
   - Minimum runtime: N weeks (from power calc)
   - Early stop for harm: if guardrail metric worsens by > K%, stop immediately
   - Early stop for win: only with pre-committed Bayesian threshold (e.g., posterior probability of positive effect > 95%)

6. **Pre-register the analysis plan.** Write down the segments, metrics, and decision criteria BEFORE looking at any data. Share with at least one person outside the project.

7. **Run the test. Do not peek.** Let the automated dashboard generate the report at the pre-committed stop date.

8. **Analyze by segment.** Plan, region, source, device, vintage. Look for Simpson's paradox.

9. **Report with confidence intervals, not point estimates.** "LTV changed from $X to $Y (95% CI: [A, B])" is the right format. "LTV went up 12%" is wrong.

10. **Decide rollout.** Full rollout, partial rollout, iterate, or kill. Match the decision to the evidence strength.

11. **Post-test monitoring.** Watch guardrail metrics for 90 days after full rollout. Pricing effects often don't stabilize for 60-180 days.

## Output format

When designing a pricing experiment, produce:

```
# Pricing Experiment Plan: {hypothesis}

## Question & Hypothesis
- Business question: ...
- Testable hypothesis: If we change {X} to {Y}, then {primary metric} will {direction} by {effect size} within {window}.

## Design
- Type: [A/B | Geo | RDD | Flag | Survey]
- Randomization unit: [visitor | account | region]
- Arms: Control ({price}), Treatment 1 ({price}), Treatment 2 ({price})
- Traffic allocation: 50/50 / 33/33/33 / etc.
- Duration: {weeks}
- Sample size required: {n}

## Metrics
- Primary: {metric} — {definition} — expected effect: {magnitude}
- Secondary: [list]
- Guardrails: [list with stopping thresholds]

## Analysis Plan (pre-registered)
- Statistical method: [Frequentist / Bayesian]
- Confidence level / posterior threshold: ...
- Segmentation: [list segments]
- Multiple-comparisons correction: [method]

## Stopping Rules
- Minimum runtime: ...
- Early stop for harm: ...
- Early stop for win: ...

## Risks & Mitigations
- [Risk → Mitigation, e.g., screenshot risk → only shown to logged-in users]

## Rollback Plan
- Concrete steps to revert if the test fails
```

## Pitfalls
- Running a pricing test on existing customers (legal + churn risk)
- Using stated WTP as if it were revealed WTP
- Declaring a winner before 60 days have elapsed for LTV-driven decisions
- Ignoring that annual contract prices take 12 months to show their full effect
- Testing the price level but not testing the price *framing* (e.g., $12/month vs $144/year vs $0.40/day)
- Treating conversion as the final metric — you must measure retention
- Not documenting what the pricing ladder was before the test (auditable baseline)
- Not pre-deciding what "enough evidence to roll out" means
- Running the test during a promotion, holiday, or competitor price change
- Conflating price and packaging. Moving a feature from free to paid is a packaging change, not a price change; measure differently.

## Verification
- The hypothesis is stated with a numerical effect size and a timeframe.
- Power calculation is shown and matches actual planned sample.
- Guardrail metrics with stopping thresholds are explicit.
- Rollback plan is concrete enough to execute without further thought.
- The plan is pre-registered (written down before data is seen).
- LTV is measured over 90+ days before declaring a win.
- Segment breakdown is in the analysis plan, not a post-hoc addition.
