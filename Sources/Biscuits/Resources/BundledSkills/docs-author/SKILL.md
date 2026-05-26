---
name: docs-author
description: Write documentation a new user can actually succeed with — quickstart in 5 minutes, task-oriented guides, reference generated from source.
trust: curated
version: 1.0.0
categories: [writing, docs, onboarding]
---

# docs-author

## When to use
Invoke when the user asks to write or revise documentation. Triggered by phrases: "write docs for", "README", "getting started", "quickstart", "API reference", "user guide", "how-to guide", "update the docs".

## Procedure

1. **Identify the reader, not the topic**. Who is opening this page, at what step of their journey, with what goal? One persona per page. If you have three personas, you need three pages.
2. **Pick the right Diátaxis quadrant**:
   - **Tutorial** — learning by doing. One path, no choices. "Build your first X."
   - **How-to guide** — task-oriented. Assumes competence. "How to rotate keys in production."
   - **Reference** — information-oriented. Complete, accurate, boring. Generated from source when possible.
   - **Explanation** — understanding-oriented. Concepts, trade-offs, why. "Why we chose SQLite."
3. **Never mix quadrants on a page**. A tutorial that keeps breaking into explanation confuses the reader. Link out instead.
4. **Write the first screen for the skeptic**. First 200 words must answer: what is this, why would I use it, how long until I see it working. If they close the tab here, nothing else matters.
5. **Quickstart is non-negotiable for any tool**. 5 minutes from landing on the page to a working demo. Every line you add above 5-minutes is tax. Copy-pasteable commands, no "configure your environment" hand-waving.
6. **Examples every 3 paragraphs**. If there's no code/command/screenshot for 3 paragraphs, something is wrong.
7. **Show output, not just input**. For every command, show what the user should see. This is how they know they're on track.
8. **Use second-person imperative**. "Run `npm install`." Not "The user should run `npm install`" and not "We run `npm install`."
9. **Reference pages are tables**. Parameters, types, defaults, descriptions. Not prose. Auto-generate from source whenever the language supports it (TypeDoc, Sphinx, rustdoc, DocC).
10. **Version every doc page**. Header indicates which version it applies to. Old versions archived, not deleted.
11. **Close the loop**: every page ends with "Next steps" or "Related pages" — never a dead end.

## Pitfalls
- Writing for yourself (you know the system). Sit next to a new user and watch them fail — that's the doc you need.
- "Simply", "just", "easy". Cut every one. If it were simple they wouldn't be reading.
- Explaining concepts in the tutorial. Link out.
- Never running your own quickstart on a clean machine. Half of the "it works on my machine" bugs are doc bugs.
- Out-of-date screenshots. Either regenerate or remove — a wrong screenshot is worse than no screenshot.
- Reference docs hand-written in Markdown and drift from code. Generate.
- Burying the prerequisites. Put them at the top, in a dedicated section.
- Linking to localhost / internal URLs in public docs. Audit with a link checker.

## Verification
- A new team member can complete the quickstart in ≤5 minutes without asking questions.
- Every code block is tested (copy-paste it, run it, confirm output matches).
- Reference docs generated from source are up to date (compare against HEAD).
- No page is longer than ~2,000 words — longer pages get split.
- Link checker returns zero broken links.
- Flesch reading score ≥60 (clear English, not PhD thesis).

## Output format
For a README or docs site page:
```
# <Title>
_<1-sentence purpose>_

## Quickstart
<5-minute path to working demo, copy-pasteable>

## Concepts (if explanation is required)
...

## Guides
- How to <task 1>
- How to <task 2>

## Reference
<generated>

## Next steps
- ...
```
