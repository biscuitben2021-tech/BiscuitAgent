---
name: term-sheet-decoder
description: Read a VC term sheet clause by clause, flag founder-hostile terms, compute the real economic effect of liquidation preferences and anti-dilution, and recommend negotiation priorities.
trust: curated
version: 1.0.0
categories: [fundraising, legal, finance, startups]
---

# term-sheet-decoder

## When to use
Invoke when the user pastes a term sheet (or a specific clause) and asks "is this normal?", "is this fair?", "what does this mean?", "review this term sheet", "decode these terms", "negotiation advice on this", or "compare this to standard". Also applicable when the user describes a cap table change, SAFE, convertible note, or preferred stock financing.

This skill is for EARLY analysis. It is not legal advice — a qualified startup lawyer must review the final document. The goal here is for the founder to walk into their lawyer's office already understanding what each clause does and what to push back on.

## The 11 clauses that matter (in priority order)

1. **Valuation (pre-money vs post-money)**. The first question is always: is the stated valuation pre-money or post-money? A "$20M valuation with $5M investment" means the founder owns 75% after (post-money: $25M) or 80% after (pre-money: $20M). The difference compounds across subsequent rounds. SAFEs in 2024+ are almost all post-money — confirm this.

2. **Liquidation preference** — the single most important founder-hostile lever. Stated as "{multiple}x {participating|non-participating}":
   - **1x non-participating** = normal, founder-friendly. Investor gets back their money OR their pro-rata share, whichever is greater.
   - **1x participating** = "double dip". Investor gets their money back AND their pro-rata share. This silently takes ~10-25% of founder proceeds in a modest exit.
   - **2x or 3x preference** = aggressive. Avoid unless the valuation is genuinely exceptional.
   - **Participating with cap** = middle ground (caps total return at {cap}x, above which they convert to common).

   **Math to show the founder:** On a $50M sale with $10M raised at 1x participating, investor takes $10M + 20% × $40M = $18M. On 1x non-participating, investor takes max($10M, 20% × $50M) = $10M. The difference ($8M) comes directly from common stock holders (founders + employees).

3. **Anti-dilution** (protection against future down rounds):
   - **Broad-based weighted average** = founder-friendly standard. Recomputes the investor's conversion price based on the size of the down round relative to the cap table.
   - **Narrow-based weighted average** = less founder-friendly (excludes options/warrants from the denominator).
   - **Full ratchet** = founder-hostile. Investor's price resets to the new (lower) price regardless of round size. A small down round can silently wipe out 10-20% of founder ownership. Push back hard.

4. **Board composition**. Count seats:
   - 2 common / 1 preferred / 0 independent = founder-controlled (typical seed).
   - 2 common / 2 preferred / 1 independent = investor has leverage; "independent" is usually investor-aligned.
   - 1 common / 2 preferred / 2 independent = founder has lost control. Rare before Series B; a red flag at Series A.
   Watch for: veto rights on hiring/firing the CEO, and "approval of budget" (means any budget change needs investor sign-off).

5. **Protective provisions** (investor consent required for listed actions). Standard list: raising future rounds, selling the company, changing the charter, issuing debt above {threshold}, changing the board. RED FLAGS:
   - Consent required to hire/fire C-level execs
   - Consent required to change the business plan
   - Consent required to acquire another company below $X
   - Consent required for budget approval

6. **Pro-rata rights** — investor's right to invest in future rounds to maintain ownership %. Standard for lead investor, negotiable for smaller investors. **Super pro-rata** (right to buy MORE than their %) is investor-favorable and should be pushed back to standard pro-rata.

7. **Drag-along rights** — if majority preferred + some % of common approves a sale, all other shareholders must also sell. Standard; ensure the approval threshold includes a "majority of common" trigger so a minority of founders can't be dragged into a bad sale.

8. **Option pool shuffle** — often hidden in the valuation. "$20M pre-money including a new 20% option pool" effectively lowers the founder's ownership by the pool size. A $20M pre-money with 10% new pool is economically different from $20M pre-money with 20% new pool. Always compute effective dilution:
   - Pre-money dilution: pool comes out of founder shares pre-investment.
   - Post-money dilution: pool dilutes everyone equally.
   - Most term sheets do pre-money. Push for post-money option pool increase, or at minimum right-size the pool to the hiring plan.

9. **Vesting / acceleration**:
   - 4-year vesting with 1-year cliff = standard for founders.
   - **Single-trigger acceleration** (vesting accelerates on change of control) = founder-friendly.
   - **Double-trigger acceleration** (acceleration only if acquired AND you're fired without cause) = standard. Push for double-trigger.
   - Beware resets: investors sometimes try to "refresh" founder vesting when they invest. Push back unless the founder has significant unvested equity.

10. **Information rights** — quarterly/annual financials, cap table, board minutes. Standard. Cap info rights at investors above {threshold} ownership to prevent every SAFE holder from requesting data forever.

11. **No-shop / exclusivity** — prevents the founder from shopping the term sheet for {duration} weeks. 30 days is standard. 60+ days is aggressive. Always include an out clause: "exclusivity lapses if investor walks away without cause."

## The hidden-trap checklist

Run through these explicitly — they're often buried in boilerplate:

- [ ] Does the term sheet have **accrued dividends** on preferred stock? (e.g. "8% cumulative dividend") — this compounds and takes founder money on exit. Uncommon in US VC, common in growth equity.
- [ ] Is there a **redemption right** allowing the investor to force the company to buy back their stock after {N} years? Treat as a soft loan — and a signal the investor doesn't believe in long-term equity value.
- [ ] **Founder activities clause** requiring 100% time commitment. Standard. But check for non-compete scope — avoid non-competes broader than direct competitors.
- [ ] **ROFR (right of first refusal)** on founder secondary sales — standard. Combined with **co-sale rights**, it means founders can't sell meaningful secondaries without investor involvement.
- [ ] **MFN (most-favored-nation)** clause — guarantees the investor gets terms as good as any later investor. Founder-friendly-ish (forces consistency), but can create awkward renegotiation triggers.
- [ ] **Representations & warranties** (reps) — the founder personally warrants facts about the company. Push to cap liability at the investment amount and add a survival limit.
- [ ] **Conversion** — can preferred convert to common voluntarily? At what ratio? Is there an automatic conversion trigger at IPO?
- [ ] **Registration rights** (demand / piggyback / S-3) — rarely matters pre-IPO but expensive if you delay dealing with them.

## Negotiation priorities (founder perspective)

**Push hard on (will materially affect founder outcome):**
1. Valuation / option pool sizing
2. 1x non-participating liquidation preference (never accept participating above 1x without fighting)
3. Broad-based weighted-average anti-dilution (never accept full ratchet)
4. Board composition (keep common majority at Series A if possible)
5. Protective provisions scope (keep narrow)

**Negotiate politely on (moderate impact):**
- Post-money option pool increase
- Pro-rata to lead only, not all investors
- Drag-along triggers including common majority
- No-shop period ≤30 days
- Vesting acceleration: double-trigger acceleration

**Don't die on these hills (low impact, signals bad faith to fight):**
- Information rights (give them)
- Standard R&W with cap
- Standard ROFR / co-sale
- Registration rights
- Founder 100% time commitment

## Procedure

1. **Extract the key numbers** from the term sheet: valuation (pre/post), amount raised, option pool %, liquidation preference multiple & type, anti-dilution type, board composition, vesting schedule.

2. **Compute the cap table** post-investment. Show:
   - Founder % today
   - Founder % after this round
   - Founder % after a hypothetical Series B (assume 20% dilution)
   - Founder % after Series C (assume 15% dilution)
   - Founder take on exit scenarios: $50M, $150M, $500M, $1B (under current liquidation preference)

3. **Compare to norms** for the stage and geography:
   - US SaaS Seed 2024: 1x non-part, broad-based WA, 20% pool, common-controlled board.
   - US SaaS Series A 2024: 1x non-part, broad-based WA, additional 10-15% pool, 2/2/1 board.
   - Europe / UK: similar but with more dividend-accrual and redemption rights.
   - Growth equity / later stage: participating preferences and dividend accrual become more common.

4. **Flag every clause that deviates from norm.** For each deviation, state:
   - What's non-standard
   - Economic impact (dollar terms, not just "bad")
   - Recommended counter-offer
   - How hard to fight (1-5 scale)

5. **Recommend negotiation sequencing.** Lead with the biggest issues (valuation + liquidation pref + board) in the first round of feedback. Save the smaller items for the second pass. Don't negotiate 20 items at once — investors read that as inexperience.

6. **End with a lawyer-handoff note.** List the 3-5 clauses the lawyer should focus on first, so the lawyer's $800/hr rate is spent on the highest-leverage items.

## Output format

```
# Term Sheet Review: {company} / {lead-investor}
Date: {date}
Stage: {Pre-Seed|Seed|Series A|Series B}
_Not legal advice — hand to qualified startup counsel before signing._

## Key Numbers
- Pre-money: $X
- Investment: $Y
- Post-money: $Z
- Option pool: P% (pre-money dilution)
- Founder ownership today: A%
- Founder ownership after close: B%

## Clauses vs. Market Standard
| Clause | Proposed | Market Standard | Impact | Fight (1-5) |
|---|---|---|---|---|
| Liquidation preference | 1x participating | 1x non-part | Takes ~$X on $Y exit | 5 |
| ... | ... | ... | ... | ... |

## Economic Impact Scenarios
| Exit | Investor take | Founder take (total) | Founder per-person |
|---|---|---|---|
| $50M | $X | $Y | $Z |
| $150M | ... | ... | ... |

## Top 3 Things to Push Back On
1. ...
2. ...
3. ...

## Things to Concede
- ...

## Red Flags for Your Lawyer
- ...
```

## Pitfalls
- Treating the term sheet like a legal document. It's a business negotiation with legal wording. The math matters more than the clauses.
- Focusing on valuation only. A higher valuation with 2x participating preference is worse than a lower valuation with 1x non-participating.
- Ignoring the option pool shuffle. Pool size can hide 5-10% of founder dilution.
- Accepting "standard" without checking what standard is in 2024 (it drifts — full ratchet, once common in 2009, is now a red flag).
- Negotiating every single clause. You have ~3 negotiation rounds before the investor walks. Pick your battles.
- Signing during a down-market without comparing to 3+ other offers or at least 3+ YC benchmark data points.
- Forgetting that term sheet language survives into the shareholders' agreement, which governs for years.
- Accepting "this is just boilerplate" — there is no boilerplate; every clause is negotiable.

## Verification
- Every flagged clause has a specific dollar-impact calculation shown.
- Every non-standard clause has a concrete counter-offer, not vague "push back".
- The cap table math checks out (post-money ownership sums to 100%).
- Exit scenarios use the actual liquidation preference mechanics, not a simplified version.
- Output includes a "hand to your lawyer" section listing the 3-5 highest-leverage items.
