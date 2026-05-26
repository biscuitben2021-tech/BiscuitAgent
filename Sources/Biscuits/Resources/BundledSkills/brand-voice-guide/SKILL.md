---
name: brand-voice-guide
description: Define a brand voice that survives contact with 50 writers — three tone axes, example transformations, explicit do/don't word lists, and a review protocol that catches drift.
trust: curated
version: 1.0.0
categories: [marketing, writing, branding]
---

# brand-voice-guide

## When to use
Invoke when defining brand voice for the first time, fixing inconsistent copy across product/marketing/support/docs, onboarding new writers or agencies, or auditing an existing voice guide that isn't being used. Triggered by: "brand voice", "tone of voice", "voice guide", "our copy sounds inconsistent", "writing style guide", "how should we sound".

## Procedure

1. **Pick three tone axes — not adjectives**. Adjectives like "friendly", "approachable", "professional" are useless because every brand claims them. Pick three axes, each with two poles, and mark where you sit:
   - **Formal ◉────── Casual** (tip: closer to casual than you think)
   - **Serious ───◉─── Playful** (most B2B sits slight-serious; most consumer sits slight-playful)
   - **Authoritative ────◉── Collaborative** (tip: if you're not literally the authority in your market, don't sound like one)
   Each axis has a 5-point scale; placement is concrete, not fuzzy. "We sit at formal 2, serious 3, collaborative 4" is useful; "we're friendly and approachable" is not.
2. **Write example transformations — same content, three voices**. The only teaching method that works. For a single message (e.g., "your invoice is overdue"), write it in:
   - Wrong-direction #1 (too formal / too serious / too authoritative)
   - Wrong-direction #2 (too casual / too playful / too chummy)
   - On-brand (the target)
   Three per axis, for at least 10 common message types (account creation, error, success, onboarding, billing, feature announcement, support reply, empty state, legal, shutdown).
3. **Explicit DO/DON'T word lists**. The most-used section of any voice guide:
   - **Use**: "you / your" (speak directly), contractions (don't / you're / we're — unless legal context), short Anglo-Saxon verbs (ship, build, make)
   - **Don't use**: "utilize" (use "use"), "leverage" (use "use"), "synergy" (just don't), "best-in-class" (prove it, don't claim it), "seamless" (empty adjective), "one-stop shop", "cutting-edge", "robust", "delight"
   - **Brand-specific forbidden words**: 5-10 words that are technically fine but don't fit. "Crush" might be a no for a wellness brand; "journey" might be a no for a no-nonsense B2B tool.
4. **Punctuation and typography rules**:
   - Oxford comma: yes / no (pick one, apply everywhere)
   - Emoji: allowed in support / social / never in product / never in legal (be explicit per surface)
   - Exclamation points: budget 1 per 500 words OR ban entirely (both work; pick one)
   - Em dashes: allowed (— not --). Rule of thumb: they're the voice equivalent of a sigh; use sparingly.
   - All-caps: never in running text (shouting); acceptable in BUTTONS (sparingly) and error names (CODE_CLASS)
5. **Capitalization rules**:
   - Product names: always capitalized per the brand's canonical form (Stripe, not stripe; GitHub, not Github)
   - Your OWN product: pick a style (Title Case or Sentence case for features) and never mix
   - Headings: Sentence case is more modern and readable than Title Case. Pick one, enforce.
6. **Voice varies by SURFACE, not by author**. Write one paragraph per surface explaining where on the axes it sits:
   - **Product UI**: shortest, most direct, imperative-verb-first ("Add card")
   - **Marketing site**: most energetic, benefit-first, allowed to be aspirational
   - **Docs**: clearest, most structured, second-person (you/your), procedural
   - **Support replies**: warmest, most apologetic when warranted, names-of-the-agent visible
   - **Error messages**: blameless, actionable, no apology-spam ("Oops!")
   - **Legal / ToS / privacy**: most formal, no wit, plain-English summary at top, lawyer-reviewed body below
   - **Social**: most playful, short, context-of-the-platform-native
7. **Mini style rules that cause 80% of inconsistency**:
   - First-person: "we" vs "I" — pick one. Most brands sit "we" except founder-voiced content.
   - Product mentions: with or without "the" in front ("in Stripe" vs "in the Stripe dashboard")
   - Inline code: backticks in marketing? (usually no) in docs? (yes)
   - Pricing: "$19" or "$19.00" (drop trailing zeros in most contexts)
   - Dates: "Jan 12, 2026" or "12 January 2026" (pick regional convention for your primary market)
   - Numbers: spell out 0-9, digit for 10+
8. **The hardest test — explain a layoff**. Draft a 200-word announcement that laying people off is happening. This stress-tests your voice because it can't be cheery and can't be robotic. If your voice guide can't handle this message type, it's going to fail in every other hard moment too.
9. **Voice review protocol — how new copy gets checked**:
   - Every published copy (marketing page, email, help article) reviewed by a voice-owner (not a committee) before publish.
   - 24-hour SLA for review; else it blocks content too long.
   - Common rejections logged; after 50 rejections, update the guide with the patterns that keep tripping people.
   - Annual voice audit: sample 30 pieces of copy from the year, rate on-brand 0-10, identify drift.
10. **Make the guide scannable, not scholarly**. Target ≤3000 words total. A voice guide no one reads is worse than no guide. Use:
    - The three axes (front page)
    - Example transformations (15+ pairs)
    - DO/DON'T word list (single page)
    - Surface-by-surface mini-rules (one page per surface)
    - 3 full worked examples (homepage hero, a support reply, a billing email)
11. **Versioning**. Voice guides drift every 12-18 months. Version the guide (v1.2, v1.3), date every change, publish a changelog. "This is how we talked about pricing in 2024 → here's how we talk about it now."
12. **Share with contractors and agencies in the contract**. If you hire an agency to write landing pages, the voice guide is in the statement of work. Copy not matching guide = rework at their cost.

## Pitfalls
- Three adjectives instead of three axes. "Friendly, bold, smart" is a mood board; it doesn't steer decisions.
- Guide that never leaves the brand team's drive. If product/support/docs can't find it, it doesn't exist.
- Too long. A 47-page voice guide is ignored. Aim for ≤30 pages including examples.
- No examples. Rules without side-by-side transformations don't teach voice.
- Voice that's impossible to write. "Warm AND witty AND authoritative AND humble AND confident" = no writer can hit all five at once. Two primary, one accent.
- Stock photos of coffee mugs and diverse laughing teams in the guide itself. They add nothing. Show real examples of your copy.
- A committee wrote this. A brand voice written by committee sounds like one. Owner-editor with input, not consensus.
- Updates that never reach writers. Voice drift is often not writer fault; it's guide fault.
- Legal gets a pass from voice. They don't. Legal copy can be plain-English and still legally sound.

## Verification
- Three tone axes defined with explicit placement on a 5-point scale.
- ≥15 example transformations (wrong-direction #1 / wrong-direction #2 / on-brand).
- Explicit DO / DON'T word list.
- Surface-by-surface rules for ≥6 surfaces (product, marketing, docs, support, errors, legal).
- Layoff-announcement test case worked through.
- Review process defined: who approves, SLA, how drift is tracked.
- Guide is ≤3000 words and readable in one sitting.

## Output format
```
# <Company> Voice Guide v<version>
Last updated: <date> · Owner: <name / team>

## Three axes
**Formal ◯─◉─◯─◯─◯ Casual** (we sit at: 2)
**Serious ◯─◯─◉─◯─◯ Playful** (we sit at: 3)
**Authoritative ◯─◯─◯─◉─◯ Collaborative** (we sit at: 4)

## Core principles (1 sentence each)
1. <>
2. <>
3. <>

## Example transformations

**Scenario: Invoice overdue email**
❌ Too formal: "Dear customer, please be advised that your invoice..."
❌ Too playful: "Oops! Looks like your invoice slipped through the cracks! 😅"
✅ On-brand: "Your invoice from Mar 12 is past due. Pay now to keep your account active: [link]."

(repeat for 15+ scenarios)

## DO use
you, your, we, our (not "our platform")
contractions: don't, you're, we're
short verbs: ship, build, make, fix, run

## DON'T use
utilize, leverage, synergy, best-in-class, seamless, robust, delight,
one-stop shop, cutting-edge, next-generation

## Punctuation
- Oxford comma: <yes>
- Em dash: <allowed, sparingly>
- Emoji: <support/social: yes; product/legal: no>
- Exclamation: <budget 1 per 500 words>

## By surface
### Product UI
Shortest, most direct. Imperative verbs. No marketing language.
Example: "Add card" not "Please click here to add your credit card"

### Marketing site
<>
### Docs
<>
### Support
<>
### Errors
<>
### Legal
<>

## Common hard cases
### Announcing a layoff
<200-word on-brand draft>

### Announcing a price increase
<on-brand draft>

### Post-incident apology
<on-brand draft>

## Review & drift
- Reviewer: <owner>
- SLA: <24h>
- Annual audit: <date next>
- Changelog: <link>
```
