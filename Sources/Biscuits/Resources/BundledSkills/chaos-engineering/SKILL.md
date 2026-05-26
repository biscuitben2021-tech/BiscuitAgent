---
name: chaos-engineering
description: Design and run chaos experiments that verify resilience claims before production verifies them for you.
trust: curated
version: 1.0.0
categories: [sre, reliability, testing]
---

# chaos-engineering

## When to use
Invoked when the user asks to plan fault injection, GameDay, resilience testing, or chaos experiments. Triggered by phrases: "chaos engineering", "fault injection", "GameDay", "resilience testing", "break things on purpose", "kill a pod", "network partition test".

## Procedure

1. **Hypothesis before injection.** Every experiment starts with a written hypothesis: "When [failure] occurs in [component], the system will [expected behavior] because of [mitigation mechanism]." Without a hypothesis, you're not running an experiment — you're breaking production for fun.
2. **Measure the steady state first.** Capture the SLI / SLO of the system under normal load for ≥1h before injection. Latency p50/p99, error rate, throughput, saturation. Failure is measured against this baseline; without it, you can't say whether anything changed.
3. **Smallest blast radius that tests the hypothesis.** Start with one instance in one region in staging. Expand only after a clean run. The Netflix Chaos Monkey default of "kill anything in prod" is what the discipline looks like after 5 years of investment — not where you start.
4. **Abort criteria, written in advance.** The metric thresholds at which the experiment auto-stops (customer-visible error rate > X%, p99 latency > Y, synthetic-check pass rate < Z). Chaos without abort criteria is just an incident.
5. **Five failure-mode categories to cover.** (a) Infrastructure — instance kill, AZ isolation, disk full. (b) Network — latency, packet loss, partition, DNS fail. (c) Dependency — downstream slow, downstream 5xx, downstream empty-response. (d) Load — traffic spike, thundering herd, hot key. (e) Resource — CPU burn, memory leak, fd exhaustion. Build one experiment from each category before mixing.
6. **Start in staging, graduate to prod.** Staging reveals known-unknowns. Production reveals unknown-unknowns. You only earn production experiments after staging experiments run clean for N iterations.
7. **Business-hours, human-present initially.** First production experiments run during peak staffed hours with the on-call engineer watching. Don't automate into overnight chaos until the team has successfully handled ≥10 manual experiments.
8. **Observation plan, not just injection.** For each experiment, name the dashboards to watch, the logs to tail, the alerts that SHOULD fire (and those that shouldn't fire — noisy alerts are bugs). If an expected alert doesn't fire, that's a finding.
9. **Document the mitigation mechanism.** Retries with backoff? Circuit breaker? Graceful degradation? Load shedding? Name the mechanism in the hypothesis. If you can't name it, the resilience you're claiming to test may not exist.
10. **Result classification.** Hypothesis confirmed / refuted / partial / inconclusive. Never "passed" or "failed" — the experiment yields information, not grades. A refuted hypothesis is high-value information.
11. **Action items from every experiment.** No experiment ends without ≥1 concrete action — fix a timeout, tune an alert, add a runbook entry, write a defensive test. Chaos without followup is theater.
12. **GameDay = coordinated multi-experiment drill.** Multi-team, half-day, scripted scenarios (loss of a region, payment provider down, database failover). Annual at minimum; quarterly if you operate at scale. Rehearse the incident response as much as the technical recovery.

## Pitfalls
- **Injection without hypothesis.** "Let's see what happens if we kill prod" is not an experiment. State what you expect before you inject.
- **No abort criteria.** Expanding blast radius while customer errors climb. Pre-commit to the stop line.
- **Staging-forever.** Teams that run chaos in staging for years and never graduate. Staging never reveals prod-scale failures — you have to earn the production experiment.
- **Too many experiments at once.** One injection at a time. Multi-failure experiments come only after you understand each failure independently.
- **No post-experiment debrief.** The value is in the learning. A 30-minute debrief per experiment is mandatory.
- **Experiments without dashboards.** Injecting failure and watching the stdout of kubectl is not observation.

## Verification
- Written hypothesis exists: "When X, the system will Y because of Z."
- Steady-state baseline captured ≥1h pre-injection.
- Blast radius is minimal and documented.
- Abort criteria are numeric and written before the experiment.
- Experiment covers one of the 5 failure-mode categories.
- Observation plan names dashboards + expected alerts.
- Result classified: confirmed / refuted / partial / inconclusive.
- ≥1 action item with owner.

## Output format
Per-experiment runbook: Hypothesis, Steady State, Blast Radius, Injection Method, Abort Criteria, Observation Plan, Expected Mitigation, Result + Classification, Action Items. Aggregate into a quarterly Chaos Engineering Report with experiment log, findings, and mitigation improvement trend.
