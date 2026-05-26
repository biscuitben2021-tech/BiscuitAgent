---
name: dependency-upgrade
description: Upgrade a major dependency safely — read the migration guide, bisect the change, run the tests that matter, gradual rollout with hot rollback.
trust: curated
version: 1.0.0
categories: [engineering, maintenance, release]
---

# dependency-upgrade

## When to use
Invoke when the user says "upgrade <dep> to <version>", "our <framework> is EOL", "CVE in <package>", "bump <library>", "migrate React from X to Y", "Node upgrade", "Java upgrade", "Python version", "drop support for <old version>". Works for libraries, frameworks, language runtimes, build tools, and infrastructure (PostgreSQL, Redis, Kafka) upgrades — anywhere a version bump lands code on a new API surface.

## Procedure

1. **Pin the current state BEFORE starting.** Tag the repo (`git tag pre-upgrade/<dep>-<from>-<to>`), snapshot the current lockfile into the branch name or PR description, and if you have production environments, screenshot / record the current observability dashboards. The "we'll just revert" plan always fails if you don't know exactly what you were reverting TO.
2. **Read the migration guide cover-to-cover before writing a single line.** Most teams skim. The bug you'll spend 4 hours debugging on Thursday is usually in the "Breaking changes" section you skipped. Print it, read it with a pen, circle every item that references a file/pattern in your codebase. The 30 minutes of reading saves the 4 hours of debugging every time.
3. **Do a throwaway upgrade on a branch to measure the blast radius.** Before committing to the real migration, run `npm install <dep>@<new>` (or equivalent), try to build, try to run tests. DO NOT fix anything yet. Count the failures. Read the error messages. Now you know the work: "47 test failures across 8 files, mostly in the data layer." That number informs everything else — PR size, rollout strategy, freeze window needed.
4. **Classify the changes into two buckets: codemod-able and human-judgement.** Many major upgrades ship with migration codemods (`jscodeshift` for React, `black` for Python, `gofmt`-style for Go modules). Run the codemod in a SEPARATE commit from the manual changes. Code review of a codemod commit is "did the codemod run correctly over these files"; code review of a human commit is "is this correct." Mixing them makes both reviews harder.
5. **Upgrade ONE major version at a time, even if you're going from X.0 to X+3.0.** Intermediate versions have intermediate migration guides. Jumping two versions means two sets of breaking changes stacking in the same PR; you won't know which change caused which failure. If the dep doesn't support incremental upgrades (some don't), you MUST read all intermediate migration guides anyway.
6. **Check transitive dependencies for compatibility.** `npm ls <dep>` / `pip show <dep>` / `mvn dependency:tree` to find what else depends on your dep. If a second-order dep still requires the OLD version, your upgrade will hit peer-dependency warnings or silent behaviour changes. Fix: upgrade the second-order dep too, or wait. Never override peer dependencies with `--force` / `--legacy-peer-deps` in production; that's a known landmine.
7. **Run the full test suite twice.** Flaky tests are amplified during upgrades — some tests that always fail occasionally will fail every time post-upgrade for real reasons; others will still only fail sometimes for unrelated reasons. Running twice lets you separate "actually broken by this upgrade" from "flaky, was flaky before, still flaky, not my problem this PR."
8. **Exercise the integration tests AND the manual paths you don't have tests for.** The tests that pass are not the risk. The paths that aren't covered are. Write a short "manual QA checklist" before the upgrade: log in, make a purchase, export a report, trigger an email — whatever end-to-end flows you don't have automated coverage for. Walk them after the upgrade.
9. **Look at the changelog for runtime behaviour changes, not just API changes.** API changes break your build — the compiler finds them. Runtime changes pass the tests and fail in production. Common categories: default timeout changed, default buffer size changed, default thread pool size changed, default charset changed, default sort stability changed, TLS version floor bumped (connections to old peers now fail silently), timezone handling changed, JSON numeric precision changed. The changelog usually has a "behaviour changes" section; read it more carefully than the "breaking changes" section.
10. **Gate the rollout with a feature flag or canary deploy.** For a library upgrade: ship the upgraded binary behind a feature flag that toggles the new code path at runtime; default OFF; enable on 1% of traffic for 1 hour, then 10%, then 50%, then 100% over 24-48h. For a runtime upgrade (Node 18 → 22): run the new version on a canary instance (1-5% of fleet) for ≥24h covering at least one full traffic pattern (weekend + weekday) before rolling the fleet.
11. **Keep the rollback path hot for one release cycle.** For library upgrades, keep the pre-upgrade branch buildable and the pre-upgrade artifact in the deploy-able pool. For language runtime upgrades, keep the old runtime available in the image until you've seen 7 clean days. The rollback you never practice is the rollback that fails when you need it — periodically deploy the old version during calm hours to verify the rollback path still works.
12. **Document EVERYTHING in a single upgrade doc.** What changed, why, what you did, what broke and was fixed, what broke and is parked, what behaviour changed at runtime, what to watch in the first week. The upgrade doc is for (a) the reviewer right now, (b) the oncall if something breaks, (c) the person doing the NEXT major upgrade of the same dep in 18 months. The time you invest here is returned every subsequent upgrade — the old doc is the best study guide for the new one.

## Pitfalls
- Skimming the migration guide. Cheapest mistake with the highest return. Read it like a contract.
- Upgrading on a Friday. Anything that needs a rollback at 2am is now Saturday morning. Tuesday-Wednesday only for dependency upgrades.
- Skipping the throwaway-upgrade blast-radius check. You'll commit to a PR thinking it's 3 hours of work and find out at hour 6 there's a database-driver compatibility break.
- Combining unrelated changes with the upgrade. "While I was upgrading I also refactored X." NO — separate PR. Otherwise the reviewer can't tell which changes broke what, and the rollback is forced to revert both.
- Overriding peer-dep warnings with `--force`. You'll ship a runtime combination the dep authors explicitly say is broken. This is how subtle data-corruption bugs ship.
- Relying on CI passing as "it works". CI runs a test suite, not production. Production has warm caches, real traffic patterns, concurrent writes, cross-region latency, and failure modes your test suite never exercises.
- Upgrading a library that a behaviour-sensitive test was accidentally depending on. Common with date / time / timezone libraries. Fix: fix the test; it was always fragile.
- Ignoring transitive-dep updates. The reason your direct dep got faster is usually because one of ITS deps got a breaking change too. Cascade reading.
- No feature flag on a large-surface library upgrade. Framework upgrades (React / Rails / Spring) are hard to flag but worth the engineering work to gate the new code path. Runtime upgrades (Node / Python) are flagged by canary instance, not code flag.
- Rolling out Friday afternoon because the week "ran out". See pitfall above; the timing pressure is a signal to slip to next week.
- No plan for "what if this is bad for 3 weeks, not 3 hours." Major behaviour-change bugs sometimes take a week to surface (long-tail traffic patterns). Keep the rollback hot that long.
- Not deleting the compat shims after rollout. `// TODO: remove after upgrade lands` becomes tech debt that outlives the developer who wrote it. Close the loop: the PR that upgrades the dep should have a follow-up PR scheduled 2 weeks out to delete the compat layer.

## Verification
- Pre-upgrade tag / snapshot exists in the repo.
- Migration guide has been read and every applicable item is either addressed or explicitly parked with rationale.
- Full test suite runs green twice back-to-back.
- Manual QA checklist for uncovered paths exists and is completed.
- Behaviour-change section of the changelog has been read and each potential runtime change is assessed against the codebase.
- Feature flag or canary deploy is configured; rollout plan has a schedule.
- Rollback runbook exists with exact commands and expected recovery time.
- Upgrade doc is written and linked in the PR.
- Follow-up PR to delete compat shims is scheduled (or explicitly noted as unnecessary).
- Observability dashboards pre/post the upgrade are captured for comparison.

## Output format
```
# Dependency Upgrade: <dep> <from> → <to>

## Motivation
<One paragraph: why now? CVE / EOL / performance / needed feature / routine maintenance.>

## Scope of Change
- **Direct dependency impact:** <N files changed>
- **Transitive dependency impact:** <other deps that moved>
- **Behaviour changes (runtime):** <list with changelog citations>
- **Breaking changes requiring code updates:** <list>
- **Codemods applied:** <list, or "none">

## Blast-Radius Probe (pre-fix)
- Install: ✓ / ✗
- Build: ✓ / ✗ (<N> errors)
- Unit tests: ✓ / ✗ (<N> failures)
- Integration tests: ✓ / ✗ (<N> failures)
- Type check: ✓ / ✗ (<N> errors)

## Commits in this PR
1. `chore(deps): run codemod for <dep> migration` — pure codemod output, no human edits
2. `fix(api): update for <dep> breaking change — <one-line description>`
3. `fix(data): update for <dep> breaking change — <one-line description>`
4. `chore(deps): bump <dep> to <new version>` — final manifest change

## Migration Notes
- **Config changes:** <any env var, yaml, properties changed>
- **API changes in our code:** <public API surface changes that callers need to know>
- **Test changes:** <any tests that had to be relaxed, strengthened, or replaced>
- **Deprecation warnings still to address:** <list, with issues filed>

## Manual QA
- [ ] <path 1 — e.g., full checkout flow with coupon>
- [ ] <path 2>
- [ ] <path 3>

## Rollout Plan
- **Canary:** 1% traffic for 2h → 10% for 4h → 50% for 24h → 100%
- **Feature flag:** <name> (default OFF pre-rollout, ON at 100%)
- **Observability:** watch <specific dashboards> during each stage

## Rollback
- **Trigger:** <specific criterion — e.g., p95 latency +50ms OR error rate > 0.2% OR ≥3 customer tickets>
- **Command:** <exact command or runbook URL>
- **Time to restore:** <ETR>
- **Prior-state:** tag `pre-upgrade/<dep>-<from>-<to>` + artifact `<registry path>`

## Follow-ups
- [ ] Remove compat shims (<list of files>) — scheduled for <date>
- [ ] Address deprecation warnings: <list with issue links>
- [ ] Update internal runbook for <dep> now that <behavior> has changed

## References
- Migration guide: <URL>
- Changelog: <URL>
- CVE / EOL notice: <URL>
- Upstream issue tracking behaviour-change concerns: <URLs>
```
