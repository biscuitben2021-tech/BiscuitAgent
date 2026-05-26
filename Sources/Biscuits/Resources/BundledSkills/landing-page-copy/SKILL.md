---
name: landing-page-copy
description: Write above-the-fold landing page copy that converts — hero headline, subhead, CTA, and social proof that make the visitor stop scrolling and act.
trust: curated
version: 1.0.0
categories: [marketing, writing, product]
---

# landing-page-copy

## When to use
Invoke when building or rewriting a marketing site hero, a paid-ad landing page, a product-launch microsite, or an email-to-landing-page handoff. Triggered by: "write landing page copy", "hero headline", "landing page above-the-fold", "write the website headline", "this page isn't converting".

## Procedure

1. **Nail the one-sentence answer to "what is this and who is it for"**. If you can't finish "It's a ____ for ____ who want to ____" in 20 words, the page will never be clear. Most rewrite sessions should spend 60% of their time on this sentence.
2. **Pick the ONE job the page has to do**. Sign up free? Book a demo? Start a trial? Every element either serves that CTA or it's noise.
3. **Headline — 3 proven patterns**, pick one:
   - **Promise**: "Ship AI features in a weekend, not a quarter." Specific outcome + timeframe.
   - **Contrast**: "Stop managing Kubernetes. Build product instead." Names the pain the visitor wants to escape.
   - **Category creation**: "The home for your team's context." Works only when followed by a subhead that makes it concrete.
   Rules for every headline: ≤10 words, one clear subject, no jargon, no adjectives like "powerful/seamless/robust" (they add nothing).
4. **Subhead — concrete and specific**. Answers the "but what does it actually do?" question. ≤25 words. Names a noun the visitor recognizes (their tool, their file type, their workflow). Good: "Connect your Postgres, ask questions in plain English, share charts with Slack — all without writing SQL." Bad: "Unlock the power of your data with our AI-driven insights platform."
5. **Primary CTA button copy**. Verb-first. Specific. Free-of-friction:
   - ✅ "Start free" / "Try it free" / "Book a demo" / "Get the SDK"
   - ❌ "Submit" / "Learn more" / "Get started" (too generic)
6. **Secondary CTA** for the not-yet-ready visitor: "See how it works" (scrolls to demo), "Read the docs", "Watch 2-min demo". Don't make "Contact sales" secondary — most visitors leave instead.
7. **Above-the-fold social proof — ONE piece of it**, the strongest:
   - Logos of 3-5 well-known customers (if you have them)
   - A single named customer quote with numeric outcome: "We cut onboarding from 3 weeks to 2 days. — Jane, Head of Data, Stripe"
   - A number with teeth: "14,000 teams ship faster with Biscuits"
   Don't stack three flavors of proof; pick one.
8. **Hero visual — decide what it shows**. Options, in order of converting power:
   - A short (8-15s) product video of the actual product doing the thing
   - An annotated screenshot of the real product with the "aha" moment visible
   - A static hero image that DOES NOT include a cartoon, a stock photo, or an abstract gradient
9. **Below the fold — structure**:
   - 3-feature row (each a specific job the product does)
   - One testimonial or case study with a number
   - "How it works" in 3-4 steps
   - FAQ addressing the 3 objections you hear most (start with "What about pricing?" if you don't list prices)
   - Final CTA — same as the hero CTA, so scrollers have another shot
10. **Cut, cut, cut**. Read aloud. Every sentence that a competitor could also say — cut. Every adjective the product doesn't back up — cut. Every "revolutionary/innovative/cutting-edge" — cut.
11. **A/B test the headline, not the button color**. Headline changes move conversion by 2-30%; button-color changes move it by 0-1%. Spend the test budget there.
12. **Write for the scanner, not the reader**. 98% of visitors skim. Headline + subhead + CTA must land the pitch even if they read nothing else. Make the rest of the page rewardingly skimmable.

## Pitfalls
- Clever headlines that require context. "It's like Uber for X" worked once, a decade ago.
- Adjective soup. "Powerful, seamless, next-generation AI." Says nothing.
- The "we" trap. Good: "Ship faster." Bad: "We help you ship faster." The page is about them.
- Multiple primary CTAs. "Start free OR book a demo OR contact sales OR read the docs." Pick one.
- Stock photos of a diverse group laughing at a laptop. Signals that you don't have a real product to screenshot.
- Pricing hidden behind "Contact sales." Doubles the friction. If you can't list a starting price, at least name a range.
- Jargon that only people already in your world understand. "Observability-native", "schema-agnostic", "LLM-ready" are all noise to a first-time visitor.
- Footer goals. A visitor who reaches your footer is not converting. Invest in the hero, not the footer.

## Verification
- Headline is ≤10 words, specific, jargon-free.
- Subhead is ≤25 words, names a concrete noun the visitor recognizes.
- ONE primary CTA above the fold, verb-first.
- ONE piece of social proof above the fold.
- The page describes ONE job, ONE outcome, for ONE audience.
- Reading headline + subhead + CTA in isolation communicates the pitch.
- Nothing on the page could be copy-pasted verbatim onto a competitor's site.

## Output format
```
# Landing Page: <product name>

## Hero block (above the fold)
HEADLINE (≤10 words)
<>

SUBHEAD (≤25 words)
<>

PRIMARY CTA BUTTON
[<verb-first 2-3 words>]

SECONDARY CTA
<link text>

HERO VISUAL
<description of video or screenshot>

SOCIAL PROOF (one piece)
<customer quote with number, or logo bar, or user count>

---

## Below-the-fold sections (in order)
1. 3-feature row
   - <job 1>: <1 sentence>
   - <job 2>: <1 sentence>
   - <job 3>: <1 sentence>

2. Testimonial with number
   "<quote>" — <name>, <role>, <company>

3. How it works (3-4 steps)
   1. <step>
   2. <step>
   3. <step>

4. FAQ (3 objections)
   - <question>: <1-sentence answer>
   - <question>: <1-sentence answer>
   - <question>: <1-sentence answer>

5. Final CTA
   [<same as hero CTA>]
```
