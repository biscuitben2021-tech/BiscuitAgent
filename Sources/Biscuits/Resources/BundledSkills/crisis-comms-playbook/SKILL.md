---
name: crisis-comms-playbook
description: Respond to a live corporate crisis — data breach, executive misconduct, product recall, outage, lawsuit, or viral backlash — with the first 2 hours, 24 hours, 72 hours, and 30-day playbook covering statement drafting, stakeholder sequencing, and legal coordination.
trust: curated
version: 1.0.0
categories: [communications, pr, legal, leadership]
---

# crisis-comms-playbook

## When to use
Invoke in a LIVE crisis or when preparing a tabletop exercise. Triggered by: "we just had a data breach", "our CEO is in the news", "there's a lawsuit announced against us", "we have an outage", "customers are calling this out on Twitter", "we need to respond to {incident}", "draft a crisis statement", "crisis comms plan".

This skill treats the first minutes as the single highest-leverage window — what you say (or don't say) in hour 1 defines the arc of the next 30 days. Wrong message in hour 1 = 6 months of damage. Right message in hour 1 = back to normal in 30 days.

## The six crisis archetypes

Diagnose the crisis type first. Each archetype has a different playbook. Do NOT apply a data-breach playbook to an executive misconduct crisis.

1. **Security / data breach** — unauthorized access to customer data. Clock: regulatory notification deadlines (GDPR 72h, state laws vary, HHS 60 days for HIPAA). Legal constraints dominate early.
2. **Product failure / recall** — product causes harm, service outage, safety issue. Clock: customer physical/financial damage compounds per hour. Engineering facts dominate.
3. **Executive misconduct** — criminal, harassment, financial impropriety by a named executive. Clock: board governance and personal legal exposure. Executives cannot speak for themselves.
4. **Financial / regulatory** — earnings miss, SEC inquiry, accounting restatement, lawsuit filed. Clock: market hours, disclosure rules (Reg FD, 8-K). Lawyer-driven.
5. **Viral / reputation** — social media pile-on, boycott, cancel campaign, employee leak. Clock: 24-48 hours before the news cycle forgets OR cements. Narrative dominates.
6. **Catastrophic / physical** — death, injury, major property damage caused by company. Clock: immediate grief response required; commercial messaging is inappropriate for 24-72 hours.

## The universal first-hour protocol

**Regardless of archetype, do these in the first 60 minutes. Do them in parallel if you have the people.**

### Minute 0-15: triage
- **Activate the crisis team.** Named roles: Incident Commander (usually CEO or COO), Comms Lead, Legal Lead, Technical Lead (if applicable), HR Lead (if personnel involved), Customer Lead.
- **Establish a single war-room channel** (Slack channel or Zoom). Cross-channel chat during a crisis causes 90% of leaks.
- **Stop all scheduled comms.** Pause marketing automation, pause social scheduling, pause CEO's speech at whatever event they're at. One wrong scheduled tweet amplifies the crisis 10x.
- **Log the timeline.** Every decision, discovery, and statement gets a timestamp. This log becomes the basis for regulatory response and any litigation.

### Minute 15-30: facts
- **Establish the facts.** What happened, when, who's affected, what we know vs what we don't know. Write this on a whiteboard (or equivalent).
- **Draw the blast radius.** Customers, employees, investors, regulators, media, partners, public. Who needs to know? Who needs to know in what order?
- **Identify what we DON'T know.** Crises are almost always communicated prematurely. The hardest skill is saying "we don't know yet" while still being active.

### Minute 30-45: stakeholder sequencing
- **Employees first.** If they learn about the crisis from Twitter, you've lost internal trust. A 2-sentence "here's what we know, more in 2 hours" Slack message beats a polished 4-hour delayed email.
- **Key customers second.** The 10 accounts you cannot lose. Personal calls from named executives.
- **Regulators third** (when legal mandates). Do not delay on regulatory clocks.
- **Investors fourth** (if public or material private round).
- **Media fifth.** Only once the above is handled. Do not respond to reporters before you've spoken to customers.
- **Public / social media last.** Proactive statement only when facts are firm enough to stand behind for 30 days.

### Minute 45-60: first statement
- **Draft the holding statement** — a 2-4 sentence public statement that acknowledges the situation, commits to updates, does NOT speculate, and does NOT assign blame (even to external attackers if it's a breach — investigation must finish first).
- **Legal reviews the holding statement.** Every word. "Sorry" can mean liability admission in some jurisdictions; "we regret" may be safer. "Accident" vs "incident" vs "event" have different legal weight.
- **Publish the holding statement** to the company's owned channels (site, social). Do NOT give exclusive first release to a single outlet.

## The holding statement formula

```
[Acknowledgment of the event]. [What we are doing right now].
[When the next update will be]. [How to reach us for questions].
```

**Example (data breach):**
> On {date}, we identified unauthorized access to a portion of our systems containing customer data. We are working with leading security firms and law enforcement to investigate the scope. We will provide an update within 24 hours. Customers with questions can reach us at {secure contact}.

**Example (executive misconduct):**
> We are aware of the allegations against {title, not name, if pre-termination}. We take these matters seriously and are conducting an independent investigation. We cannot comment on personnel matters while the investigation is ongoing. We will share findings as soon as we are able.

**Example (outage):**
> Our {product} has been degraded since {time UTC}. Our engineering team is investigating and we are providing live updates at {status page URL}. We will share a full post-incident review within 72 hours of resolution.

**Rules for the holding statement:**
- Under 60 words.
- No speculation about cause, blame, or impact.
- No timeline commitments you can't keep.
- One channel for updates — don't scatter.
- Named contact for questions (not a generic info@).
- Must be legally reviewed. No exceptions.

## The 24-hour window

### Goal: move from "holding" to "first substantive".

**What changes in 24 hours:**
- Internal all-hands explaining what's known, what's not, and what employees should and should not say externally.
- Second public statement: adds substantive detail, acknowledges impact, describes concrete remediation. Still does not speculate on unknowns.
- Direct communications to affected customers — email to all impacted; phone calls to top 10 accounts.
- Begin regulatory notifications on the legally required clock.
- Media: spokesperson (not CEO, usually) available for structured interviews with agreed ground rules.
- Monitor social media with a 15-minute refresh; do NOT respond to individual accusations; correct material factual errors only.

**Employee guidance template:**
```
Subject: {Crisis} — what you need to know, what to say

Team,

You'll have seen the news about {event}. Here's where we stand.

WHAT WE KNOW:
- ...
- ...

WHAT WE DON'T KNOW:
- ...
- ...

WHAT WE ARE DOING:
- ...

IF ASKED BY CUSTOMERS:
Please redirect to our public statement at {URL} and ask them to contact {channel}. Do not speculate or share internal details.

IF ASKED BY MEDIA:
Do not comment. Forward the request to press@{company}.

IF ASKED BY FAMILY / FRIENDS:
Say "I can't discuss internal matters, but here's our public statement: {URL}."

We will meet at {time} for a live all-hands Q&A. Bring every question.

{name, role}
```

## The 72-hour window

### Goal: establish the narrative.

In 72 hours, the news cycle has either forgotten you (good) or locked in a narrative frame (dangerous if you haven't shaped it).

- **CEO appears publicly** — at this point, the CEO must be visible. A letter on the site or LinkedIn, an interview with a neutral outlet, a customer webinar. Silence past 72 hours reads as guilt.
- **Remediation is announced with specifics** — not "we're taking steps" but "we're offering credit monitoring for 2 years to all affected customers, funded by X".
- **Accountability** — someone senior owns this publicly. Not throwing an employee under the bus; the CEO or C-level owns the outcome.
- **Independent verification** (where applicable) — third-party audit, external counsel investigation, regulator-approved consultant. Credibility is borrowed from an outside party.
- **Narrative positioning** — your ONE-line summary of the crisis. Every statement from now on ladders to this line. "This was a security failure and we've fixed the root cause by X." "This was a single actor's conduct and the organization has acted decisively." "This was an unexpected product failure and we're recalling 100% of affected units."

## The 30-day arc

### Goal: normalize.

**Week 1:** daily external updates on key channels. Proof of remediation, not promises.
**Week 2:** transition from daily updates to weekly. Host a Q&A webinar (customers) and a press roundtable (media).
**Week 3-4:** issue a formal post-mortem document (public or customer-only depending on sensitivity). Announce structural changes: new hire, new process, new investment, new policy.

**At 30 days**, measure:
- Customer churn attributable to the crisis
- Employee attrition (regretted)
- Media sentiment trend
- Search-result decay (has the crisis dropped from page 1 of Google?)
- Internal trust indicators (eNPS, leadership confidence survey)

If any of the above is still in crisis territory at 30 days, you have a *chronic* issue, not a crisis. Switch playbooks — chronic trust damage requires a reputation rebuild program over 6-18 months, not another statement.

## Per-archetype specifics

### Security / data breach
- **Notification clocks** — GDPR 72h (to supervisory authority) + without undue delay to data subjects; US state laws vary 30-90 days; HIPAA 60 days; SEC new rules 4 business days for material incidents.
- **What NOT to say early** — "a sophisticated attack", "state-sponsored", specific threat actor names — investigation rarely supports these in the first 72 hours.
- **Legally loaded words** — "breach" has specific regulatory meaning; "incident" is safer until confirmed; "unauthorized access" is factual.
- **Remediation offer** — credit monitoring minimum 12 months; 24 months is stronger; identity restoration services for highly sensitive data categories.

### Product failure / recall
- **Safety first** — if anyone could be physically harmed, the FIRST statement is about stopping use, not about the company's response.
- **Coordinated with regulator** — CPSC for consumer products, FDA for medical/food, NHTSA for autos, FAA for aviation. Do not announce before regulatory coordination unless the safety risk requires immediate public action.
- **Refund / replacement** — specify process, value, timeline. "Contact us" without a process is insulting.

### Executive misconduct
- **Separate person and role** — statements refer to "the executive" or the position until the person is no longer in role; named only after formal action.
- **Investigation by independent counsel** — not in-house. Board audit/compliance committee oversight, not management.
- **Do not disparage** — statements should be factual and forward-looking. Disparagement creates defamation and wrongful-termination exposure.
- **Chain of command** — interim leadership announced within 24 hours.

### Financial / regulatory
- **8-K filing** (US public) within 4 business days of a materially triggering event.
- **Reg FD** — any material non-public info must be disclosed broadly, not selectively.
- **Market-hours timing** — release after close of regular hours unless disclosure rules require sooner.
- **Conference call** — often required; scheduled with sufficient notice; Q&A moderated.

### Viral / social backlash
- **Do not engage individual attackers.** Every reply becomes content.
- **Monitor but don't respond in real time** to individual posts; respond in one consolidated public update.
- **Creator outreach** (if high-leverage critic is a creator) — private, respectful, inviting dialogue.
- **Amplify allies** — not manufactured ones; existing customers, partners, employees speaking organically.
- **Silence often wins** if the pile-on is factually unfounded; engagement can amplify. Judgment call with comms lead.

### Catastrophic / physical
- **Grief first.** Any mention of revenue, stock price, or commercial matters in the first 24 hours is a severe mistake.
- **Flowers / memorial / family support** — material, immediate, personally delivered by senior execs.
- **Independent safety review** — mandated visibility, not internal.
- **Moratorium on commercial announcements** — no product launches, no ads, no earnings promotion for 30-60 days depending on severity.

## What not to do (expensive lessons)

- **Do not have the CEO apologize on camera in the first 2 hours.** Unless you are 100% sure of facts. Apologies before facts become documentary evidence in future litigation.
- **Do not blame vendors / contractors / junior staff publicly.** This reads as throwing people under the bus and terrifies every other vendor/employee.
- **Do not promise timelines you can't hit.** "We will have a full investigation done in 48 hours" on a complex breach is impossible. Promise UPDATES at intervals, not completion.
- **Do not go silent.** The vacuum fills with worst-case narratives.
- **Do not respond to every social media critic.** Judging which to engage is a full-time role; have a comms professional doing it.
- **Do not share internal documents** that haven't been legally reviewed. A slack screenshot in a reporter's hand ends careers.
- **Do not let the CEO go off-script.** Tweets, hallway conversations with reporters, podcast appearances — freeze all non-script comms.
- **Do not conflate regulatory notification with public communication.** Regulators need specific detail; public statements need narrative arc. They are not the same content.
- **Do not backdate or revise published statements silently.** Keep a public revision log; readers will catch changes and the cover-up will be worse than the original issue.

## Procedure

1. Diagnose the archetype (1 of 6). State it explicitly.
2. Activate the crisis team and the war-room channel within 15 minutes.
3. Establish facts. Separate known from unknown on a board.
4. Sequence stakeholders: employees → customers → regulators → investors → media → public.
5. Draft the holding statement using the 4-part formula. Legal review mandatory.
6. Publish to owned channels; monitor reaction.
7. Set the 24-hour checkpoint. New substantive statement + internal all-hands + customer direct comms.
8. Set the 72-hour checkpoint. CEO visibility + remediation specifics + narrative lock.
9. Run the 30-day arc. Transition from daily → weekly cadence. Measure normalization.
10. Post-crisis review: what worked, what didn't, what structural changes are now required.

## Output format

When invoked during a live crisis, return:

```
# Crisis Response — {type}
Declared at: {timestamp}
Incident commander: {name}

## Archetype
{1 of 6} — because {evidence}

## Facts
Known:
- ...
Not known:
- ...

## Blast Radius
- Customers affected: {number / characterization}
- Employees affected: ...
- Regulators: {which ones have notification clocks}
- Investors: ...
- Media: ...

## First-hour Actions (CHECKLIST)
- [ ] Crisis team activated: {names}
- [ ] War-room channel: {link}
- [ ] Scheduled comms paused
- [ ] Timeline log started
- [ ] Holding statement drafted

## Holding Statement Draft
> {draft}
Legal review status: {pending | approved}

## Stakeholder Sequence (next 4 hours)
1. Employees — {channel, time}
2. Top 10 customers — {who calls whom}
3. Regulators — {agency, deadline}
...

## 24-hour Checkpoint Plan
...

## 72-hour Checkpoint Plan
...

## 30-Day Arc Preview
...

## Dos and Don'ts Specific to This Crisis
Do:
- ...
Don't:
- ...
```

## Pitfalls
- Treating a reputation crisis like a PR exercise. Law, HR, and comms must be co-equal.
- Letting the CEO speak before facts are solid. The CEO is the LAST person to speak, not the first, in most crises.
- Issuing a statement that reads as corporate. Real language, plain language, beats polished every time.
- Apologizing to avoid a news cycle — legal implications survive the cycle.
- Silent revisions to previous statements. Version publicly.
- Ignoring the internal audience. Your employees are your first line of defense OR your biggest leak source. Pick.
- Confusing crisis comms with damage control. Crisis comms tells the truth; damage control tries to hide it. The latter never survives the former.

## Verification
- [ ] Archetype correctly diagnosed.
- [ ] Crisis team named with role assignments.
- [ ] Facts separated from unknowns.
- [ ] Holding statement follows the 4-part formula, under 60 words, no speculation, legally reviewable.
- [ ] Stakeholder sequence correct (employees first unless extreme safety exception).
- [ ] Regulatory notification clocks identified by jurisdiction.
- [ ] 24-hour, 72-hour, 30-day plan scaffolded.
- [ ] Do-not-do list specific to this archetype included.
