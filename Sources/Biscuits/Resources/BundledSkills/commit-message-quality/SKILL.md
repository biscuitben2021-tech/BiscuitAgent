---
name: commit-message-quality
description: Author git commit messages that survive `git log` archaeology — Conventional Commits, imperative subject, why-not-what body, breaking-change markers, bisectable scope.
trust: curated
version: 1.0.0
categories: [git, engineering, communication]
---

# commit-message-quality

## When to use
Invoke before any `git commit` on a shared branch, and always before opening a PR. Triggered by phrases: "commit this", "write a commit message", "squash and commit", "rebase with better messages". Also invoke proactively after the agent completes a logical unit of work — a commit message written immediately is always better than one reconstructed an hour later.

## Procedure

1. **Look at the actual diff, not the task description**. Run `git diff --cached` (or `git diff HEAD`). The message describes what the diff DOES, not what you were trying to accomplish. Two are often different.
2. **Pick the type**. Conventional Commits types:
   - `feat:` — user-visible capability added
   - `fix:` — user-visible bug fixed
   - `perf:` — measurable performance change (include the number)
   - `refactor:` — behavior-preserving code change
   - `docs:` — documentation only
   - `test:` — tests only, no production code change
   - `build:` — build system, dependencies
   - `ci:` — CI config only
   - `chore:` — tooling, housekeeping
   - `revert:` — undoes a previous commit (reference its SHA)
3. **Optional scope in parens**: `feat(auth): ...`, `fix(parser): ...`. Pick a noun the reader will grep for, not a file path.
4. **Write the subject line** (max 72 chars, imperative mood, no trailing period):
   - Good: `fix(imap): quote LOGIN password per RFC 3501`
   - Bad: `Fixed bug in IMAP` (vague), `IMAP quoting fix.` (period, noun-form), `fix: I quoted the password so it works now` (past tense, too long)
5. **Blank line, then the body**. Answer in 1-4 short paragraphs:
   - **Why** this change exists (what was broken, what constraint motivated it)
   - **How** the approach differs from alternatives you considered (one sentence)
   - **What a future reader needs to know** that isn't obvious from the diff (invariants, subtle edge cases, links to issue/incident)
   - Do NOT restate the diff — `git show` already shows it.
6. **Flag breaking changes explicitly**. Use `BREAKING CHANGE:` footer, or `!` after the type (`feat(api)!: rename user endpoint`). State the migration path in the body.
7. **Cross-reference related work**: `Fixes: #1234`, `Refs: #5678`, `Closes: ISSUE-42`. Use the project's actual tracker syntax (GitHub/Jira/Linear differ).
8. **Co-author attribution**: if an AI agent or pair helped meaningfully, add `Co-authored-by:` trailers. Don't co-author for trivial help.
9. **Bisectability check**: does this commit compile AND pass tests by itself? If not, split it. `git bisect` hunting a regression is the payoff for bisectable commits.
10. **Atomic scope**: one commit, one logical change. A commit that is "fix parser bug + rename three files + add logging" is three commits; split them even if it's annoying.

## Pitfalls
- "WIP", "stuff", "changes", "oops", "fix typo" — signal that the author didn't think about future readers. Never merged to main.
- Emoji in commit messages without team convention. Some terminals render them as `???` in `git log`.
- Restating the file name: `fix: fix bug in AuthService.swift` — the diff shows the file; say what the bug WAS.
- Marketing language in commits: "supercharged performance by blazing 10x". Say `perf(cache): reduce cache lookup from O(n) to O(1), p99 latency 120ms→12ms`.
- Bundling unrelated changes because "they were in my working copy". Stash the unrelated work; commit what you meant to commit.
- Past-tense subject ("Fixed", "Added"). Git's own convention and every tool that auto-generates a changelog expects imperative mood.
- Using `fix:` for a feature ("fix: add login button"). Reviewers lose trust in the commit history.
- Silent breaking changes without `!` or `BREAKING CHANGE:`. Downstream bots that parse Conventional Commits will miss them.

## Verification
- Subject is ≤72 characters and in imperative mood.
- Body explains the WHY, not the WHAT.
- Breaking changes are marked with `!` or `BREAKING CHANGE:` footer.
- Commit is atomic — one logical change.
- `git log --oneline` of recent commits looks like a coherent story, not a mixtape.
- No "WIP"/"fix"/"stuff" on any commit that will land on a shared branch.

## Output format
```
<type>(<scope>): <imperative subject, ≤72 chars>

<paragraph explaining WHY this change exists — the bug, the incident,
the requirement — in terms a reader 12 months from now will understand.>

<optional second paragraph on approach tradeoffs: what alternatives you
considered, why this one won, what the subtle invariants are.>

Fixes: #1234
Co-authored-by: <Name> <email>
```

Breaking change example:
```
feat(api)!: replace /user endpoint with /users/{id}

The singular /user endpoint relied on an implicit session cookie, which
broke for machine-to-machine clients we signed in Q3. The replacement
is session-free and accepts the user ID as a path parameter.

BREAKING CHANGE: Clients calling GET /user must now call GET /users/{id}
with an explicit user ID. See MIGRATION.md for the 3-line client diff.

Refs: RFC-0042
```
