---
name: ab-test-design
description: Design A/B tests that actually answer the question — hypothesis, primary metric, guardrails, sample size, peeking policy, SRM check, readout criteria.
trust: curated
version: 1.0.0
categories: [experimentation, product, statistics]
---

# ab-test-design

## When to use
Invoke when the user says "A/B test X", "should we test Y", "experiment design", "what sample size for Z", "stat-sig", "our test isn't converging", "MDE", "power analysis", "sequential testing", "the test result looks weird". Works for web/app experiments, email campaigns, pricing tests, ML-model rollouts (holdout vs champion), and any randomized comparison.

## Procedure

1. **State the hypothesis in falsifiable form.** Not "we think redesigning the cart will help." Write: "Changing the cart's Continue button from grey to green will increase completed-checkout rate by ≥2 percentage points in the `en-US` segment over 14 days." Specific treatment, specific metric, specific effect size, specific population, specific window. Falsifiability test: can you name the result that would make you roll it back? If not, the hypothesis is prayer, not science.
2. **Pick ONE primary metric.** The fastest way to get a meaningless result is to measure 5 things and report the one that moved. Primary metric is decided PRE-TEST and written down. It should be: (a) close to the change (activation rate beats 30-day retention for a checkout tweak), (b) reasonably low-variance (continuous or high-frequency binary), (c) causally connected to the business outcome you actually care about.
3. **Pick 2-3 guardrail metrics that can KILL the test even if primary wins.** Common: bounce rate, page-load time, error rate, support-ticket volume, revenue per session (if primary is conversion). State the kill threshold up front: "Experiment is stopped if `page_load_p95` degrades by >100ms" is a contract; "we'll keep an eye on latency" is vibes.
4. **Compute the minimum detectable effect (MDE) and required sample size BEFORE launch.** Don't run the test "until stat-sig" — that's peeking by another name. Formulas:
   - Binary primary metric (conversion rate): `n per arm ≈ 16 · p(1-p) / MDE²` for 80% power, 5% alpha, two-sided. Refine with `power.prop.test` in R or `statsmodels.proportion_effectsize` + `NormalIndPower().solve_power()` in Python.
   - Continuous primary metric: `n per arm ≈ 16 · σ² / MDE²` for 80% power. σ² estimated from historical variance — DO NOT estimate from a tiny pilot, use ≥4 weeks of baseline.
   - Convert `n per arm` to calendar time via your eligible-user rate: `days = (n · num_arms) / (daily_eligible_users · allocation_rate)`. If the answer is >6 weeks, either pick a smaller MDE (more patience) or a more sensitive metric.
5. **Pre-register the analysis plan.** Primary metric, guardrails, MDE, sample size target, stop date, analysis method. Written down before the first user is exposed. The whole point is to constrain your future self from post-hoc rationalization. A ticket in the tracker is fine; the key is a timestamped artifact you can point to.
6. **Decide the peeking strategy explicitly.** Three options:
   - **Fixed-horizon + no peek:** run until the sample-size target is hit; only then read out. Simplest, most powerful per-user, requires discipline.
   - **Sequential test:** mSPRT or group-sequential Pocock/O'Brien-Fleming boundaries. Lets you stop early with corrected alpha. Non-trivial to get right — use a library (e.g., `statsforecast`, `sequential_test` in R), don't hand-roll the boundaries.
   - **Bayesian with credible intervals:** report posterior P(lift > 0) and P(lift > MDE); stop when the credible interval is narrow enough. Different contract than frequentist — communicate it as such.
   The ONE choice that's always wrong: "run until p < 0.05 and then stop." That inflates false-positive rate to ~30%+ with daily peeks over a 2-week test.
7. **Randomize at the right unit.** User-level randomization is default. Device-level is fine if you can't identify users pre-login. Session-level is wrong for anything that touches persistent state (accounts, carts, notifications) — a user in both variants contaminates both arms. Cluster-randomize (by account / team / school) when spillover is real; use cluster-robust standard errors on readout.
8. **Check sample ratio mismatch (SRM) before looking at the primary metric.** Expected 50/50 split should produce a chi-square p-value > 0.001 against the observed split. If SRM is violated, something is broken: a bucketing bug, a logging gap, selection bias, a filter applied only to one arm. An SRM-positive test is uninterpretable regardless of what the primary metric says. This is the single most-ignored check and the cause of most "the test result looks weird" tickets.
9. **Set guardrails on metric latency too.** A test readout done 1 hour after end-of-experiment can miss late-arriving revenue events, refunds, cancellations. For any test where the primary metric has a tail (conversion → refund → cancellation), wait at least one full tail-length before reading out. Pre-commit to this window; don't let leadership pressure you into a 24-hour readout.
10. **Multiple comparisons correction if >1 variant or >1 primary.** Three arms = three pairwise tests = inflated false-positive rate. Use Bonferroni (simple, conservative) or Benjamini-Hochberg (less conservative, controls FDR). Announce the correction in the pre-registration.
11. **Handle heterogeneous treatment effects AFTER the primary readout, not instead of it.** "It worked for mobile but not desktop" is a valid secondary finding, but only if the primary readout is already in — otherwise you're mining a null result for a positive one. Pre-declare which segments you'll cut if the primary result is (a) positive, (b) null, (c) negative.
12. **Write the readout doc with four sections: primary, guardrails, SRM, secondary.** Readers should be able to make a ship/kill call from the first two sections alone. Secondary findings go at the bottom, labeled "exploratory — requires a confirmatory test to act on."

## Pitfalls
- Peeking. Running a daily check and stopping when `p < 0.05` bumps true false-positive rate from the nominal 5% to 20-35% depending on test length. If you need early-stop, use sequential testing correctly; don't hand-wave.
- SRM ignored. The most common silent killer. A 50.3/49.7 split with a million samples is a real SRM violation and the test is broken.
- Pre/post comparison sold as an A/B test. "We launched the new feature and retention went up 3%" is not an experiment — it's a before/after comparison confounded by seasonality, other changes, selection bias, and Hawthorne effects. If there's no concurrent randomized control, it's not an A/B test.
- Under-powered test reported as "no effect." A null result with an MDE of 10% does not mean "no effect" — it means "if there's an effect ≤10% we couldn't see it." State the MDE when reporting a null.
- Novelty or primacy effects. Users respond to ANY change for the first 3-5 days. A test that wins in week 1 and flattens in week 2 is showing novelty, not a durable effect. Minimum test duration = 2 full weekly cycles + tail-length.
- Uncorrected multiple testing. Running 10 metrics and reporting the one that moved is indistinguishable from random noise. Either pre-register primary + guardrails and stick to them, or apply multiple-testing correction.
- Segment-level claims from a globally randomized test. If you didn't stratify on segment, segment-level results are exploratory and under-powered.
- Non-user-level randomization on state-carrying features. A user who sees the treatment on Monday and the control on Tuesday is not an independent observation.
- "We'll just run it longer." More data doesn't fix bias, only variance. An SRM-broken test with 10x more data is still uninterpretable.
- Running the test on an active marketing campaign day, major product launch, or known seasonality spike without pre-registering the interaction. Results contaminate in both directions.
- Trusting the output of your experimentation platform's dashboard without reading the methodology note. Many platforms default to daily peeking with uncorrected alpha; some use a Bayesian backend with implicit priors you need to know about.

## Verification
- Hypothesis is stated in falsifiable form with treatment, metric, effect size, population, window.
- Primary metric is exactly ONE, pre-registered.
- Guardrails are 2-3, each with a kill threshold.
- MDE and sample size computed; calendar-time estimate given.
- Peeking strategy is declared (fixed horizon / sequential / Bayesian).
- Randomization unit is explicit and matches the feature's state contract.
- SRM check is in the readout template.
- Multiple-comparisons correction is declared if applicable.
- Minimum duration covers ≥2 weekly cycles + metric tail-length.
- Readout has 4 sections: primary, guardrails, SRM, exploratory.

## Output format
```
# A/B Test Design: <Test name>

## Hypothesis
Changing <treatment> from <current> to <new> will <increase/decrease> <primary metric> by ≥<MDE> in the <population segment> over <window>.

## Primary Metric
- **Name:** <metric>
- **Definition:** <formula, including numerator / denominator / filters>
- **Baseline (last 4 weeks):** <value ± σ>
- **Direction of success:** higher / lower

## Guardrail Metrics (with kill thresholds)
- <Guardrail 1>: kill if degrades by ≥<X> over baseline
- <Guardrail 2>: ...

## Experiment Setup
- **Randomization unit:** <user / device / session / cluster>
- **Allocation:** <50/50 / 90/10 / ...>
- **Arms:** <control, treatment A, ...>
- **Eligible population filter:** <logged-in / en-US / mobile / ...>
- **Duration:** <N days — covers ≥2 weekly cycles + tail-length>
- **Start date:** <YYYY-MM-DD>
- **Stop date:** <YYYY-MM-DD>

## Power Analysis
- **Assumed baseline:** <p> (binary) or <σ²> (continuous)
- **MDE (minimum detectable effect):** <X> (absolute) or <Y%> (relative)
- **Alpha:** 0.05 (two-sided) [or corrected for multiple testing]
- **Power:** 0.80
- **Sample size per arm:** <N>
- **Total sample:** <N × arms>
- **Time to reach sample:** <days at <eligible_users/day>>

## Peeking Strategy
<Fixed horizon — read out at stop date only>
<OR Sequential — using <method> with boundaries at <specifics>>
<OR Bayesian — stop when posterior P(lift > 0) > <threshold> with ≥<N> samples per arm>

## Pre-Registration
- Filed at: <ticket / doc URL>
- Timestamp: <ISO 8601>
- Any deviation from this plan must be documented as an amendment BEFORE unblinding.

## Readout Plan

### 1. Sample Ratio Mismatch Check
Chi-square test against expected allocation. Pass criterion: p > 0.001.

### 2. Primary Metric
Point estimate, 95% CI, p-value. Ship criterion: <specific>. Kill criterion: <specific>.

### 3. Guardrail Metrics
Each against its kill threshold. Any guardrail violation blocks ship regardless of primary.

### 4. Exploratory / Segment Cuts
Labeled as exploratory. Any finding here requires a confirmatory test to act on.

## Risks / Dependencies
- <Risk 1 — e.g., concurrent feature launch that interacts>
- <Risk 2 — e.g., marketing campaign overlap>
- <Dependency — e.g., logging fix needed before launch>

## Stakeholders
- **Owner:** <name>
- **Data sign-off:** <name>
- **Eng sign-off:** <name>
- **Product sign-off:** <name>
```
