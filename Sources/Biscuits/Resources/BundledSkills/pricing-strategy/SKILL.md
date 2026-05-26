---
name: pricing-strategy
description: Design value-based pricing and packaging backed by willingness-to-pay research, segment unit economics, and a rollout plan that doesn't trash existing customer NRR.
trust: curated
version: 1.0.0
categories: [product, strategy, finance]
---

# pricing-strategy

## When to use
Invoke when the user says "how should we price this", "we're raising prices", "plan packaging", "unbundle/rebundle our tiers", "usage-based vs seat-based", "migrate existing customers", "enterprise pricing", "grandfathering plan". Use for new-product pricing, re-pricing existing SKUs, monetisation of a free tier, or a usage-based → seat-based pivot (or vice versa).

## Procedure

1. **Separate pricing (how much) from packaging (what's bundled into which tier) from metric (what the customer is billed on).** Changing one without explicitly deciding the other two produces a mess. Decide the metric first — it determines everything downstream.
2. **Pick a billing metric that scales with customer value, not your cost.** Good metrics: seats, API calls, documents processed, rows synced, active end-users. Bad metrics: GB of storage (infrastructure-shaped), CPU minutes (doesn't correlate with value). If the customer gets 10x more out of it, you should capture at least some of that 10x; a flat fee leaves money on the table at the top and prices out the bottom.
3. **Build the value equation.** "For my <segment>, this product saves/makes them $<X> per <period> by <mechanism>." If you cannot fill that sentence in one line per segment, you are cost-plus pricing, not value-based pricing. Cost-plus pricing in a competitive market is a slow death.
4. **Segment by willingness-to-pay, not by feature demand.** SMB / mid-market / enterprise isn't a feature split — it's a WTP split. The same feature can be free for SMB (acquisition) and $50K for enterprise (audit logs + SSO + SLA wrap it into a different product). Package so each segment buys the tier that matches their WTP.
5. **Run Van Westendorp on each target segment.** (See `customer-discovery` skill.) You need FOUR numbers per buyer: too cheap / bargain / getting expensive / too expensive. The intersection gives an acceptable price band per segment. Do not set price from a single "how much would you pay" answer — the distribution matters.
6. **Cost floors, value ceilings.** Floor = COGS + unit-level support cost × a margin multiplier (rule of thumb: 3x for SaaS, 5x if there's heavy onboarding). Ceiling = customer's WTP from step 5. Your price sits closer to the ceiling than the floor if switching costs are high and alternatives are weak; closer to the floor if the market is commoditising.
7. **Design 3 tiers, not 2 or 5.** Three is the magic number: anchor (expensive, makes the middle look reasonable), target (where most revenue comes from), entry (acquisition). Two tiers lack an anchor; five or more cause decision paralysis and buyer-remorse negotiation. Name the tiers for value delivered, not features listed (e.g., "Growth" / "Scale" / "Enterprise" — not "Plus" / "Pro" / "Platinum").
8. **Put the right features in the right tier.** Upsell drivers (the features that make people upgrade): put one in each tier boundary so every tier has a natural reason to cross. Commodity features (table stakes): put them in every tier; withholding them punishes the customer without capturing value. Enterprise-only (SSO, SAML, audit logs, SOC2 evidence pack, named CSM, MSA redlines, data residency): bundle together; they are each worthless individually and collectively justify a 10x tier.
9. **Price anchors the perception.** Put the enterprise tier visible ($Call-us or a 5-figure number). Removing it because "we don't want to scare people" hurts the Growth tier's perceived value — the enterprise tier is there to make the middle look cheap. "Enterprise: custom" is an acceptable way to avoid listing a number while still showing the anchor exists.
10. **Decide usage-based vs seat-based vs hybrid.** Seat-based = predictable, easy to forecast for buyer and you, but caps usage and creates sharing behaviour that hides value. Usage-based = captures expansion organically, scary for buyers who can't forecast spend (→ add monthly/annual commits with overage). Hybrid (platform fee + usage) is the emerging best-of-both for mid-market. Pure-usage works when the unit is obviously value-aligned (Twilio per message). Pure-seat works when the product is the seat (Slack, Notion).
11. **Write the migration plan before the pricing page change.** Existing customers: who stays grandfathered, who gets a new offer, who gets forced over? 12-month grandfather is default for loyal customers on old plans; shorter only if strategically necessary. Give 90-day written notice of any price increase on an annual contract. Never hide the notice in a footer of an email — a CS lead calls top N accounts personally. A badly-run migration is the #1 cause of pricing-change-induced churn.
12. **Calculate the three most-important ratios before launch.** (1) Expected ARR uplift = Σ per-segment (ΔARPU × count − churn × ARPU). (2) Gross margin after re-priced COGS (if tiers bundle more support, margin can drop even if ARR rises). (3) CAC payback on the new target tier (should be < 12 months for healthy SaaS, < 6 for PLG). If any of these three break, the pricing change is not ready.
13. **Pre-commit to a rollback criterion.** "If new-trial-to-paid conversion falls below X% for 3 consecutive weeks, revert." Without this, the org will rationalise any data as proof the new pricing is working. Write the number down before launch.
14. **Measure, don't guess.** After launch, report weekly: conversion rate by tier, downgrade rate, churn rate among migrated customers, ARR by tier, sales cycle length at enterprise tier. First 90 days is the rollback window; after that, muscle-memory is set.

## Pitfalls
- Pricing from cost-plus alone. Your costs are irrelevant to the customer — only value is. Cost-plus = leaving money at the top AND pricing out the bottom.
- A single price point with no Van Westendorp. You optimised for a made-up number.
- Changing the metric and the price in the same release. Too many variables — you cannot tell which change caused the revenue move (or the churn). Sequence them.
- Raising prices on existing customers without personal outreach. A generic email is the single highest-churn event you can self-inflict. CS-lead calls for top N% of customers.
- Removing a feature from a lower tier without compensation. Net-negative changes feel like a betrayal and get posted on Reddit. Either add equivalent value or grandfather the feature for existing subscribers.
- "Contact us" for every tier. You've converted a self-serve product into a high-touch sales motion; you will lose to self-serve competitors.
- Competitor-matching pricing. If their pricing is wrong, you inherit the wrongness. And pricing is one of the hardest things to observe from outside — their list price isn't their transaction price.
- Ignoring the annualised discount curve. 10-20% off annual is a standard ratchet that moves churn-heavy monthly customers to sticky annual. Not having it leaves NRR on the floor.
- Launching pricing on a Friday. Every support question lands on Monday morning with a week of weekend frustration accumulated.
- No grandfathering for early customers. They took a bet on you; treating them like churn risks is brand damage. Grandfather liberally for the first year; re-convert with upside, not threats.
- Internal alignment skipped. Sales, CS, Support, and Finance all need to be briefed before the page changes. A CS rep who doesn't know about the new tier when a customer calls is a churn event.

## Verification
- Billing metric is explicit and ties to customer value, not your infrastructure cost.
- Per-segment WTP distribution (p25/p50/p75) is in the doc, with N per segment.
- Each tier has a one-line value statement; anchor / target / entry roles are labelled.
- Migration plan covers: grandfather policy, notice period, CS-lead accounts list, rollback criterion.
- Financial impact (ΔARR, gross margin, CAC payback) is modelled with stated assumptions.
- Rollback trigger is quantified with a specific metric and threshold.
- Comms timeline is dated: internal brief → legal review → customer notification → page change → post-launch review.

## Output format
```
# Pricing & Packaging: <Product> — <YYYY-MM-DD>

## Objective
<One line: what are we trying to achieve? E.g. "Move Growth-tier ARPU from $X to $Y without net churn > 2%.">

## Billing metric (chosen)
- **Metric:** <seats / API calls / documents / hybrid>
- **Why this metric:** <ties to value mechanism>
- **Why not alternatives:** <one line each>

## Value equation per segment
- **SMB (<n>-<m> employees):** Saves / makes $<X>/month by <mechanism>.
- **Mid-market:** ...
- **Enterprise:** ...

## Willingness-to-pay (Van Westendorp per segment)
| Segment | N | Too cheap (p50) | Bargain (p50) | Getting expensive (p50) | Too expensive (p50) | Acceptable band |
|---|---|---|---|---|---|---|
| SMB | | $ | $ | $ | $ | $–$ |
| Mid-market | | $ | $ | $ | $ | $–$ |
| Enterprise | | $ | $ | $ | $ | $–$ |

## Packaging

| | Entry (anchor = low) | Target (primary revenue) | Anchor (enterprise) |
|---|---|---|---|
| Name | <Growth / Pro / equivalent> | <Scale / Business> | <Enterprise> |
| Price | $<>/metric/month | $<>/metric/month | Custom (5-fig+) |
| Billing cycle | Monthly or annual (<discount>%) | Annual default | Annual only |
| Metric cap | <limit> | <limit / unlimited> | Unlimited |
| Features |  | (+ upsell driver A) | (+ SSO, SAML, audit log, CSM, SLA, MSA) |
| Upsell driver into next tier | <feature> | <feature> | — |

## Migration plan

### Existing customers
- **Grandfather (full):** Customers on plan X before <YYYY-MM-DD>. Keep current price for <12 months>.
- **Grandfather (partial):** Customers on plan Y. Notified <YY days> in advance, new price effective <YYYY-MM-DD>.
- **Force migration:** Customers on deprecated plan Z. <YY day> notice. CS-lead outreach for top <N> accounts.

### Notice sequence
- T-90 days: internal brief (all-hands), legal review of comms
- T-60 days: email to all affected; CS calls top N accounts
- T-30 days: in-product banner; reminder email
- T-0: new pricing live
- T+7: first health check; churn cohort isolated
- T+30: second review
- T+90: rollback-window closes

## Financial impact (model)
- **Assumptions:** <list>
- **ΔARR:** $<+X> over 12 months
- **Gross margin impact:** <+/-n%>
- **CAC payback (new target tier):** <n> months
- **Churn risk (migrated cohort):** <n%> expected, <N%> threshold for action

## Rollback criteria
- IF <metric> < <threshold> for <duration> THEN <action>.
- IF churn in migrated cohort > <n%> monthly THEN <action>.
- IF sales cycle at enterprise > <n> days for 3 consecutive deals THEN <action>.

## Stakeholder sign-off
- Finance: <name>
- Sales: <name>
- CS: <name>
- Legal: <name>
- Exec sponsor: <name>

## Open questions / known risks
- <risk>
- <risk>
```
