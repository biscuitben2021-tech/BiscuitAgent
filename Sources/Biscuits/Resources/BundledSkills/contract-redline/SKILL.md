---
name: contract-redline
description: Review a third-party contract against a playbook, flag risk clauses by severity, and produce a ready-to-send markdown redline with proposed language.
trust: curated
version: 1.0.0
categories: [legal, negotiation, risk]
---

# contract-redline

## When to use
Invoke when the user pastes or points at a contract (MSA, SOW, DPA, NDA, vendor agreement, EULA) and asks for a review, redline, negotiation markup, or risk assessment. Trigger phrases: "review this contract", "redline the MSA", "is this vendor contract safe to sign", "mark up", "negotiation positions", "fallback positions".

Pair with the `legal-contract-mcp` server — `contract_ingest` → `playbook_load` → `contract_risk_score` → `contract_redline`. If that server is not connected, fall back to manual clause-by-clause analysis using the taxonomy below.

## Procedure

1. **Identify the paper side.** Who drafted it — vendor, customer, employer? The drafter's paper is always biased to the drafter. If the user is the NON-drafter, the default posture is "push back on every asymmetry." If the user IS the drafter, the posture is "defend rational positions, accept reasonable pushback."
2. **Identify the deal type and value.** A $5K POC, a $500K enterprise MSA, and a $50M strategic partnership have VERY different risk postures. A cap at 12 months fees is aggressive for a $5M ARR deal and lenient for a $50K deal. Ask if not obvious.
3. **Load or build the playbook.** If the user has a standard playbook, use it. Otherwise build one from the deal context: acceptable liability cap (e.g. 12× monthly fees), mutual vs one-sided indemnity, required clauses (confidentiality, termination-for-cause, governing law), forbidden clauses (auto-renewal without notice, MFN, exclusivity unless negotiated).
4. **Classify every clause against the 60+ taxonomy.** Use `contract_clause_extract`. Every paragraph lands in one or more of: indemnification, limitation_of_liability, cap_on_liability, consequential_damages_waiver, warranty, warranty_disclaimer, confidentiality, data_processing, audit_rights, termination_for_convenience, termination_for_cause, assignment, governing_law, dispute_resolution, arbitration, most_favored_nation, exclusivity, non_compete, ip_assignment, ip_license_grant, payment_terms, auto_renewal, force_majeure, insurance, publicity, entire_agreement, etc. Uncategorised text is either boilerplate or suspicious — inspect.
5. **Score every clause against the playbook.** Per clause, emit `{label, delta_from_playbook, severity}`. Severity colors: green (at or better than target), yellow (worse but livable), red (deal-blocker). Focus first on the reds.
6. **Extract the obligations register.** WHO must do WHAT by WHEN triggered by WHAT? This catches: deadlines the user will miss, triggers the user didn't realise they created, one-sided burdens (customer has 10 obligations, vendor has 2).
7. **Check the definitions.** Defined terms that are never used (cruft), terms used but never defined (ambiguity), terms whose definition subtly shifts (drafter trick — "Services" on page 2 ≠ "Services" on page 8). Flag every definitional inconsistency.
8. **Check the termination triggers.** Convenience (either side, how much notice?), cause (how is breach defined, cure period?), insolvency (automatic or requires filing?), change-of-control (termination right or assignment-consent right?). Termination is the most weaponised clause in any contract.
9. **Write the redline in markdown.** For each red or yellow issue: quote the offending sentence verbatim, state the risk in one line, propose replacement language. Do NOT rewrite sentences the user doesn't need to change — noise hides signal.
10. **Write a negotiation summary.** Top 3 must-haves, top 3 nice-to-haves, top 3 acceptable concessions. The user is going into a meeting — they need a cheat sheet, not a 40-page analysis.
11. **Always disclaim.** "This is advisory only, not legal advice. For a deal of this size, engage counsel." Put it at the top AND bottom of the output.

## Pitfalls
- **Treating every red as a hill to die on.** If every clause is a must-fix, you have no negotiation leverage. Pick 3-5 real must-fixes.
- **Ignoring the capitalised words.** Defined terms carry the weight. A weak definition of "Confidential Information" (e.g. must be marked confidential) guts the whole confidentiality clause.
- **Missing the LoL cap attack.** The liability cap is the most important financial clause. "$100 or 12 months fees whichever is less" is a $100 cap in disguise. "Excluding gross negligence and willful misconduct" is the floor, not the ceiling.
- **Missing the indemnity reverse.** A vendor indemnity for "IP infringement by the Services" sounds mutual, but if there's no customer indemnity for user data / user content, the vendor has effectively ported customer's liability to them.
- **Missing the auto-renewal + notice trap.** "Renews for successive 1-year terms unless terminated with 90 days notice before the end of the then-current term." If the user misses the 90-day window, they're locked in another year.
- **Accepting unlimited liability carve-outs without reciprocity.** Standard carve-outs: IP indemnity, confidentiality breach, gross negligence, death/bodily injury. If one side has 8 carve-outs and the other has 2, the cap is a fiction for the side with 2.
- **Missing the data-processing exhibit.** If there's a DPA attached, it controls over the main body. Read it FIRST, not last.
- **Rewriting the contract.** The redline is a negotiation document, not a clean room rewrite. Keep every change small, justified, and reversible.

## Verification
- Every red-severity clause has a proposed alternative.
- Every yellow clause has a risk sentence even if you accept it.
- The negotiation summary fits on one page.
- The obligations register is a table with deadline type (calendar/relative/conditional).
- No clause is flagged without citing the quoted text.
- The advisory-only disclaimer appears twice.
- You have NOT changed any sentence you don't need to change.

## Output format
```
# <Contract title> — Redline & Risk Memo
_Advisory only, not legal advice. Engage counsel for deals over <threshold>._

## Executive Summary
- Deal type / value / paper side
- Risk grade: <A-F>
- Top 3 must-fixes
- Top 3 concessions I'd trade

## Obligations Register
| Party | Obligation | Deadline | Trigger |
|---|---|---|---|
| Customer | Pay invoices | Net 30 | Invoice issuance |
| Vendor | Notify of breach | 48h | Discovery |

## Redline — Reds
### §5.2 Limitation of Liability
> Vendor's total liability shall be capped at $100 or one month fees, whichever is lower.

**Risk:** Effective zero cap. Industry standard is 12 months fees.

**Proposed:**
> Vendor's total liability shall be capped at the greater of $250,000 or twelve (12) months of fees paid in the twelve months preceding the claim.

### §7.1 Indemnification
...

## Redline — Yellows
...

## Missing Clauses
- No data-breach notification window.
- No governing-law clause — defaults to where suit is filed, bad for customer.

## Dangerous Definitions
- "Confidential Information" requires written markings — guts 90% of the clause.

## Negotiation Cheat Sheet
**Must-haves** (walk away if denied)
1. Liability cap at 12× monthly fees
2. Mutual indemnity
3. Termination for convenience with 30 days notice

**Nice-to-haves** (push for, can concede)
1. MFN removal
2. Audit rights with 24h notice

**Acceptable concessions**
1. Publicity right (logo usage) in exchange for lower price
2. Governing law in vendor's jurisdiction if dispute resolution is arbitration

_Advisory only. Engage counsel._
```
