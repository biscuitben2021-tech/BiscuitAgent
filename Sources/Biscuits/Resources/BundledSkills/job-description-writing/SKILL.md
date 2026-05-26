---
name: job-description-writing
description: Write a job description that attracts the right candidates and repels the wrong ones — not a wishlist, a contract between the role and the hire.
trust: curated
version: 1.0.0
categories: [hiring, writing, management]
---

# job-description-writing

## When to use
Invoke before posting any role, or when retooling a role that isn't producing good candidates. Triggered by: "write a JD", "job posting", "we're hiring for X", "this role isn't attracting applicants", "rewrite this JD".

## Procedure

1. **Start from the outcome, not the title**. Before writing a single bullet, answer in one paragraph: "Six months from now, this person will have shipped ____ and the team will be ____ because of them." The JD is a reverse-engineered plan to hire the person who can produce that outcome.
2. **Decide the level honestly**. IC level or manager track? Senior / staff / principal? Don't inflate — a "Staff Engineer" posting gets senior-engineer candidates who think the bar is lower than it is, and the real staff candidates ignore it. Also don't deflate — hiding a staff-level role as "senior" because budget says so just means you'll lose the candidate at the offer.
3. **Write the top paragraph for the candidate, not HR**. First sentence answers "why would I leave my current job for this?" — name the problem they'll solve, not the company's funding round. Second sentence answers "what will I be doing Tuesday morning?". No boilerplate about "world-class team" or "mission-driven." Every company says that; it's noise.
4. **Responsibilities — 5-7 bullets, each concrete**. Good: "Design and ship the payment retry system that recovers ~$4M/yr currently lost to transient card failures." Bad: "Work cross-functionally to drive innovation." If the bullet could describe 100 other jobs, cut it.
5. **Qualifications — split MUST-have from NICE-to-have, and keep must-have under 5**. Every must-have filters out candidates. Each one that is actually a nice-to-have costs you qualified applicants, especially underrepresented ones who self-filter more aggressively. Rule: if you'd hire a candidate who lacked this qualification but had everything else, it's a nice-to-have.
6. **Kill years-of-experience proxies when a direct measure works**. "5+ years Python" lets through a coder who wrote Python poorly for 5 years and rejects a fast learner with 2 strong years. Better: "Has shipped a production Python service handling >1k QPS, and can walk through the perf tuning that got it there." Use years only when clock time genuinely matters (e.g., "led a team of 5+ for 3+ years" for a senior manager role).
7. **State the comp band**. Role without salary range is: (a) illegal in several US jurisdictions now (CA, CO, NY, WA), (b) signals you're going to lowball, (c) produces misaligned interviews. "$180K-$240K base, 0.05-0.15% equity, SF/NYC tier" is trustworthy. "Competitive" is not.
8. **Be explicit about location and remote policy**. Not "remote-friendly" — "remote within US timezones, required overlap with 10am-2pm PT, two team offsites per year." Ambiguity costs you candidates who need to know.
9. **Show the hiring process**. "4 interview rounds: (1) 30-min recruiter, (2) 60-min hiring manager, (3) 90-min technical pairing with real code, (4) 2-hr final loop. 10 business days end-to-end." Candidates comparing offers pick the process they trust.
10. **Add a "who you'd be joining" paragraph**. Team size, who the role reports to (by title), who reports to them. Not names — titles. Candidates need to picture their org chart.
11. **Sanity-check against the last 3 people you hired into similar roles**. Would this JD have attracted them? Would it have filtered them? If your best engineer would be rejected by your must-have list, fix the list.
12. **Inclusive language check**. Swap "ninja/rockstar/hacker" for precise role descriptors. "Aggressive" → "decisive." "Strong" → specific skill. Gender-decoder tools (or equivalent) have measurable effect on applicant diversity.

## Pitfalls
- Copying a JD from a competitor. Their role isn't your role; you'll get candidates optimized for the other company.
- 20 bullets of responsibilities. Candidates read the first 5 and skim the rest. Pick the 5 that matter.
- Laundry-list tech stack ("Python, Go, Rust, Kubernetes, Terraform, React, Vue, Postgres, Cassandra..."). This describes an intern who hasn't committed to anything. Real senior engineers have chosen a stack; list the one your team actually uses.
- Hidden "culture fit" filters. Either articulate the actual values you'll interview against, or don't pretend culture fit is a filter.
- No comp band. You'll spend 4 rounds of interviews finding out you're $40K apart.
- "Must have X years in our specific industry." Often hides a real need ("regulated domain familiarity") behind a superficial one. Ask for the underlying skill, not the industry check.
- "Bonus points for open source." Without saying what that actually means to the role, this is noise.

## Verification
- Must-have list has ≤5 items, each of which is disqualifying if absent.
- Comp range is stated.
- Remote/location expectation is explicit.
- The top paragraph tells the candidate WHY to take this role, not why your company is great.
- A fictional strong candidate from your last 3 hires would pass the must-have list.
- No ninja / rockstar / guru.
- Process (rounds, duration, timeline) is stated.

## Output format
```
# <Role Title> — <Team>, <Location / Remote policy>

## The role
<One paragraph: what they'll ship, why it matters, what Tuesday morning looks like.>

## What you'll do
- <5-7 concrete bullets. Each names a real outcome.>

## Required (must-have)
- <≤5 items. Each is disqualifying if absent.>

## Nice-to-have
- <any number; these are tiebreakers>

## Compensation
- Base: $X–$Y (band: <level>)
- Equity: A%–B% (or dollar value)
- Benefits summary

## The team
<Team size, who you'd report to by title, sibling roles.>

## How we'll interview
1. <Round 1 description, duration>
2. <Round 2 ...>
...
Total timeline: N business days.

## How to apply
<Concrete next step. Not "fill out our 200-field ATS form" — where do they send a résumé?>
```
