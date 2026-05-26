---
name: tdd-flow
description: Drive implementation test-first — red, green, refactor — keeping each cycle under 5 minutes and each test focused on one behaviour.
trust: curated
version: 1.0.0
categories: [testing, workflow, quality]
---

# tdd-flow

## When to use
Invoke when the user asks to build a feature, fix a bug, or implement a unit of logic where correctness matters and automated tests will exist. Triggered by phrases: "implement", "build", "write this function", "TDD", "test first", "add tests", "fix bug" (when a regression test is warranted).

Don't use for: one-off scripts, throwaway spikes, pure UI positioning/visual work, pure config edits.

## Procedure

1. **Write ONE failing test** that describes the next smallest behaviour. Not the next feature — the next behaviour. A behaviour is a single observable outcome: "adding a negative quantity to cart raises `ValidationError`."
2. **Run it. Confirm it fails for the right reason.** A test that fails because of a typo is not a red test. A test that fails because the assertion is unreachable (missing import, syntax error) is not a red test. It must fail with an assertion mismatch.
3. **Write the simplest code that makes it pass.** Not the "right" code. The simplest. Hardcode if you must. If the test only checks `add(2,3) == 5`, `return 5` is a legitimate implementation in this step.
4. **Run all tests. Confirm green.** Not just the new one — all. If anything else failed, you broke something, roll back.
5. **Refactor while green.** Rename for clarity, extract duplication, simplify. Run tests after every refactor step — tests must stay green throughout. If a refactor turns red, revert and try smaller.
6. **Repeat.** Next smallest behaviour. New test. Red. Green. Refactor.
7. **Commit at green, not between.** Each commit is a fully passing test suite. Never "WIP, tests failing."
8. **When you find a bug**: reproduce with a new failing test (red), fix (green), refactor (optional). The test proves the bug existed and prevents regression.
9. **Keep cycles short**. If a red→green cycle takes more than 5-10 minutes, the test is too big — break it into smaller behaviours.
10. **Stop when the next test you'd write is boring**. If you can't think of a meaningful new behaviour, the feature is done. Don't write tests for coverage's sake.

## Test design rules
- **One behaviour per test**. If the test name has "and" in it, split it.
- **Name tests like sentences**. `test_negative_quantity_raises_validation_error`, not `test_cart_1`.
- **Arrange, Act, Assert — in that order, visible in the test body.**
- **Test the behaviour, not the implementation**. "User can check out" — not "`CartService.calcTotal` is called once."
- **Prefer integration tests at the module boundary over unit tests deep inside**. A refactor shouldn't require rewriting 30 tests.
- **Avoid mocks of code you own**. Mock the boundary (DB, network, clock). Don't mock your own pure functions — test them directly.
- **No random inputs without seeds**. Flakes kill trust. Seed random generators.
- **Time is a dependency**. Inject a clock; never `datetime.now()` inside logic under test.

## Pitfalls
- Writing the implementation first and then the test. The test that fits a solution tests the solution, not the behaviour.
- Testing private methods directly. Test through the public surface.
- Mocking the thing you're testing. You're now testing the mock.
- Assertion-per-field over many fields in one test. One behaviour = one concept verified.
- Snapshot tests as a primary strategy. They pass for the wrong reason (stale accepted snapshot).
- Testing that a framework works. Trust the framework; test your code.
- Skipping refactor step because tests are green. Future you will pay compound interest.
- Writing too many tests for simple functions. Two edge cases + one happy path is usually enough.
- Ignoring test run time. Slow tests don't get run, which means they don't prevent bugs. Keep unit tests under 10 ms each.

## Verification
- Every commit in the branch has a green test suite (run `git bisect` to confirm).
- New test fails on the pre-fix commit, passes after.
- Coverage on changed lines is ≥80% (coverage isn't the goal, but under 80% usually means a missing case).
- No test skipped/xfailed without a linked issue.
- Test suite runs in the same order or randomised — no hidden ordering dependencies.

## Output format
Deliver: (1) the production code, (2) the tests, (3) commit log showing red→green→refactor rhythm. When reviewing, cite the test→code linkage: "test `a` covers behaviour `b` in `c:L`."
