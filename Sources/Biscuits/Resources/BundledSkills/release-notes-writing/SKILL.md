---
name: release-notes-writing
description: Turn a pile of merged PRs into release notes customers actually read — grouped by user value, not changelog-dump, with callouts for breaking changes.
trust: curated
version: 1.0.0
categories: [writing, product, communication]
---

# release-notes-writing

## When to use
Invoke at every release, whether weekly SaaS cadence, versioned library release, or monthly product newsletter. Triggered by: "release notes", "changelog for vX.Y", "what's new", "write the release post", "v2.3 is shipping", "ship notes".

## Procedure

1. **Gather the raw material**. Source of truth is `git log` between tags (or merged PRs between the last release and now), annotated with PR titles and descriptions. For user-facing products, cross-check against the customer-facing feature tracker.
2. **Split into four audiences**:
   - **End users** — people who use the product, not read the docs.
   - **Developers** integrating via API/SDK — they care about endpoints, methods, types.
   - **Operators** running the product — they care about perf, deploys, config.
   - **Downstream maintainers** depending on your library — they care about breaking changes.
   Most products need only one or two; pick the primary audience per release and tailor copy to them.
3. **Group changes by user value, not by team/module**. The wrong axis: "Backend changes / Frontend changes / Infra changes." The right axis: "What's new / What's improved / What's fixed / What's deprecated / What's broken (for API consumers)".
4. **For each entry, write ONE sentence of user-visible outcome**. The PR title "Refactor transaction pipeline to use new event-driven handler" does not belong in release notes. "Payments now retry automatically when card issuers return transient errors — ~$4M/yr previously lost to timeouts is recovered" does. If you can't describe a PR in user-visible terms, it doesn't go in release notes (put it in a separate engineering changelog if you want).
5. **Lead with the biggest thing**. Most readers read the top and skim the rest. The boldest new capability, the most impactful fix, or the most urgent breaking change goes first. Don't alphabetize; curate.
6. **Always call out breaking changes above every other section**. Box, header, red flag, explicit migration steps. "If you call `users.update(id, body)`, the `id` parameter is now the path, not a body field. Before: `users.update({id: 'x', name: 'y'})`. After: `users.update('x', {name: 'y'})`." Breaking changes people only discover at runtime are the fastest way to lose trust.
7. **Use numbers wherever you can**. "Faster" is weaker than "3× faster for p99 latency on large payloads." "More reliable" is weaker than "Error rate on webhook delivery: 0.8% → 0.02%."
8. **Deprecation notes**: when, what to do instead, when it breaks. "Deprecated: `legacyAuth()`. Replace with `authV2()`. `legacyAuth()` will be removed in v3.0 (target: Oct 2026)."
9. **Link to docs for anything non-trivial**. "Now supports webhooks → [docs]" is more useful than a 2-paragraph description no one will read.
10. **Include a "Thank you" section** for community contributions if applicable. Name the contributors. The person who spent their weekend fixing your bug will remember.
11. **Write the tweet / social post at the same time**. One sentence for social, one paragraph for email, the full notes for the blog/docs. Same content, three lengths.

## Pitfalls
- Dumping `git shortlog` unedited. Looks "transparent," actually communicates nothing. Readers don't want your PR titles; they want your outcomes.
- Missing breaking changes because they were "small internal changes" that accidentally changed an externally observable default. Audit for this.
- Repeating the marketing page. Release notes are for existing users; the marketing page is for prospects. Don't waste existing users' attention on top-of-funnel pitch copy.
- "Bug fixes and performance improvements" with zero specifics. Every app ships that; your version is invisible. List at least the top 3 by user impact.
- Ordering by date or by team. Users don't care which week something shipped or which team owns it.
- Hiding a password-breaking change at the bottom because you're embarrassed. You will be less embarrassed by calling it out clearly than by dealing with the angry support tickets.
- Versioning without rigor. If you're "semver-ish," your users don't know if a point release can break their build. Commit to semver and respect it, or announce that you don't.
- Writing past tense only ("we did X"). Mix in present tense for the user outcome: "Payments now retry automatically." Same verb aligns to user's new reality.
- Over-designing the release post. A bullet list with bold outcomes beats a blog post with hero images most readers don't look at.

## Verification
- Every bullet describes a user-visible outcome.
- Breaking changes are called out in a dedicated section at the top.
- Numbers appear on at least 3 bullets (performance, error rate, coverage, etc.).
- Deprecations have a replacement and a removal timeline.
- The TL;DR line at the top could stand alone as a tweet.
- Readers who skim only the headings understand the release.

## Output format
```
# <Product> v<version> — <one-line headline>

TL;DR: <one sentence a user would tweet>

## ⚠️ Breaking changes
- **<what broke>**: <migration step>. <timeline if applicable>.

## 🎉 New
- **<Feature headline>**: <what you can now do, with the outcome>. [docs]

## ⚡ Improved
- **<area>**: <what got better with numbers>. Before/after: X → Y.

## 🐛 Fixed
- **<bug>**: <what was wrong, what's fixed now>. (<if relevant: issue #>)

## ⚠️ Deprecated
- `oldThing()` → use `newThing()`. Removes in v<X.Y> (<date>).

## 🙏 Thanks
- @contributor1 for <PR>
- @contributor2 for <PR>

## Upgrade
<one paragraph — how to upgrade, where to read the migration guide>
```
