---
name: cohort-analysis
description: Build cohort analyses that reveal product truth rather than averaged-out noise, with actionable takeaways per cohort.
trust: curated
version: 1.0.0
categories: [analytics, growth, retention]
---

# cohort-analysis

## When to use
Invoked when the user asks to build retention, revenue, or behavioral cohort charts; diagnose whether a recent change worked; or answer "are newer users different?". Triggered by phrases: "cohort analysis", "retention curve", "revenue cohort", "cohort chart", "are newer cohorts", "did X change behavior".

## Procedure

1. **Choose the cohort key deliberately.** Signup month is the default but not always right. Options: signup month, first-purchase month, channel, campaign, first-feature-used, plan tier. The cohort key should correspond to a causal hypothesis ("users who signed up via channel X behave differently"), not convenience.
2. **Choose the metric + interval.** Retention% (users active in the period) vs Revenue-per-cohort vs Count-of-action. Intervals align with the decision: day-1 / day-7 / day-30 for consumer; month-N for SaaS; week-N for mid-frequency products. Match the interval to the natural rhythm of use.
3. **Choose the cohort window.** Too wide (annual) hides changes; too narrow (daily) is noisy. Monthly is the default for most B2B; weekly for consumer with frequent use. Don't cherry-pick.
4. **Table before chart.** Produce the cohort table first — rows = cohort, columns = periods-since-signup, cells = metric. Read top-to-bottom (cohort-over-cohort trend) and left-to-right (decay within a cohort). Most insights live in these two directions.
5. **Absolute vs indexed.** Show absolute retention % for the first read. For cross-cohort comparison, index each cohort to its own period-0 (100%). Absolute hides decay shape; indexed hides cohort-size differences. Show both if stakeholders will ask.
6. **Look for the flatten-out point.** A healthy retention curve flattens (drops to a stable floor). If yours never flattens, the product isn't sticking for anyone — it's a slow-burn churn, not a loyal core. If it flattens high, you have a product; if low, you have a fad.
7. **Compare cohorts head-to-head.** Pick two cohorts (before-change, after-change). Overlay their curves. A shift UP in the curve is the change working; a crossover is the change working only later.
8. **Weight by business impact.** A cohort's importance is its size × revenue × retention. Don't over-index on a small cohort with high retention — it's not where the business is.
9. **Handle survivor bias.** A cohort's month-12 retention is computed from users who have been around 12 months. Recent months truncate. Censor incomplete cells in the chart (don't draw a line) or use a "months since signup" view.
10. **Look for cohort-crossover storytelling moments.** A chart where the newest cohort outperforms an older one at the same tenure is the single most valuable signal in product analytics — it means recent work is compounding. Always check.
11. **Stop at the takeaway.** Every cohort analysis produces ≥3 insights. Write them. The chart is the evidence; the takeaway is the output.

## Pitfalls
- **Survivor bias in recent cohorts.** The newest cohort only has period-0 data. Don't draw conclusions from partial cells.
- **Conflating cohort of signup with cohort of first purchase.** Users can activate months later. For SaaS, first-value cohort often tells a truer story than signup cohort.
- **Averaging cohorts.** Once you collapse to an average retention %, you've lost the story. Keep cohorts separate.
- **Unclear period definition.** "Month 1" can mean "users active in month after signup" or "users active 30-60 days after signup". Define.
- **Missing the mix shift.** Total retention is dropping but each cohort's retention is stable — acquisition mix shifted toward a lower-retaining segment. The fix is upstream.
- **Chart-golf.** Building a beautiful chart that nobody can read. Favor readable tables over pretty heatmaps.

## Verification
- Cohort key is named and corresponds to a hypothesis.
- Metric, interval, and window are stated before any chart.
- Table shows cohort-over-cohort trend (top-bottom) and decay (left-right).
- Absolute AND indexed views are produced.
- Survivor-biased cells are excluded or marked.
- ≥3 takeaways are written with evidence.
- Cohort-crossover check has been performed.

## Output format
Report with: hypothesis + cohort definition, cohort table (absolute), cohort table (indexed to period-0), retention curves overlay, cohort-crossover callout, ≥3 takeaways, recommended actions. If the audience is executive, lead with the 3 takeaways + one curve; put tables in appendix.
