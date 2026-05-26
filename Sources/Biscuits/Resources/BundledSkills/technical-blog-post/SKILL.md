---
name: technical-blog-post
description: Write a technical blog post that ranks, gets shared, and earns the reader's trust — real code, real numbers, a specific takeaway, and a headline that stops the scroll.
trust: curated
version: 1.0.0
categories: [writing, engineering, marketing]
---

# technical-blog-post

## When to use
Invoke when writing an engineering blog post (personal site, company engineering blog, dev.to, Medium), a launch-week technical post, a postmortem writeup, or a "how we built X" deep-dive. Triggered by: "write a blog post", "engineering blog", "write up this project", "postmortem writeup", "publish this on the blog", "draft a Medium article".

## Procedure

1. **Name the ONE takeaway before writing a word**. Finish: "After reading this post, the reader will ___." Examples: "know exactly how to debug Postgres lock contention", "be able to replicate my p99 latency win", "stop using Kubernetes for their three-service startup". If the takeaway is "learn about our stack" or "understand our architecture," rewrite until it's a concrete action.
2. **Headline — 5 patterns that work for technical posts**:
   - **Number + topic**: "7 Postgres indexes you're probably missing." Specific count, specific topic.
   - **Contrarian claim**: "We deleted Kubernetes and everything got better." The reader wants to know why.
   - **Outcome + method**: "How we cut our AWS bill 60% by reading the invoice line by line." Result + approach.
   - **Question**: "Why is my test suite slow?" Only works if the reader is ALREADY asking it.
   - **Story**: "The day our primary database died at 3 AM." Use sparingly; only works when the story is extraordinary.
   - **Rules:** ≤12 words, no jargon the reader hasn't met yet, no "Introducing"/"Announcing" in the first word (that's marketing copy, not engineering copy), no clickbait punctuation (!, ?!).
3. **First paragraph — the hook**. Three sentences:
   - Sentence 1: name the problem the reader recognizes ("Our Postgres CPU was pinned at 100% every Monday at 9 AM.")
   - Sentence 2: name the surprising thing you found ("It wasn't a query. It was autovacuum.")
   - Sentence 3: promise the payoff ("Here's how we diagnosed it and what you can check in your own DB.")
   Do NOT open with "In this post, we'll discuss..." That's table of contents, not a hook.
4. **Structure — beats, not sections**. Each beat = one idea + one piece of evidence + one transition to the next beat. A 1500-word post has 5-7 beats. Headings should be sentences that a reader can scan and know the argument: not "Benchmarks" but "Our new handler was 3× faster at p99".
5. **Code blocks — rules**:
   - Syntax highlighting on (mandatory)
   - ≤25 lines per block (if longer, break into two blocks with an inline narration between)
   - Each block has a caption BEFORE it saying what it demonstrates ("Here's the naive implementation:" / "After the fix:")
   - Show diffs, not whole files. `- old line` and `+ new line` with surrounding context is 10× more useful than a 200-line file dump.
   - If you show output (logs, metrics), trim to the lines that matter. Readers trust a selective snippet more than a 500-line log dump.
6. **Charts and screenshots — pull their weight**. Every chart must have:
   - A descriptive title ("p99 latency before/after" not "Figure 1")
   - Axes labeled with units (ms, req/s, $/month)
   - The ONE number the chart is meant to convey called out in the caption
   - If it's a screenshot of the product, annotate with arrows/callouts; don't make the reader hunt for the detail.
7. **Numbers, numbers, numbers**. Every qualitative claim needs a quantitative backup:
   - "Faster" → "3× faster at p99 (28ms → 9ms)"
   - "More reliable" → "Error rate on webhook delivery: 0.8% → 0.02%"
   - "Cheaper" → "$14,200/mo → $5,800/mo"
   Without numbers, the post sounds like marketing; with numbers, it's engineering.
8. **Include the parts that didn't work**. One section should name the approaches you tried and abandoned, with a sentence on why each failed. This is what separates an engineering post from a vendor whitepaper. Readers trust writers who show the dead ends.
9. **Closing — the takeaway, not a recap**. The last paragraph restates the ONE takeaway in imperative voice. "Check your autovacuum settings. If you see long-running vacuums during load, either raise `autovacuum_vacuum_cost_limit` or schedule manual vacuums off-peak." Do NOT close with "Hope you enjoyed this post!" Do NOT close with "Thanks for reading!" Respect the reader's time by ending at the insight.
10. **SEO without gaming**:
    - Target ONE long-tail phrase a reader would search ("postgres autovacuum cpu spike")
    - Use it in the headline, the first paragraph, and one heading — not stuffed
    - Add `<meta description>` (150-160 chars) that's a human-readable summary, not keyword soup
    - Internal-link to 2-3 related posts on your own site; do NOT link-exchange with random blogs
    - Readable URL slug (/postgres-autovacuum-cpu, not /p=42183)
11. **Length**: most posts are 2× too long. Target 800-1500 words for a single-idea post, 2000-3500 for a deep-dive. If it's above 3500, split into a series.
12. **Publish checklist before hitting the button**:
    - Read aloud end-to-end; cut any sentence that made you stumble
    - Run every code block through the actual interpreter/compiler
    - Every benchmark / number attributed (even if "from our staging environment 2026-04")
    - Author byline + date visible
    - One tweet-length summary drafted for the launch tweet/toot/post

## Pitfalls
- Opening with your company bio. No one came for your company's history. Dive into the problem.
- "Let's dive deep into..." / "In this post, we'll explore..." Lazy openings. Start with the punchline.
- Unexplained acronyms (LSM-tree, MVCC, NUMA). Define on first use even if "technical audience."
- Bragging without evidence. "We built the fastest X in the industry" → readers bounce. "Our p99 is 9ms on a 16-core Graviton2" → readers stay.
- Burying the lede. The surprising finding goes in the first 200 words, not on page 4.
- Generic stock photos as hero images. A diagram the reader can read beats a stock photo every time.
- Paywalled posts with no preview. If you paywall, at least give the first 500 words + headline + chart so readers can decide.
- Comment sections that are attack surfaces. Most engineering blogs disable comments and let discussion happen on Hacker News / Reddit / Twitter. That's fine.
- Auto-playing video / pop-up newsletter modal. Readers hate them; they lower time-on-page and ranking.

## Verification
- The headline names a specific topic (not "Engineering at Acme").
- The one-sentence takeaway is named in the first paragraph and restated at the close.
- Every qualitative claim has a quantitative number.
- At least one section describes what didn't work.
- Code blocks are syntax-highlighted, ≤25 lines each, captioned.
- Word count ≤ 3500 (or split into a series).
- A reader who reads ONLY the headings understands the argument.

## Output format
```
# <Headline (≤12 words)>

<Author byline> · <Date>

<Hook paragraph — 3 sentences: problem / surprising finding / promise>

## <Beat 1 heading — full-sentence argument>
<2-4 paragraphs of narrative>
<code block if applicable>
<transition sentence>

## <Beat 2 heading>
...

## What didn't work
- <approach>: <why it failed, 1 sentence>
- <approach>: <why it failed>

## <Closing beat — the takeaway in imperative>
<2-3 sentences: what to do, restated takeaway>

---
**Meta description** (for `<head>`): <150-160 chars>
**Launch tweet**: <one-liner with link>
**SEO target phrase**: <long-tail search phrase>
```
