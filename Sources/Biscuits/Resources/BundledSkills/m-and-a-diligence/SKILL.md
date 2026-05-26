---
name: m-and-a-diligence
description: Run structured due diligence on an M&A target — financial, legal, operational, technical, commercial, and people — surface deal-breakers early and produce a red-flag-indexed diligence report.
trust: curated
version: 1.0.0
categories: [m-and-a, finance, legal, diligence, acquisitions]
---

# m-and-a-diligence

## When to use
Invoke when the user is the buyer evaluating an acquisition target, or the seller preparing for diligence requests, or an advisor synthesizing a diligence package. Triggered by: "due diligence on X", "M&A diligence", "evaluate this acquisition", "LOI to close", "review target financials", "acquisition checklist", "data room review", "QoE analysis".

This skill is for transactions in the $1M-$500M range. Above $500M the work requires a full investment bank + Big Four diligence team. Below $1M the work is lighter and this skill's depth is overkill.

## The six-pillar model

M&A diligence fails when teams drill deep on one pillar and skip another. Every deal must have all six checked before signing.

1. **Financial** — do the numbers tell the truth?
2. **Legal** — can the asset be transferred cleanly?
3. **Commercial** — will the revenue survive the transition?
4. **Operational** — can this business run post-close?
5. **Technical** — is the IP / tech stack / data actually what they claim?
6. **People** — will the team stay, and can the culture absorb?

---

## Pillar 1: Financial diligence (QoE-style)

**Goal:** validate reported EBITDA is a reliable proxy for cash generation. Targets often inflate adjusted EBITDA by 20-40% through aggressive add-backs.

### The QoE (quality of earnings) checklist

- [ ] **Revenue recognition policy**: ratable vs upfront? If ASC 606 changes ever happened mid-period, revenue may be double-counted.
- [ ] **Customer concentration**: top 10 customers as % of revenue. >30% from top 1 customer = red flag. >50% from top 10 = material concentration risk.
- [ ] **Gross margin by product/segment**: is the blended gross margin hiding one loss-making segment cross-subsidized by another?
- [ ] **Deferred revenue vs cash collections**: does deferred rev match cash in? Big gap = prebooked revenue with collectability issues.
- [ ] **Working capital normalization**: 3-month trailing average of working capital. If working capital has shrunk in the last quarter, seller is juicing the balance sheet for sale.
- [ ] **Add-back scrutiny** — go through each adjustment to adjusted EBITDA:
  - "One-time" legal fees that have recurred for 3 years = not one-time.
  - Owner compensation "normalization" only valid if owner won't be there post-close.
  - "Non-recurring" marketing spend that's actually a recurring cohort investment = not add-backable.
  - Rule of thumb: haircut announced adjustments by 20-40% unless you can verify each line.
- [ ] **Cash conversion**: EBITDA → operating cash flow conversion. A healthy business converts >75%. Below 50% is a red flag for either revenue-quality or working-capital issues.
- [ ] **CapEx normalization**: maintenance CapEx vs growth CapEx. Seller wants to book everything as growth; you want to haircut EBITDA by maintenance CapEx to get true free cash flow.
- [ ] **Debt-like items**: customer deposits, deferred revenue, pending litigation, deferred tax liability, capital leases. Subtract from enterprise value.
- [ ] **Quality of the finance function**: are statements prepared internally or by a Big Four firm? Are they audited, reviewed, or compiled? Compilation-only = do not trust numbers without QoE.

### The 3-statement build

Always build (or demand) a clean 3-statement model (P&L, BS, CF) with 36 months of monthly history + 24 months of forecast. Key ratios to track:
- Revenue growth rate (monthly, smoothed 3mo)
- Gross margin (by segment)
- Operating margin
- Days sales outstanding (DSO)
- Days payable outstanding (DPO)
- Cash conversion cycle
- EBITDA margin
- Free cash flow margin

### Typical financial red flags
- Revenue hockey-sticks in the 6 months before the sale (window-dressing).
- A sudden drop in CapEx 12 months before the sale (deferring investment for optics).
- Unusually low DSO or high DPO relative to industry (stretched working capital).
- Growing unearned revenue faster than recognized revenue (pulling forward bookings).
- Management bonuses paid out mid-year rather than Q4 (pulling forward expenses before the sale close).

---

## Pillar 2: Legal diligence

### The legal request list (provide to seller's counsel day 1)

1. **Corporate** — charter, bylaws, cap table, all share issuance documents, prior financing round docs, stockholder agreements, voting trusts.
2. **Material contracts** — all customer contracts > $100K ARR, all vendor contracts > $50K/yr, all leases, all IP licenses.
3. **Employment** — all employment agreements for employees earning > $150K, all IP assignment agreements, all consultant agreements, employee handbook, any litigation.
4. **IP** — patent filings, trademark registrations, copyright registrations, open-source license compliance report, trade-secret policies.
5. **Regulatory** — licenses, permits, compliance certifications (SOC 2, ISO, HIPAA, GDPR audit), government investigations, subpoenas.
6. **Litigation** — pending and threatened, including settled matters in the last 5 years.
7. **Tax** — federal/state/international tax returns (3 years), any tax audits or disputes, sales tax registration by state, nexus analysis.
8. **Insurance** — all policies (D&O, E&O, general liability, cyber) with claim history.

### Legal red flags by priority

- **Change-of-control clauses in material contracts**: if the top 5 customer contracts allow the customer to terminate on CoC, the acquisition may destroy half the revenue. Get written CoC waivers before signing the LOI, or build a consent covenant into the SPA.
- **IP assignment gaps**: every engineer / contractor must have signed an IP assignment covering work done on the company's codebase. A single un-assigned contributor can cloud title. Demand a clean IP assignment register.
- **Open source license compliance**: if the codebase includes AGPL or LGPL code in a closed-source product without compliance, this is a latent lawsuit. Run a composition scan.
- **Non-compete enforceability**: varies by state. California non-competes are generally void. Check whether founders' non-competes are enforceable in their state.
- **Co-sale and drag-along**: some minority shareholders may have veto or co-sale rights. Map the cap table table for any blocking minority.
- **Outstanding debt / capital structure**: personal guarantees, covenants that trip on CoC, prepayment penalties.
- **Pending litigation**: class actions against the industry (e.g., all fintechs sued for a specific pattern); data breach notification obligations; customer-lawsuit history.
- **Tax nexus**: a SaaS company selling to customers in 40 states without having registered sales tax in any of them has latent tax liability — potentially material.
- **Unpaid payroll / benefits**: 401(k) non-filings, unfiled W-2s, undisclosed deferred comp — all survive transaction.

---

## Pillar 3: Commercial diligence

**Goal:** understand whether customers will stick post-close.

### Revenue durability tests

- [ ] **Cohort analysis** — revenue retention by customer cohort. Gross retention (what share of Year-1 customers' ARR is still ARR in Year 2) and net retention (including expansion). Healthy SaaS: gross ≥85%, net ≥110%. Below 80% gross = leaky bucket; below 100% net = not really growing.
- [ ] **Customer interviews** — call 10-20 customers directly (with seller's permission, disguised as "product research"). Ask: Will you renew? Why did you buy? Is the CEO/founder the reason? Would you buy if the founder left?
- [ ] **Pipeline quality** — deals in the pipeline by stage. Verify top 10 pipeline deals independently — many "closing this quarter" deals are wishful.
- [ ] **Customer contract analysis**:
  - Auto-renewal vs manual-renewal terms
  - Change-of-control termination clauses
  - Most-favored-customer clauses (MFN) — could drag down your pricing later
  - Exclusivity provisions — may block you from serving competitors
- [ ] **Churn analysis** — why do customers leave? Common reasons indicate product issues; edge-case reasons indicate healthier churn.

### Competitive & market diligence
- TAM / SAM / SOM with actual bottoms-up numbers.
- Competitive landscape — map direct, indirect, and potential entrants.
- Category positioning — is the company #1, #2, or below? #3+ rarely survives category consolidation.
- Pricing power — have they raised prices in the last 3 years? By how much? What was the customer response?

---

## Pillar 4: Operational diligence

- [ ] **Org chart + headcount** — actual org structure, open recs, turnover in the last 12/24 months. Engineering regrettable attrition > 15%/yr is a culture red flag.
- [ ] **Process maturity** — are there documented runbooks, SOPs, onboarding guides? Or does the work live in the founder's head?
- [ ] **Vendor dependencies** — single-vendor supply risk, SaaS vendor concentration, contract renewal dates clustered in next 12 months.
- [ ] **Infrastructure** — cloud spend trajectory, AWS/GCP/Azure commitments, monitoring maturity, incident response history.
- [ ] **Customer support** — ticket volumes, response SLAs, CSAT, support-to-engineering escalation ratio.
- [ ] **Facilities / leases** — lease expirations, assignment rights, security deposits, CAM charges.
- [ ] **Integrations** — would post-close integration require replacing an ERP / CRM / HRIS? Budget for that.

---

## Pillar 5: Technical diligence (for SaaS / tech targets)

### Code & architecture
- [ ] Codebase size, language breakdown, age of oldest files, commit frequency.
- [ ] Test coverage (not just line coverage — branch coverage and critical-path coverage).
- [ ] CI/CD maturity: deployment frequency, mean time to recovery, change failure rate.
- [ ] Technical debt estimate: how many months of engineering to bring to a maintainable state?
- [ ] Architecture review: is the system monolith/microservices/hybrid? Scalability ceiling? Single points of failure?
- [ ] Security posture: penetration test results, SOC 2 report, vulnerability scan history, secrets hygiene.

### Data
- [ ] Data model and schemas — are they documented?
- [ ] Data quality audit — completeness, timeliness, accuracy.
- [ ] Data portability — can the data be migrated to the acquirer's stack without losing structure?
- [ ] GDPR / CCPA compliance: DSAR process, data-retention policies, cross-border data transfers.
- [ ] PII inventory: what PII is stored, where, and under what controls.

### Third-party dependencies
- [ ] SBOM (software bill of materials) for all production systems.
- [ ] License compliance: no AGPL/GPL contamination of closed-source products.
- [ ] Critical SaaS dependencies: what happens if Stripe / Auth0 / Twilio / Segment 2x their prices? Is there a migration path?
- [ ] API / service SLA history for critical integrations.

---

## Pillar 6: People diligence

- [ ] **Retention risk** — who absolutely must stay post-close? Build a retention package for each. Assume 30-50% attrition in the first 18 months without retention bonuses.
- [ ] **Founder handoff** — are founders sticking around? For how long? What's their post-close role and comp? Do they have a vesting cliff in retention comp?
- [ ] **Cultural fit** — interview 5-10 employees informally. "What would you miss if this company changed?" is the diagnostic question.
- [ ] **Comp equity** — are employees under-market? Above-market? If above-market, adjustment post-close will drive attrition.
- [ ] **DEI / compliance** — any discrimination / harassment complaints filed? Settled? Outstanding?
- [ ] **Benefits** — what benefits will the acquirer inherit or need to replace? Match / gap analysis.

---

## Procedure

1. **Start with the CIM and LOI**. Read the teaser, CIM, and LOI terms. Build a hypothesis about why the seller is selling and why the buyer is buying. Each pillar should falsify or confirm this hypothesis.

2. **Open the data room systematically**, pillar by pillar. Tag each document with which pillar it addresses. A document that crosses pillars (e.g., major customer contract = commercial + legal) gets tagged twice.

3. **Red-flag all items** to a centralized tracker in three categories:
   - **Deal breakers** — if true, do not close. Examples: material pending litigation, IP title issues, customer concentration > 50% in one account that has indicated churn risk.
   - **Price adjusters** — if true, renegotiate price or structure. Examples: EBITDA add-back haircut, working capital normalization, pending tax liability, retention bonus requirements.
   - **Post-close integration items** — manageable but material. Examples: tech debt requiring 6+ months of engineering, missing SOC 2, ERP migration.

4. **Build the working-capital peg** — the normalized working capital the target must deliver at close. Negotiating this avoids the seller draining cash before close.

5. **Build the purchase price adjustment mechanism** — how the final price moves between LOI and close based on WC, debt, cash, and any diligence findings.

6. **Plan the pre-close consent list** — third-party consents needed (customer CoC waivers, landlord consents, material vendor consents). Start these day 1; they take longer than any other workstream.

7. **Build the 100-day post-close plan** in parallel with diligence. Day-1 communications, day-30 quick wins, day-100 integration milestones.

8. **Write the diligence report** as a red-flag-indexed document: executive summary, each pillar with findings + severity + recommended action, consolidated list of deal-breakers / price-adjusters / integration items.

## Output format

```
# M&A Diligence Report: {target-company}
Acquirer: {buyer}
Deal: ${price} {cash|stock|mix}
Date: {date}
Recommended disposition: {PROCEED | RENEGOTIATE | WALK}

## Executive Summary
{5-8 sentences: what the business does, key hypothesis, top 3 findings, recommendation}

## Deal Breakers (must-resolve before close)
1. ...
2. ...

## Price Adjusters
| Finding | Pillar | $ Impact | Recommended Action |
|---|---|---|---|

## Integration Items (post-close)
...

## Pillar-by-Pillar Findings

### 1. Financial
- Normalized EBITDA: ${X} (vs announced ${Y}, haircut ${Z})
- Key add-back adjustments: ...
- Customer concentration: top 1 = X%, top 10 = Y%
- Cash conversion: X%
- Red flags: ...

### 2. Legal
- IP title: Clean | Defective (details)
- Material contracts with CoC termination: X
- Pending litigation: ...
- ...

### 3-6. {Commercial, Operational, Technical, People}
...

## Required Pre-Close Consents
- Customer: X contracts, Y already obtained
- Landlord: Z
- Vendor: ...

## 100-Day Post-Close Plan Preview
- Day 1: ...
- Day 30: ...
- Day 100: ...

## Open Questions
- ...
```

## Pitfalls
- Confirmation bias — the deal champion has already decided; diligence rubber-stamps. Assign an "anti-champion" to argue against every finding.
- QoE lite — using seller-prepared adjustments without verifying each add-back. Seller-announced EBITDA is almost never the real number.
- Customer interview skip — "we don't want to spook customers, we'll wait until after close." This has killed deals post-close when 2 of the top 5 customers churned.
- Technical diligence outsourced to non-technical buyers — an MBA cannot evaluate technical debt. Get a CTO-level reviewer.
- Conflating purchase price with enterprise value — always adjust for debt, cash, working capital, and deal-like items. The headline number is rarely the actual cost.
- Working-capital peg skipped — the seller drains $2M in working capital in the last 30 days before close, and the buyer doesn't notice because there's no peg in the SPA.
- Underestimating attrition — assume 30-50% voluntary attrition in first 18 months if the target was founder-led and the founder is exiting.
- Skipping SBOM / open-source composition — AGPL contamination has caused multi-million-dollar buy-side lawsuits.
- Ignoring sales tax nexus — a SaaS target selling to customers in 40 states without registering is a latent tax liability the buyer inherits.
- "We'll fix it in the SPA" — no, you'll fight about it in the SPA for weeks. Fix it in the LOI or walk away.

## Verification
- Every deal-breaker has evidence cited (document reference, page number, or interview date).
- Every price adjuster has a specific dollar impact calculation.
- Every red flag has a recommended mitigation or renegotiation ask.
- The 6-pillar coverage is complete — no skipped pillar.
- At least 10 customer interviews completed (for any target with >$1M revenue).
- IP title is independently confirmed (not just seller's assertion).
- Working-capital peg is explicitly defined.
- Integration plan exists before signing, not after.
