---
name: cold-outreach-mastery
description: Write cold emails and LinkedIn DMs that actually get replies — relevance-first, under 120 words, with a single clear ask grounded in the recipient's context.
trust: curated
version: 1.0.0
categories: [sales, writing, business-development]
---

# cold-outreach-mastery

## When to use
Invoke when the user asks to draft a cold email, sales outreach, partnership ask, investor intro, recruiter message, or LinkedIn DM. Triggered by: "write a cold email", "reach out to X", "sales message", "intro email", "partnership pitch", "investor outreach", "recruit this person", "get a meeting with".

This skill is for *first contact with someone who doesn't know you*. Do NOT use for follow-ups (use follow-up skill), internal team emails, or replies to inbound.

## The five rules that separate 10% reply rates from 1% reply rates

1. **Relevance beats everything.** One line showing you understand the recipient's specific situation outperforms any subject-line trick. No "Hope you're doing well." No "I came across your profile." Lead with something specific and verifiable — a podcast they were on, a hire they just made, a feature they shipped, a quote from their post two weeks ago.

2. **One ask. One.** Cold emails die when they ask for 2-3 things. Pick one: a 15-min call, a referral, a specific answer, or permission to send a longer doc. Not "let me know what you think and/or if you'd like to chat and/or I can send more info."

3. **Under 120 words, under 4 sentences ideal.** If your draft is 200 words, you're explaining your company too much. The recipient decides in 8 seconds whether to reply. Long emails signal "this will cost me 30 minutes to deal with."

4. **Subject line is plain, not clever.** "Quick question about {their-product}" beats "🚀 Supercharge your {their-product} 10x!!!" The former reads like a real person, the latter reads like spam. Target: a line a VP would write to a peer, not a marketer to a lead.

5. **Prove-the-work CTA, not generic CTA.** Bad: "Would love to hop on a quick call." Good: "Worth 15 min Thursday at 3 or Friday at 10?" — because it lowers the decision cost to yes/no/counter, and because proposing specific times demonstrates you've thought about logistics so they don't have to.

## Procedure

1. **Research first, write second.** Spend 5 minutes on the recipient before writing a word. Goal: find one fact that (a) they'd recognize as specific to them and (b) connects to your ask. Their Twitter bio, recent posts, podcast appearances, their company's job listings, their earnings call (if public), their GitHub contributions. If you can't find a relevance hook in 5 minutes, they're the wrong target — find someone else.

2. **Write the one-line hook.** The first sentence is the whole email. Examples:
   - "I saw your team is hiring three infra engineers — curious whether the Redis migration you mentioned on the Dev Rel podcast drove that."
   - "Read your RFC on incremental compilation last week — your point about module boundaries matches a problem we hit at Figma."
   - "Your Series A deck leaked and I'm obviously not supposed to mention that, but your take on usage-based pricing is exactly where we are."

3. **State the ask in one sentence.** No build-up. No "I know you must be busy, but..." Just: "Would 15 minutes be useful to compare notes on [specific topic]?"

4. **Credibility in parenthetical, not paragraph.** Your credentials go in a 1-line signature or a single parenthetical. Example: "(I run infra at Linear, previously at Stripe.)" Do NOT write a paragraph about yourself. The recipient will click your LinkedIn if interested.

5. **Close with a no-reply option.** "No worries if timing isn't right — happy to circle back in a quarter." This converts polite ignores into explicit "not now" responses, which you can re-engage later. And it telegraphs that you're not a desperate SDR chasing quota.

6. **Send at the right time.** Tuesday-Thursday, 7-10 AM recipient's local time. Avoid Monday (inbox flood) and Friday (weekend gone). Avoid the day before a major holiday.

7. **Personalize the PS line.** A PS with one more piece of relevance — a mutual connection, a specific article reference, an observation about their recent work — triples reply rates. The PS is read even when the body is skimmed.

## Templates (adapt — never send verbatim)

### Sales to founder/VP (B2B SaaS)
```
Subject: Your Redis migration on the Dev Rel pod

Hi {first-name},

Heard you on Dev Rel Radio last week — your point about caching invalidation being the hardest part of the Redis migration matched exactly what we saw at {their-competitor}, where the DB round-trips tripled before we figured out it was a TTL drift.

I work on a tool that auto-detects that class of TTL drift and we've deployed it at {similar-co-1} and {similar-co-2}.

Worth 15 min Thursday at 3 PM PT or Friday at 10 AM PT to compare notes? No worries if the timing's off — happy to send a technical writeup instead.

{signature}

PS — I noticed you're hiring a senior platform engineer; happy to intro you to {name} from my old team at Stripe who just left.
```

### Partnership / BD ask
```
Subject: Quick question about {their-product} integrations

Hi {first-name},

Your Q3 release notes mentioned you're adding webhook support for {specific-feature} — is there a beta program or partner list for early integrations?

We're the {one-line positioning} at {company}, and we have {number} customers asking us to connect to {their-product}.

If this is the wrong thread, would you point me to the right person? No pressure.

{signature}
```

### Investor intro (to existing portfolio founder, for warm intro)
```
Subject: Would an intro to {investor-first-name} make sense?

Hey {first-name},

Quick one — we're raising a Series A and I noticed {investor-firm} led your seed. We're {one-line positioning} and had {metric} last quarter.

Would you be open to a warm intro to {investor-first-name} if our space resonates? Totally understand if you'd rather not or they're not a fit — in that case, please just say so directly.

One-pager: {link}

{signature}
```

### Recruiter → engineer (senior, passive)
```
Subject: Your {specific-project} at {their-company}

Hi {first-name},

I stumbled on your open-source work on {specific-repo} — specifically your commits on {feature} are exactly the kind of systems thinking we're hiring for on the {team} team at {company}.

No pitch — just curious if you're the kind of person who likes to hear about these things once in a while. If no, zero offense, I'll put you on do-not-contact.

If yes: compensation for senior at {company} is {range} base + {equity-range} equity.

{signature}
```

## Red flags — delete before sending

- Any sentence starting with "I hope this email finds you well"
- Any sentence starting with "My name is {your-name} and I'm a {title} at {company}"
- The word "synergy"
- The phrase "quick sync"
- "I saw you're the {title} at {company}" (they know)
- "Just bumping this to the top of your inbox" (in a first email — that's lying)
- "Let me know if you'd be open to a call" (specify times)
- Three-paragraph company descriptions
- More than one CTA
- Emojis in the subject line (unless you're reaching out to a creator / consumer audience)
- Attached PDFs in the first email (put in a link instead)

## Pitfalls
- Writing the email from your perspective ("we built X, we want Y") instead of theirs ("your team is doing Z, which is why X might matter to you").
- Spending 30 seconds on research and 30 minutes on email polish. Reverse that ratio.
- Using mail-merge personalization tokens that fail ("{first_name}" in the body).
- Asking for a meeting before establishing why they'd want one.
- Over-qualifying the ask ("only if you have 5 minutes, no pressure, totally understand if you don't have time, happy to wait" — this signals low status and gets ignored).
- Attaching a 20-slide deck in email #1. Link to a one-pager or a Loom.
- Forgetting that "no" is a valid outcome you should make easy to say.

## Verification before sending
- Is there one specific, verifiable fact about the recipient in the first sentence?
- Is there exactly one CTA?
- Is it under 120 words? Under 4 sentences ideal?
- Subject line: could this pass as an email between two peers who know each other?
- Could the recipient reply with "yes" or "no" in one sentence?
- Have you removed every instance of "hope you're doing well", "just wanted to reach out", "touch base", "synergy", "quick sync"?
- Is your ask reasonable for the stage of the relationship? (A stranger giving you 15 min is normal; a stranger giving you a 30-min deck review is not.)

## Output format
Provide the draft email with subject + body + signature. Flag anything that the user needs to customize (names, specifics) with `{curly-braces}`. After the draft, include a 3-bullet rationale: (1) why this hook will resonate, (2) why the ask is sized right, (3) what to do if no reply after 7 business days (single follow-up, different angle, then archive).
