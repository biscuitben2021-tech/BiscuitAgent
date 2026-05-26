---
name: perf-profile
description: Diagnose and fix performance regressions by profiling first, optimising the hot path, and proving the win with before/after numbers.
trust: curated
version: 1.0.0
categories: [performance, quality, debugging]
---

# perf-profile

## When to use
Invoke when the user says something is slow, uses too much memory/CPU, or a benchmark regressed. Triggered by phrases: "why is this slow", "performance", "benchmark", "profile", "optimise", "latency", "memory leak", "CPU pegged", "p99".

## Procedure

1. **Measure before optimising**. Write down: current latency (p50, p95, p99), throughput, memory usage, CPU %. If you don't have numbers, you will optimise the wrong thing.
2. **Reproduce deterministically**. A benchmark that varies by 20% between runs can't detect a 10% improvement. Pin versions, pin dataset, pin machine. Run 10+ iterations, report median and spread.
3. **Profile, don't guess**. Use a real profiler: Instruments (macOS), `perf` (Linux), `py-spy` (Python), Chrome DevTools (web), `async-profiler` (JVM), `pprof` (Go). Reading code and guessing wastes days.
4. **Identify the hot path**. Sort the flamegraph by self-time. The top 3 functions own the budget. Everything else is noise.
5. **Classify the cost**:
   - **CPU-bound** — hot loop, expensive computation, bad algorithm (N² where N grows).
   - **Memory-bound** — allocation storms, GC pressure, false sharing, cache-miss churn.
   - **I/O-bound** — disk, network, DB, lock contention — CPU is idle but the caller waits.
   - **Startup/amortised** — cold caches, JIT warmup. Different profile than steady-state.
6. **Optimise the hot path in this order**:
   1. Don't do the work — cache, memoise, lazy-init, early-return on equal inputs.
   2. Do less work — better algorithm, smaller input, skip unreachable branches.
   3. Do it in a better place — batch, parallelise, move to async, offload to background.
   4. Do it with fewer allocations — pool, reuse buffers, avoid intermediate collections.
   5. Last resort: rewrite the inner loop in a faster language.
7. **Verify with the same benchmark you started with**. Before/after numbers. No "feels faster."
8. **Check for regressions elsewhere**. Micro-optimisations often trade one axis for another — a faster path that uses 3× memory may be a net loss.
9. **Write down the finding** so the next person doesn't re-optimise the same thing. Comment the hot function with a short explanation of why the non-obvious shape.

## Pitfalls
- Optimising without profiling. The human intuition for where time goes is systematically wrong.
- Benchmarking in debug mode. Use release/production builds.
- Using wall-clock on shared machines. System load ruins reproducibility.
- Single iteration. JIT / caches / cold starts dominate early runs. Discard warmups.
- Measuring the wrong thing. Latency and throughput are different — you can improve one while ruining the other.
- "Premature optimisation" taken as an excuse to never profile. Knuth's quote has a second clause: "Yet we should not pass up our opportunities in that critical 3%."
- Parallelising an algorithm before checking if the serial version has an obvious bug (N²).
- Memoising without bounding the cache — becomes a memory leak.
- Ignoring p99 because p50 looks fine. Tail latency kills user experience.

## Verification
- Before: p50=X ms, p95=Y ms, p99=Z ms, mem=M MB.
- After: p50=X' ms, p95=Y' ms, p99=Z' ms, mem=M' MB.
- Improvement is greater than benchmark noise floor (usually >5%).
- Regression tests added for the benchmarked path.
- CI runs the benchmark and fails on regressions >10%.

## Output format
```
# Perf investigation: <subject>

## Baseline
- p50 / p95 / p99 / mem / CPU

## Profile finding
- Top function by self-time: `foo()` — 42%
- Second: `bar()` — 18%
- (flamegraph attached)

## Hypothesis & fix
<what the hot function is doing and why it is hot>
<the change applied>

## Result
- p50 / p95 / p99 / mem / CPU — net Δ

## Regression guard
- Benchmark added at <path>, CI threshold <x>%.
```
