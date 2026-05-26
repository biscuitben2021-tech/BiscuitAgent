---
name: churn-analysis
description: Decompose churn into its structural drivers and produce a prioritized action plan, not a dashboard.
trust: curated
version: 1.0.0
categories: [growth, analytics, retention]
---

# churn-analysis

## When to use
Invoked when the user asks to analyze churn, understand retention, diagnose a "customers are leaving" problem, or build a churn model. Triggered by phrases: "why are users churning", "analyze churn", "retention curve", "logo churn", "revenue churn", "churn prediction".

## Procedure

1. **Define the churn metric precisely.** Gross vs net. Logo vs revenue vs DAU. Voluntary vs involuntary. Monthly vs quarterly. If the business is B2B, default to net revenue churn (NRR) as the KPI. If consumer, default to week-N retention curve. State the definition in one sentence before any numbers.
2. **Distinguish involuntary from voluntary.** Failed card payments, expired trials, admin-removed seats are not "hating the product" churn. Compute involuntary share — often 20-40% of total. Actions on these are billing-ops, not product.
3. **Cohort the retention curve.** Plot retention by signup month (or signup cohort). Look for (a) the curve shape — does it flatten? at what %? (b) cohort trend — are newer cohorts retaining worse than older ones? If yes, the company is deteriorating and the recent acquisition mix is poisoned.
4. **Segment by every dimension you have.** Plan tier, company size, industry, acquisition channel, activation path, first-week behavior. Every segment has its own curve. Your total retention is a weighted average of these — the mix can hide a crisis in one segment.
5. **Find the activation metric.** The behavior in the first 7-14 days that predicts month-3 retention. Not "logged in" — a specific product action (posted 3 messages, invited a teammate, completed the first import). Activated cohorts retain 3-5× better than unactivated. If you don't know your activation metric, stop and find it first.
6. **Compute churn reasons from the field.** (a) Exit surveys — single question at cancel, 3-5 choices + free text. (b) CS notes tagged by reason. (c) Reverse-funnel interview 10 churned power users per quarter. Reasons cluster into: no-value, wrong-customer, competitor, price, feature-gap, broke. Each drives a different fix.
7. **Time-to-churn distribution.** When do churners leave — day 7, day 30, month 3, end of annual contract? The distribution tells you which part of the lifecycle is broken.
8. **Look at revenue expansion, not just contraction.** NRR > 100% lets you absorb moderate gross churn. If expansion is weak AND churn is high, the revenue model is structurally broken. Diagnose expansion and retention together.
9. **Rank churn drivers by attributable revenue × fixability.** A 5% driver you can fix beats a 30% driver you can't. Churn from "wrong customer" is fixed by tightening acquisition — not by retention work.
10. **Ship a dashboard only after the analysis.** Dashboards encode the metrics the analysis surfaced. Building the dashboard first is a classic trap — you measure what's easy to count, not what matters.
11. **One quarterly retention review per segment.** Not the whole org — the segment owner. Accountability lives at the segment level.

## Pitfalls
- **Average churn hides catastrophic segments.** Overall churn looks healthy; one segment bleeds. Always segment.
- **Survivorship bias in cohort charts.** Comparing last month's new cohort to a 12-month-old cohort on "month-3 retention" — the 12-month cohort filtered through 9 more months of mix change. Normalize.
- **Using customer count when revenue tells the story.** Losing 100 free users is noise; losing 1 enterprise customer is a quarter. Weight by revenue.
- **Exit surveys with lying options.** "Found a better alternative" is an easy click that hides the real reason. Design surveys to force specificity.
- **Blaming the feature.** The churning customer tells you what they noticed — not why they churned. The actual reason is usually upstream (wrong fit, poor activation).
- **Running churn modeling before churn analysis.** ML gives you "who will churn"; it doesn't tell you why. Do the qualitative work first.

## Verification
- The churn metric is defined in one sentence (gross/net, logo/revenue, cohort, time window).
- Involuntary vs voluntary split is computed.
- Retention curve is plotted by cohort, showing trend.
- ≥3 dimensions of segmentation are analyzed.
- Activation metric is named + measured.
- Churn reasons are collected from field (survey + CS + interviews).
- Drivers ranked by attributable revenue × fixability.
- Action plan has 3-5 initiatives with owners and target metric deltas.

## Output format
Report with: Executive summary (5 bullets), Churn metric definition, Cohort curves, Segment deep-dives, Activation analysis, Reason taxonomy, Driver rank table (driver / attributable $ / fixability score / proposed action / owner), 90-day action plan. Dashboard links (if any) live in appendix.
