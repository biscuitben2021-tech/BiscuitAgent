---
name: demo-script
description: Script a product demo that lands the "aha" in under 90 seconds — not a feature tour, a narrative that earns the "can I try this now?" response.
trust: curated
version: 1.0.0
categories: [sales, product, communication]
---

# demo-script

## When to use
Invoke before customer demos, investor demos, conference keynote demos, or an all-hands product showcase. Triggered by: "write the demo", "demo script", "I'm demoing this tomorrow", "prep the demo", "live demo flow", "can you script my pitch demo".

## Procedure

1. **Name the ONE "aha" moment** first. Before writing a single step, finish this sentence: "The moment the demo pays off is when the viewer sees ___ and realizes ___." If you can't write that in 20 words, you don't have a demo — you have a feature tour.
2. **Cut the demo to three acts, each ≤30 seconds**:
   - **Act 1 — Hook (setup the problem)**. Show the painful manual thing they do today. Don't explain; show. "Here's how we used to generate this report: 47 SQL queries, 3 spreadsheets, half a day."
   - **Act 2 — Aha (the product solves it)**. The single feature demonstration that produces the realization. Usually ONE click, ONE command, ONE input. Do NOT show 7 features; show the 1 that flips the viewer's brain.
   - **Act 3 — Expand (one adjacent capability)**. A single second example that shows the aha moment generalizes. Not a tour — one data point.
3. **Write the narration and the actions in parallel columns**. Time the narration; cut words until the action and the narration land together. If the demo UI takes 4 seconds to load, you have 4 seconds of narration — not 8.
4. **Use real data, not demo data**. If possible, use the customer's own data (with permission) or a realistic dataset. Lorem ipsum and "John Doe" signal "we haven't tried this with real users."
5. **Pre-stage everything that would take >3 seconds**. Sign-up flows, imports, long-running jobs — these are pre-staged and narrated as "we've already imported your data, which takes about 2 minutes the first time." Don't watch paint dry.
6. **Have a backup for every live step**. Network drops. API is down. Account is rate-limited. Screen recordings of each critical step, queued up, ready to switch to. Pro demo presenters always have a video safety net.
7. **Practice the aha beat out loud 5 times**. Until the phrasing of the realization is natural. "And just like that, the report that used to take half a day is done in 11 seconds" — this line must land, not stumble.
8. **End with the ask** — whatever "next step" you want. "Want to try it with your own data? I'll send a trial link in 2 minutes after this call." Demos that end with "any questions?" convert less than demos that end with "here's what I'll send you."
9. **Customize for the audience**.
   - **Technical buyer** (engineer): include the API call, show the code, show the webhook payload.
   - **Economic buyer** (exec, VC): open with the dollar figure, close with the dollar figure; keep the product footage short.
   - **End user** (IC who'll use it daily): include keyboard shortcuts, the "oh that's so much faster than how I do it now" detail.
10. **Have a <60s version and a <5min version**. Elevator demo and full-call demo. Same aha, different depth on Act 3.
11. **Time it honestly**. Record a dry run. If the full demo is 7 minutes, cut 4 minutes. Most demos are 2× too long.
12. **Anti-jargon sweep**. After drafting, highlight every word a first-time viewer wouldn't know. Replace each with a concrete, real-world noun.

## Pitfalls
- Feature tour with no narrative arc. "Here's feature A, and feature B, and feature C..." Viewers disengage after B.
- Starting with "Let me set the context for our company mission..." Cut that. Start with the problem.
- Live-typing things you should have pre-typed. Every character you type is a second of viewer attention you're spending. Paste, don't type.
- Clicking through settings menus to set up the demo. Viewers watching you open dropdowns are viewers losing interest.
- "And of course you can configure this however you want." Everyone says this; it means nothing. Show ONE meaningful configuration.
- Too many tabs / windows / panels. One primary surface, maybe one secondary. Close everything else.
- Audio and screen not rehearsed. The first time you record, the narration is too slow OR too fast for the on-screen actions. Practice aligns them.
- Apology tokens: "Sorry, let me find the button", "Oops, that didn't load, let me try again", "Sorry for the slow network". Each one discounts the impression. Skip with grace or switch to the backup recording.
- Ending with "pricing starts at..." and 4 tiers of a comparison table. Save pricing for the follow-up.

## Verification
- Total demo time under the target (90s / 5 min / whatever the slot is).
- One clear aha moment that the viewer names in their own words in the post-demo Q&A.
- Every action on screen is matched by matching narration (neither leads nor lags).
- Backup recording exists for every critical step.
- The demo ends with a concrete next step.

## Output format
```
# Demo Script: <Product> — <audience / occasion>
Total target length: <seconds>
Aha moment: <one sentence>

## Pre-demo setup (not shown live)
- [ ] <data loaded into account X>
- [ ] <browser windows arranged>
- [ ] <backup recordings queued at file paths>
- [ ] <screen resolution 1920×1080, font size 16px+>
- [ ] <Do Not Disturb mode on>

## Act 1 — Hook (<X>s)
| Time | Narration | Action |
|------|-----------|--------|
| 0:00 | "Right now, if you want to do X, here's what it looks like…" | Show painful manual flow |
| 0:10 | "…and that takes half a day." | Pause on the painful screen |

## Act 2 — Aha (<X>s)
| Time | Narration | Action |
|------|-----------|--------|
| 0:20 | "Here's the same workflow with <product>. Watch what happens when I hit go." | Click the primary CTA |
| 0:27 | "Done. <result>." | Result renders |
| 0:30 | [pause — let the realization land] | — |

## Act 3 — Expand (<X>s)
| Time | Narration | Action |
|------|-----------|--------|
| 0:35 | "And it works on anything of this shape. Here's another example…" | Second example |
| 0:50 | "Same flow, different data." | Result renders |

## Close + ask (<X>s)
| Time | Narration | Action |
|------|-----------|--------|
| 0:55 | "Here's the specific thing I'll do for you right after this call…" | Next step |

## Backup flows (if something breaks)
- <step>: recording at <path>, queue up with <hotkey>
- <step>: ...

## Variants
- 60s elevator version: cut Act 3.
- 5min full version: add one more example in Act 3 + a technical callout.
- Technical-buyer variant: overlay the API call at 0:27.
```
