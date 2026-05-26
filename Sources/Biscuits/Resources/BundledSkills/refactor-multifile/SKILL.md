---
name: refactor-multifile
description: Refactor across multiple files safely — preserve behaviour, keep each step compileable, land in reviewable increments, verify with tests.
trust: curated
version: 1.0.0
categories: [code, refactoring, quality]
---

# refactor-multifile

## When to use
Invoke when the user asks to rename, extract, split, merge, restructure, or migrate code across ≥2 files. Triggered by phrases: "refactor", "rename across codebase", "split this module", "extract", "consolidate", "migrate from X to Y", "clean up this area".

## Procedure

1. **Confirm behaviour is covered by tests**. If the area being refactored has no tests, add characterisation tests FIRST (tests that pin the current behaviour, even if that behaviour is wrong). Refactoring without tests is gambling.
2. **Name the end state precisely**. "Extract payment logic into its own module" is vague. "Create `Payments/Charge.swift` exporting `ChargeService` with methods X, Y, Z; remove those methods from `Order.swift`" is a plan.
3. **Enumerate all call sites**. Grep for every reference. For each: direct call, reflection/dynamic dispatch, string-literal identifier (config, API path, log field), test fixture, doc comment, public-API consumer.
4. **Plan the commit sequence**. A refactor is 1 logical change, but a good PR is 5-15 small commits:
   - (a) add new code alongside old — no call sites change yet.
   - (b) migrate call site 1, tests pass.
   - (c) migrate call site 2, tests pass.
   - (...) one migration per commit when they touch different concerns.
   - (z) delete old code, tests pass.
   Each commit compiles and passes tests. Never "work in progress, will fix in next commit."
5. **Prefer parallel structure**. Introduce the new abstraction next to the old one; migrate callers; remove the old one. This keeps the tree green at every step and makes rollback trivial.
6. **Keep behaviour identical, line by line**. A refactor is defined by the test suite being unchanged. If a test changes, either it was wrong (fix separately) or the refactor silently changed behaviour (you have a bug).
7. **Separate formatting from refactoring**. Auto-format the target files in a pre-commit. Then refactor. A diff that's 50% formatting is unreviewable.
8. **Don't refactor while fixing bugs**. Two separate PRs. Reviewers and the `git blame` history both depend on this.
9. **Run the full test suite, the linter, and the typechecker between commits**. Not at the end. The earlier a mistake surfaces, the cheaper the fix.
10. **Search for stringly-typed references**. Config files, SQL queries, event names, log fields, feature-flag keys, serialised state on disk, URL paths. These break silently.
11. **Update docs in the same PR**. Stale docs after a refactor are worse than no docs.

## Pitfalls
- "Big-bang" PRs: rename 200 files in one commit. Unreviewable; bisection-hostile.
- Skipping characterisation tests because "the refactor is obvious." Half the time it isn't.
- Running tests only at the end. When something breaks, you've buried 10 commits of changes.
- Introducing new functionality "while I'm here." That's two PRs; you just hid scope creep.
- Using a fancy IDE rename on a language with reflection/dynamic lookup. Tools can't find every site.
- Forgetting to update CI matrix, Docker files, IaC references.
- Breaking public API without a version bump + migration note.
- Leaving dead code "in case we need it later." Dead code rots. Delete. Git remembers.
- Shipping a refactor without measuring — if the goal was "cleaner," how do you know you succeeded?

## Verification
- `git log --oneline` on the branch shows 5-15 small commits, each descriptive.
- `git diff <base>..HEAD -- test/` shows minimal test changes; public test signatures unchanged.
- Full test suite passes at every commit (bisect to verify).
- Grep for old symbol returns no hits (or only in `CHANGELOG`/migration notes).
- Benchmark (if perf-sensitive area): no regression.
- A reviewer who scrolls through 15 commits can understand each one in <2 minutes.

## Output format
1. **Plan document** — current state, end state, commit sequence.
2. **PR description** — same as plan, plus "how to review: review commits in order."
3. **Grep output** — proof that no references to the old symbol remain.
