---
name: ml-model-eval
description: Design and execute a rigorous ML model evaluation — task-appropriate metrics, slice analysis, baselines, significance tests, and a production-readiness verdict.
trust: curated
version: 1.0.0
categories: [ml, evaluation, data-science]
---

# ml-model-eval

## When to use
Invoke when the user asks "is this model good enough", "how should I evaluate X", "compare model A vs B", "set up an eval harness", "benchmark an LLM for my use case", "pick the right metric", "evaluate a recommender / classifier / ranker / LLM / embedding model". Also valid after model training — before a shipping decision.

## Procedure

1. **Pin down the task precisely.** Regression, binary classification, multi-class, multi-label, ranking, retrieval, generation, embedding? Each has different metrics. Getting the task wrong (e.g. using accuracy on an imbalanced classification) is the most common first-order mistake.
2. **Write down the business objective before the metric.** "Reduce false-positive fraud flags" is an objective. "Maximise AUC" is a metric. If the metric you pick does not measure the objective, you will optimise the wrong thing. Staff-level evaluators always connect metric → objective explicitly.
3. **Pick the primary metric.** ONE metric, with a threshold for ship. Secondary metrics are guards against regressions, not tie-breakers.
   - **Binary classification:** AUC-ROC if class prior doesn't matter much; AUC-PR if positives are rare (< 10%); F1 @ chosen threshold if both precision and recall matter; precision @ K if you care about the top K; recall @ fixed precision if you care about coverage at guaranteed quality.
   - **Multi-class:** macro-F1 for unbalanced, micro-F1 for balanced, top-K accuracy for ranked outputs.
   - **Regression:** RMSE for symmetric normal errors, MAE for L1, MAPE for relative errors, quantile loss for asymmetric cost.
   - **Ranking / retrieval:** nDCG @ K, MRR, MAP, Recall @ K, Hit Rate @ K. Pick K based on real surface — search page size, feed window.
   - **Generation / LLM:** task-specific — faithfulness + relevance for RAG, exact-match + F1 for extractive QA, pass@K for code, BLEU / METEOR / ROUGE only as proxies; supplement with LLM-as-judge with human-calibration + human spot checks.
   - **Embedding:** downstream task metric (never embedding quality in isolation); retrieval MRR + MTEB if general-purpose.
4. **Establish baselines FIRST.** Never ship a model without knowing: (a) random baseline (what you'd get by chance), (b) majority-class baseline (predict the most common class), (c) heuristic baseline (simple rules), (d) prior production model (if replacing). If your fancy model beats random by 2% but the majority-class baseline beats it, you shipped noise.
5. **Split strategy — get this right.**
   - **Random split:** only if data is IID.
   - **Temporal split:** ALWAYS for anything with time dependence — holdout is the future of train. Random splits on time-series leak.
   - **Group split:** when rows are clustered (same user, same session, same entity) — split by group, not row.
   - **Stratified split:** preserves class proportions when classes are imbalanced.
   - Validation set tunes hyperparameters; test set is touched ONCE at the end.
6. **Size the test set for statistical power.** Rule of thumb: 95% CI width ≈ 1.96 × sqrt(p(1-p)/n). For p = 0.10, n = 1000 → CI width ≈ ±1.9%. If your target improvement is 1%, you need n ≥ 10,000 to see it. Many "inconclusive" ML eval results are power failures.
7. **Slice analysis is mandatory.** Global metric hides subgroup failure. For every model, report metric sliced by:
   - Top-10 most-common segments (e.g. by user country, product category, device, time-of-day).
   - Rare-class segments (e.g. minority class in classification).
   - User cohorts (new user vs power user, free vs paid).
   - Input-feature-stratified segments (e.g. short text vs long text, low-confidence vs high-confidence).
   A model with AUC 0.90 globally and AUC 0.55 on users-in-Brazil has a shipping problem.
8. **Calibration matters for binary/multi-class.** Is predicted P(positive) = empirical positive rate? Check with a reliability diagram or ECE (expected calibration error). Models can be discriminative (good AUC) but mis-calibrated (bad log-loss). Post-hoc calibration (Platt scaling, isotonic regression) is cheap and always worth trying.
9. **Error analysis — read 100 errors.** The metric tells you IF; the errors tell you WHY. Stratify errors: false positives vs false negatives, easy vs hard cases, systematic vs random. Write down the 5 most common error modes. This is where you earn the right to ship.
10. **Significance testing.** Comparing model A vs B: paired bootstrap resampling on the test set (N=1000 resamples, report 95% CI on the metric difference), paired permutation test if skewed. If the CI for (A-B) includes 0, the difference is not real. "Model A beat Model B by 0.3%" without a CI is a rookie signal.
11. **Robustness checks.**
   - **Adversarial slices:** hand-crafted hard cases, known-failure patterns.
   - **Distribution shift:** a holdout from a different time window or source.
   - **Perturbation:** add noise, paraphrase, drop features — does the model degrade gracefully?
   - **Adversarial inputs** (for LLMs): prompt-injection tests, jailbreak attempts, toxicity probes.
12. **Fairness / subgroup harm.** Disparate error rates across protected attributes (race, gender, age — where legal and ethical) are a shipping blocker in regulated domains. Report equalised-odds and demographic-parity gaps if applicable.
13. **Latency, memory, cost.** Accuracy without cost is an incomplete evaluation. Record: p50 / p99 inference latency on production hardware, model size / memory footprint, cost per inference (especially LLMs). A model that's 0.5% more accurate but 10× slower rarely ships.
14. **Shipping verdict — be opinionated.** "Ship" / "Ship behind a flag with monitoring" / "Don't ship, here's why" / "Need more data". The verdict is YOUR call based on the evidence. Weak evaluators produce a report; strong ones produce a decision.

## Pitfalls
- **Tuning on the test set.** Even one peek contaminates. Use validation for all tuning, test exactly once.
- **Using accuracy on imbalanced data.** A 99%-majority-class model "achieves 99% accuracy" by predicting the majority class. This is a metric-choice failure, not a model success.
- **Reporting one number.** CI, slice analysis, baseline comparison, and error analysis — all four or the evaluation is incomplete.
- **Ignoring data leakage.** Feature computed with future information, target encoded in an ID, duplicates across splits, label bleed through time. Audit every feature for temporal and entity leakage.
- **Using BLEU / ROUGE for tasks they don't measure.** BLEU measures n-gram overlap, not correctness. A factually-wrong translation with perfect n-gram overlap scores high; a correct paraphrase scores low.
- **LLM-as-judge without human calibration.** LLMs are biased judges — they prefer longer answers, their own outputs, and verbose politeness. Calibrate against human labels on a subset before trusting at scale.
- **Evaluating embedding models in isolation.** Embedding quality only matters through downstream retrieval/ranking/clustering performance. MTEB is a helpful proxy but the real test is your application.
- **Forgetting the production pipeline.** Preprocessing bugs, version mismatches between train and serve, feature drift — evaluate the DEPLOYED pipeline end-to-end, not just the model weights.
- **Missing the cold-start slice.** New users, new items, new categories often perform worst. Size-aware eval catches this.
- **Comparing against no baseline.** "Our model achieves F1 0.82" tells me nothing without "random = 0.12, majority = 0.55, heuristic = 0.71, last-quarter model = 0.79."

## Verification
- Primary metric named with ship threshold.
- At least 3 baselines (random, majority, prior model or heuristic) computed and compared.
- Test set size justified with a power calculation.
- Slice analysis covers ≥ 10 segments including rare-class subgroups.
- 95% CI reported on every headline metric.
- Statistical significance test between model A and B (or model and baseline).
- Calibration checked with reliability diagram or ECE.
- 100 errors read; 5 error modes documented.
- Latency + memory + cost per inference measured on production hardware.
- Shipping verdict is explicit and justified.

## Output format
```
# Model Evaluation: <Model name / version>
_Task: <regression / classification / ranking / generation>_
_Shipping candidate: <yes/no>_

## Objective
<business outcome this model is trying to improve>

## Primary Metric
- Metric: <name> @ <threshold>
- Ship threshold: <value> (why: <reason>)

## Baselines
| Baseline | Metric | Notes |
|---|---|---|
| Random | 0.12 | — |
| Majority class | 0.55 | Always predict positive |
| Heuristic | 0.71 | Rule-based |
| Previous model (v1.2) | 0.79 | Production baseline |
| **This model (v1.3)** | **0.82** | +0.03 [95% CI +0.01, +0.05] |

## Split Strategy
- Train / Val / Test: <sizes>
- Split method: <temporal / group / stratified>
- Leakage audit: <passed — each feature verified for temporal/entity leakage>

## Statistical Significance
- Paired bootstrap (N=1000): ΔF1 = +0.03, 95% CI [+0.01, +0.05] → **significant**

## Slice Analysis
| Slice | n | Metric | vs global |
|---|---|---|---|
| Global | 50,000 | 0.82 | — |
| en-US | 35,000 | 0.84 | +0.02 |
| pt-BR | 3,000 | 0.61 | **-0.21** ⚠️ |
| New users (< 7 days) | 4,500 | 0.68 | -0.14 |
| Power users | 8,000 | 0.91 | +0.09 |

## Calibration
- ECE: 0.034
- Reliability diagram: <attached / link>

## Error Analysis (100 errors read)
1. Short input text (< 10 chars) — 32% of errors, model over-predicts positive
2. Non-English content mis-detected — 21%
3. Sarcasm / negation flip — 18%
4. Novel named entities — 14%
5. Everything else — 15%

## Robustness
- Adversarial slice (hand-crafted): 0.64 (vs 0.82 baseline)
- Distribution shift (next-month holdout): 0.79 (−0.03 acceptable)
- Perturbation (typos): 0.78 (−0.04 acceptable)

## Latency / Cost
- Inference p50 / p99: 12ms / 38ms on <hardware>
- Model size: 340 MB
- Cost per 1M predictions: $1.80

## Verdict
**Ship behind a flag for en-US; do NOT ship for pt-BR until subgroup gap closes.**

Rationale:
- Global improvement is statistically significant (+0.03).
- pt-BR regression is 0.21 — unacceptable for production.
- Short-text error mode requires feature engineering, not model swap.
- Latency and cost are within budget.

## Follow-ups
1. Collect more pt-BR training data — target 10K labelled examples.
2. Build short-input-aware branch.
3. Re-evaluate in 30 days with production shadow-traffic data.
```
