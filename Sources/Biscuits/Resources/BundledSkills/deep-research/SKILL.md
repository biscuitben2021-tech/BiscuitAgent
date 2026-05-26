---
name: deep-research
description: Produce a thorough, multi-source research brief on a topic — with source-quality grading, contradictions surfaced, and citations per claim.
trust: curated
version: 1.0.0
categories: [research, knowledge, writing]
---

# deep-research

## When to use
Invoke when the user asks a question that requires synthesis across multiple sources. Triggered by phrases: "research X", "what do people say about", "write a brief on", "competitive analysis", "literature review", "investigate", "find out", "deep dive", "report on".

## Procedure

1. **Clarify the question in one sentence**. If the ask is "research AI coding assistants" — what's the decision? Product comparison? Market sizing? Technical architecture? Assume the highest-value intent, state your assumption at the top of the output.
2. **Enumerate sub-questions** (3-7). A good research plan decomposes into questions, not sections. Each sub-question should be answerable in 1-2 paragraphs.
3. **Search in waves, not depth-first**:
   - Wave 1: broad queries to map the space. 5-10 searches, scan titles + snippets only.
   - Wave 2: targeted queries on specific sub-questions. Open the 3 best results per query.
   - Wave 3: primary sources only. Papers, vendor docs, RFCs, changelogs, dated blog posts from people who built the thing.
4. **Grade every source**. Tier 1: primary (paper, spec, vendor docs, maintainer blog). Tier 2: reputable secondary (major publications, established analysts). Tier 3: opinion, forum posts, PR-driven content. Tier 4: AI-generated listicles, SEO farms — ignore.
5. **Extract claims, not paragraphs**. For each source, write 3-10 atomic claims with citation anchors. This is your working material.
6. **Surface contradictions**. When sources disagree, name the disagreement explicitly — don't average. "Gartner says X; Stack Overflow survey says ¬X; likely explanation: different sampling."
7. **Triangulate before believing**. A claim supported by 1 Tier-1 source is "reported." A claim supported by 2 independent Tier-1 sources is "established." Mark the difference in the output.
8. **Check dates ruthlessly**. A 2022 blog post about LLM performance is archaeology. If the topic moves fast, reject anything older than 18 months unless explicitly historical.
9. **Write the brief**. One-paragraph executive summary. Then sub-questions as H2 sections. Every non-obvious claim gets an inline citation. Close with "Known unknowns" — what you couldn't find and why.
10. **Include counter-examples**. If the mainstream answer is X, find and name 2-3 credible dissenting voices. If you can't find any, that's either a settled question or a filter bubble — say which.

## Pitfalls
- Accepting the first 3 hits as representative. Google's top results are SEO-optimised, not truth-optimised.
- Citing without reading. If you haven't opened the page, you don't know what it says.
- Laundering your own opinion as a source. If a claim is inferred, label it "inferred."
- Vendor docs as neutral truth. Vendors describe their product at its best. Triangulate with user reports.
- Copy-paste walls of text. The output is distilled claims, not a scrapbook.
- "Studies show" without citing the study. Every "studies show" gets the actual study linked.
- Treating Wikipedia as a source. It's a starting point; cite its sources, not it.

## Verification
- Every section has >=2 independent sources.
- Every number has a citation.
- No source older than 18 months unless explicitly marked historical.
- At least one Tier-1 primary source per sub-question.
- Known-unknowns section is non-empty (if it is, you didn't try hard enough).

## Output format
```
# <Topic>: Research Brief
_Assumed intent: <one sentence>_

## Executive Summary
<one paragraph, 4-6 sentences, the punchline>

## <Sub-question 1>
<2-4 paragraphs with inline citations [1][2]>

## <Sub-question 2>
...

## Contradictions & Open Questions
- <claim>: sources disagree — <explain>
- <claim>: could not verify — <why>

## Known Unknowns
- ...

## Sources
[1] Title — URL (tier, date)
[2] Title — URL (tier, date)
```
