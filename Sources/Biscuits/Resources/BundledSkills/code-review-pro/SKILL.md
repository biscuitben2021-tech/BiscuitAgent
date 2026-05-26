---
name: code-review-pro
description: Review a code change for correctness, safety, clarity, and maintainability — producing a prioritised, blocker-first report.
trust: curated
version: 1.0.0
categories: [code, review, quality]
---

# code-review-pro

## When to use
Invoke when the user asks to review a PR, a diff, or a file. Triggered by phrases: "review this code", "PR review", "what's wrong with this", "code review", "check my changes", "before I merge". Also invoke proactively after the agent writes a non-trivial block of code before handing back to the user.

## Procedure

1. **Get the diff, not the file**. Ask for (or compute) the unified diff vs. the base branch. Reviewing full files wastes tokens on unchanged code and drowns real issues.
2. **Understand the intent**. Read the PR description / commit message / user's request. A review without intent is just opinion. If intent is unclear, ask once — then proceed.
3. **Categorise every finding into one of 4 tiers**:
   - **🔴 Blocker** — correctness bug, security flaw, data loss risk, crash, regression. Merging is unsafe.
   - **🟠 Major** — significant but not merge-blocking: performance cliff, missing test for risky path, violation of project convention documented in the project guardrails.
   - **🟡 Minor** — clarity, naming, small refactor opportunity. Author may defer.
   - **🟢 Nit** — style only. Author may ignore.
4. **Scan in this order, do not mix layers**:
   1. Security: injection, authz, secrets, SSRF, timing oracles, deserialisation, path traversal.
   2. Correctness: off-by-one, null/None handling, race conditions, error swallowing, floating-point comparisons, time-zone assumptions, UTF-8 vs bytes.
   3. Contract: does the change match what the PR says it does? Any scope creep?
   4. Tests: does the risky path have a test? Is the test testing the behaviour or the implementation?
   5. Maintainability: naming, cohesion, dead code, comments describing the what instead of the why.
   6. Style: formatter/linter output.
5. **Reference file:line** for every finding. `path/to/file.swift:147 — ...`
6. **Suggest the fix, not just the problem**. For every Blocker/Major, include a concrete patch sketch or a sentence describing the minimal safe fix.
7. **Verify the claim**. Before flagging, re-read the surrounding code to confirm. Reviewers who cry wolf get ignored.

## Pitfalls
- Flagging unchanged code — anchor every finding to a line in the diff.
- Stacking 40 nits above 1 blocker — surface the blocker first; batch nits.
- Demanding tests for pure refactors that touch no behaviour.
- "This could be more elegant" with no concrete alternative — remove it.
- Reviewing without running the test suite in your head — at least mentally walk the golden path.
- Assuming the author is stupid. Assume they had context you don't; ask, don't accuse.

## Verification
- Every finding has severity, file:line, and suggested fix.
- Report opens with a 2-sentence summary + merge recommendation (merge / request-changes / block).
- Blockers listed first, then Major, then Minor, then Nit.
- No duplicate findings.
- No opinions masquerading as rules.

## Output format
```
## Summary
<2 sentences + merge recommendation>

## 🔴 Blockers
1. `path:line` — <issue>. Fix: <minimal patch sketch>.

## 🟠 Major
...

## 🟡 Minor
...

## 🟢 Nit
...
```
