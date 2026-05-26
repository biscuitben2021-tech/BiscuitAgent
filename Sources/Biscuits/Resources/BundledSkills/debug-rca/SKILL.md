---
name: debug-rca
description: Root-cause a bug or incident systematically — reproduce, bisect, isolate, fix, and verify with a written RCA.
trust: curated
version: 1.0.0
categories: [debugging, incident, quality]
---

# debug-rca

## When to use
Invoke when the user reports a bug, a regression, a crash, or unexpected behaviour. Triggered by phrases: "this is broken", "it used to work", "flaky test", "sometimes fails", "can't reproduce", "why is X happening", "root cause", "postmortem".

## Procedure

1. **Reproduce deterministically** before touching any code. If you can't reproduce, you can't fix. Capture: exact command, inputs, expected output, actual output, environment (OS, version, time, date).
2. **Write the smallest failing test case**. This becomes the regression test later. If the bug is visual/UI, capture a screenshot + the DOM/view-hierarchy snapshot.
3. **Form a falsifiable hypothesis**. "I think X causes Y because Z." Not "maybe it's a race condition" — be specific enough to design a check.
4. **Bisect when the bug is a regression**. `git bisect` against the repro. 20 commits = 5 tests. This is cheaper than reading code.
5. **Isolate by halving**. If bisect doesn't apply (not a regression), halve the input, halve the code path, halve the config. Binary-search the fault.
6. **Read the stack frame, not the stack trace**. The top of the stack is where the symptom manifests; the bug is usually 3-7 frames down. Read every frame's local variables.
7. **Eliminate the obvious before the exotic**. In order: typo, null, off-by-one, type coercion, encoding, time-zone, caching, ordering, concurrency, external service. Concurrency is rare — check it last, not first.
8. **Check the data before the code**. 60% of "bug" reports are bad data, not bad logic. Look at the actual bytes on disk, the actual row in the DB, the actual HTTP response. Hex-dump when in doubt.
9. **Confirm the root cause by fixing-and-breaking**. Apply the fix — bug gone. Revert the fix — bug returns. If reverting doesn't reproduce, you found a coincidence, not the cause.
10. **Write the fix minimally**. One change. No "while I'm here" refactors. Refactor in a separate commit.
11. **Add a regression test that fails without the fix and passes with it**.
12. **Write the RCA**. 5-part template: summary, impact, timeline, root cause, fix + prevention.

## Pitfalls
- Fixing the symptom, not the cause. If you catch an exception and return a default, you've hidden the bug, not fixed it.
- "It works now" without understanding why. Intermittent fixes become intermittent bugs.
- Blaming the other team/library/OS/user. Blame nothing; describe the mechanism.
- Reading 500 lines of code when 5 lines of `print()` would reveal the state.
- Treating stack traces as immutable — editing a stack trace in your head to match your theory.
- Skipping the regression test because the fix "is obvious."
- Writing the RCA after the incident is forgotten — do it same-day.

## Verification
- Repro case now passes.
- Regression test added, verified to fail on pre-fix commit.
- No unrelated changes in the fix commit.
- RCA reviewed: root cause is a mechanism, not a person.
- If incident-grade: timeline has timestamps accurate to the minute, impact is quantified (users affected, duration, $ lost).

## RCA template
```
## Summary
1-2 sentences. What broke, how bad, is it fixed.

## Impact
- Users affected: <n>
- Duration: <hh:mm>
- Revenue impact: $<x>
- Data loss / corruption: <yes|no + details>

## Timeline (UTC)
- HH:MM — <event>
- HH:MM — <event>

## Root Cause
<3-5 sentences describing the mechanism. No blame.>

## Fix
<What we changed. Link to PR.>

## Prevention
- <action item> — <owner> — <date>
- <action item> — <owner> — <date>
```
