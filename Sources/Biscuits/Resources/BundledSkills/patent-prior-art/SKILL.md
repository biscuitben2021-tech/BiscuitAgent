---
name: patent-prior-art
description: Conduct a rigorous prior-art search before filing or challenging a patent — map the claim, search systematically across patents and non-patent literature, and document the art with enough specificity to withstand examiner scrutiny.
trust: curated
version: 1.0.0
categories: [legal, patents, research, ip]
---

# patent-prior-art

## When to use
Invoke when the user asks for a prior-art search, patentability analysis, freedom-to-operate (FTO) search, invalidity search, or IDS (information disclosure statement) preparation. Also applicable before filing a provisional, before asserting a patent, during IPR prep, and when evaluating a competitor's patent portfolio.

Not legal advice — use this skill to build the *factual foundation* a patent attorney will base their opinion on. Final patentability or invalidity determinations require a registered patent agent/attorney.

## The three searches — know which one you're running

Prior-art search is not one activity. There are three distinct searches, each with different goals and different tolerance for gaps:

1. **Patentability search** (pre-filing) — is my invention novel and non-obvious?
   - Goal: find the closest prior art before the examiner does.
   - Tolerance for gaps: moderate — if you miss art, examiner finds it during prosecution; costly but not fatal.
   - Scope: focus on claim elements that are likely to be disputed.

2. **Invalidity search** (post-grant, for challenge) — is an existing patent's claim actually novel?
   - Goal: find prior art that anticipates or renders obvious every element of the claim.
   - Tolerance for gaps: zero — a single missed reference is a dead challenge.
   - Scope: exhaustive; search every angle for the exact element combination.

3. **Freedom-to-operate (FTO)** — can we practice our invention without infringing existing patents?
   - Goal: find any unexpired patent whose claim reads on our commercial product.
   - Tolerance for gaps: low — missed patent = future lawsuit.
   - Scope: jurisdictional (focus on US, EP, CN, JP, KR — where the product ships); check every unexpired claim, not just independent ones.

**The three searches share methodology but differ in completeness. State which search you are running at the top of the output.**

## Step 1: Map the claims (the hardest and most-skipped step)

You cannot search for prior art until you have decomposed the claim into its elements. This is where 80% of searches fail — people search for "the invention" rather than the claim elements.

### Claim-chart template
For each independent claim, extract every element and limitation:

| Element # | Claim language | Synonyms / alternate phrasings | Functional description |
|---|---|---|---|
| [1a] | "a computer processor" | CPU, GPU, FPGA, ASIC, microcontroller, SoC | Executes instructions |
| [1b] | "memory operatively coupled to the processor" | RAM, flash, SSD, cache | Stores instructions/data, accessible by processor |
| [1c] | "wherein the processor is configured to..." | ... | ... |

### Key principle — search by function, not terminology

Inventors name their inventions with unique language. Prior art uses different language for the same concept. A claim about "a decentralized ledger with consensus" must be searched against "distributed database with BFT", "shared log with Paxos", "multi-master replication with voting", etc.

For each claim element, generate 5-10 alternate phrasings. Include:
- Technical synonyms (e.g., "machine learning model" = "neural network" = "statistical classifier" = "trained function approximator")
- Older terminology (e.g., "vector database" = "similarity index" = "nearest-neighbor datastore")
- Industry-specific vocabulary (e.g., financial "smart order routing" vs computer science "multi-path scheduling")
- Academic jargon (papers often use formal names different from commercial names)

## Step 2: Build the search taxonomy

Patents are classified by:
- **CPC (Cooperative Patent Classification)** — used by USPTO + EPO. Primary tool.
- **IPC (International Patent Classification)** — WIPO standard; less granular than CPC.
- **USPC** — legacy US system; still in USPTO databases.

### Finding the right CPC codes
1. Open a known close-art patent (e.g., one cited in a competitor's product page, or an obvious predecessor). Look at its CPC classifications. Follow the hierarchy.
2. Use the CPC hierarchy browser (USPTO has one free; Espacenet / Google Patents have CPC search).
3. Expand to sibling codes in the same subclass.
4. When in doubt, run a keyword search first, pull the top 20 results, and note their CPC codes. The most common CPC codes in that list become your primary taxonomy.

### Typical CPC patterns for common technologies
- Software / AI: G06F, G06N, G06Q
- ML/NN specifically: G06N3, G06N20
- Blockchain / distributed ledger: G06Q20/38, H04L9/32, G06Q30
- Storage: G06F3/06, G06F12, G06F16
- Networking: H04L
- Cryptography: H04L9, G09C
- Biotech / pharma: C12N, A61K, G16B

## Step 3: Execute the search — databases and query strategy

### Required databases (do not skip any)

**Patent databases:**
1. **USPTO PatFT + AppFT** — US granted + published applications. https://ppubs.uspto.gov/pubwebapp/external.html
2. **Google Patents** — full-text, cross-jurisdiction, with machine translations. https://patents.google.com (also their Big Query dataset for bulk analysis)
3. **Espacenet** — EPO patents + worldwide coverage + machine translation. https://worldwide.espacenet.com
4. **WIPO PatentScope** — PCT applications + national phase. https://patentscope.wipo.int
5. **For FTO only** — jurisdiction-specific offices for each relevant country (CNIPA for China, JPO for Japan, KIPO for Korea).

**Non-patent literature (NPL) — critical and frequently skipped:**
6. **IEEE Xplore** — computer science, electrical engineering conferences and journals.
7. **ACM Digital Library** — computer science.
8. **arXiv** — preprints in physics, math, CS, biology. Dated, so usable as prior art.
9. **Google Scholar** — broad citation graph, secondary searching.
10. **Semantic Scholar** — citation-graph navigation; excellent for forward-citation tree expansion.
11. **ResearchGate / Academia.edu** — unreferenced theses and working papers.
12. **GitHub + Wayback Machine** — commits before the priority date can be prior art. Check repo history.
13. **Standards bodies** — IETF RFCs, W3C, ISO, IEEE, 3GPP. RFCs and working drafts are frequently prior art.
14. **Vendor white papers via Wayback Machine** — was this product feature documented on the vendor's website before the priority date?
15. **Trade press archives** — The Register, Ars Technica, TechCrunch archives from the relevant era.

### Query construction

Construct a Boolean search per claim element group:
```
(element_1_phrase OR synonym_1 OR synonym_2)
  AND (element_2_phrase OR synonym_1 OR synonym_2)
  AND (element_3_phrase OR synonym_1 OR synonym_2)
```

Start with narrow (all elements) and broaden progressively (drop one element at a time). Record every query ran in the search log.

### The "one filter before the priority date" rule

Every search MUST include a date filter: `publication_date < priority_date - grace_period`. US grace period is 1 year pre-filing for inventor's own disclosures; for third-party disclosures, the priority date itself is the cutoff. Explicitly state the cutoff at the top of the search log.

### Citation tree expansion

For the top 5-10 most relevant references found:
1. **Backward citations** — what did this reference cite? Each is candidate prior art one layer older.
2. **Forward citations** — what later work cited this reference? Useful for context but rarely prior art (post-dates).
3. **Same-author/inventor other work** — inventors usually file clusters.
4. **Same-assignee other work** — companies file in families.

## Step 4: Read carefully and chart the art

For each candidate reference, build a claim chart:

| Claim element | Reference disclosure | Mapping quality |
|---|---|---|
| [1a] processor | Ref col 3, ln 5: "a microprocessor" | Direct |
| [1b] memory coupled to processor | Ref col 4, ln 12-15: "volatile RAM and non-volatile flash, both connected via memory bus" | Direct |
| [1c] configured to execute {X} | Ref col 6, ln 8: "executes routine" — does "routine" == "{X}"? | Arguable; note in notes |

### Mapping quality categories
- **Direct** — reference explicitly teaches this element with matching language.
- **Explicit (different language)** — reference teaches the element but uses different terminology; justify the mapping.
- **Inherent** — element is not expressly stated but necessarily present (e.g., a patent that teaches using SSL necessarily teaches use of a public-key cryptosystem).
- **Arguable** — a reasonable person could read it as present; note the argument.
- **Missing** — element is not present; reference is a partial teaching only.

**For anticipation (§102)**: single reference must teach every element directly.
**For obviousness (§103)**: combination of 2+ references must teach all elements, AND there must be a reason to combine. Always write out the "motivation to combine" argument explicitly.

## Step 5: Document the search log

The search log is the artifact the examiner, opposing counsel, or USPTO reviewer will see. It must withstand scrutiny.

### Search log format

```
# Prior Art Search Log
Invention: {title}
Priority date: {yyyy-mm-dd}
Search type: {Patentability | Invalidity | FTO}
Searcher: {name / role}
Date of search: {yyyy-mm-dd}

## Claim Elements (from Claim 1)
[Element chart]

## Classifications Searched
- CPC: G06F21/60, G06F21/62, H04L9/32
- IPC: G06F21/00
- USPC: 713/164

## Search Strings Executed
| # | Database | Query | Filters | Results | Date |
|---|---|---|---|---|---|
| 1 | USPTO | (processor AND memory AND ((access NEAR/5 control) OR permission)) | Pub before 2022-01-15 | 1,247 | 2026-04-24 |
| ... |

## References Reviewed (top N)
| Ref | Relevance | Elements taught | Mapping file |
|---|---|---|---|

## Conclusion
- Closest art: {reference}
- Element gap (if any): {which element is NOT in prior art}
- Recommendation: {novel; not novel; obvious in view of X+Y}
```

## Step 6: Specific context — what to do differently per search type

### Patentability search

- Focus: identify the closest art so claims can be drafted to distinguish.
- Do not stop at one good reference; find the 3 closest.
- When closest art teaches N-1 of N elements, that's the "feature to patent around".
- Draft claim-chart-style notes for the patent attorney.

### Invalidity search

- Focus: find art that teaches every element.
- If single reference has all elements, you have anticipation — done.
- If 2 references together have all elements, build the obviousness combination with explicit motivation to combine.
- Check references not cited by the examiner during prosecution — these are higher-value because the patent owner cannot argue the examiner already considered them.
- Cross-reference: was a specific prior-art reference in litigation before? Courts' claim constructions can bind re-interpretation.

### FTO search

- Focus: find unexpired patents with claims reading on the product.
- Read the INDEPENDENT CLAIMS first. Dependent claims narrow; independent claims are the lawsuit risk.
- For each candidate, claim-chart the product against the independent claims. If every element is present, you have a potential infringement and need a design-around or license.
- Map jurisdiction: a patent expires 20 years from earliest non-provisional filing. Check expiration dates — expired patents are not an FTO risk.
- Check for continuations/divisionals of close art: parent may be expired, but a continuation may still be live with different claims.

## Pitfalls

- **Searching the invention, not the claims.** A claim with 7 elements requires searching for combinations that teach all 7. An invention description is a narrative; prior art is element-by-element.
- **Missing non-patent literature.** 30-40% of invalidating prior art is NPL (papers, RFCs, GitHub commits, conference talks, blog posts). Skipping NPL is malpractice.
- **Skipping translations.** A Chinese, Japanese, or Korean patent with machine translation can be decisive. Espacenet and Google Patents both provide machine translation. Do not exclude non-English art.
- **Using one database.** USPTO misses Japanese patents; Google Patents ranking favors English; Espacenet search syntax is arcane. Use all four major databases.
- **Stopping at the first relevant hit.** The search continues until you are confident no CLOSER art exists. If your best reference maps to 6 of 7 elements, search again with the missing element as the focus.
- **Ignoring the grace period.** Inventor's own disclosures ≤1 year before US filing are not prior art for that application. But these ARE prior art for OTHERS' applications.
- **Forward citations as prior art.** Forward citations post-date the priority date. They're useful for context but cannot invalidate.
- **Ignoring claim construction disputes.** A term like "substantially" or "about" has specific interpretation. Search both broad and narrow constructions.
- **Generic keyword searches.** "Machine learning" returns 500K patents; "machine learning AND contrastive AND triplet AND loss AND image" returns 50. Be specific.
- **Not recording negative searches.** "We searched X and found nothing" is a result. Record queries that returned zero or that were explored and abandoned.
- **Searching only English.** Some of the most aggressive prior-art filers are in Japan (electronics), Korea (displays, mobile), Germany (automotive, manufacturing), and China (increasingly across all tech).

## Verification before delivering

- [ ] Every claim element has been decomposed into searchable terms with synonyms.
- [ ] CPC + IPC codes identified from a seed reference (not just generic).
- [ ] Minimum 4 patent databases searched: USPTO, Google Patents, Espacenet, WIPO.
- [ ] Minimum 5 NPL databases searched.
- [ ] All search queries, filters, dates, and result counts logged.
- [ ] Top 10 references reviewed with element-by-element claim chart.
- [ ] Conclusion explicitly states which elements are / are not found in prior art.
- [ ] Date filter applied correctly (priority date or priority - grace period).
- [ ] For FTO: jurisdictional coverage (US, EP, CN, JP, KR at minimum) checked.
- [ ] For invalidity: references NOT cited during prosecution are flagged as higher-value.
- [ ] For patentability: draft claim-around suggestions if close art is found.

## Output format

```
# Prior Art Search — {invention name}
Type: {Patentability | Invalidity | FTO}
Priority date: {date}
Jurisdictions: {US, EP, CN, JP, KR} (FTO only)
Searcher: {name}
Date completed: {date}

## Executive Summary
{Recommendation in 2-3 sentences: novel / anticipated by X / obvious in view of X+Y / FTO clear / FTO risk on patent Z}

## Claim Element Chart
{decomposition}

## Closest References
1. **{patent # or paper citation}** — {one-line disclosure}
   - Teaches elements: [1a], [1b], [1c]
   - Missing: [1d] (could be argued via combination with Ref 2)
2. ...

## Full References Table
{all references reviewed, with mapping summary}

## Search Log
{all queries in table form}

## Known Unknowns
- {e.g., "did not access {specific-database}", "Japanese patents before 1993 only in paper form"}

## Recommendation
{specific next steps}
```
