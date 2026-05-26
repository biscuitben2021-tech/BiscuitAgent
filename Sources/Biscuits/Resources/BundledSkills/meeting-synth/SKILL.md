---
name: meeting-synth
description: Turn raw meeting transcripts or notes into decisions, action items with owners, and an auditable summary — with nothing fabricated.
trust: curated
version: 1.0.0
categories: [productivity, writing, communication]
---

# meeting-synth

## When to use
Invoke when the user provides a meeting transcript, recording text, bullet notes, or asks to "summarise this meeting", "pull out action items", "what did we decide", "write up the standup", "convert this call to notes". Works from raw transcript, Otter/Fathom/Granola exports, or hand-typed bullets.

## Procedure

1. **Confirm the input type in one line.** Verbatim transcript (lots of filler, timestamps) vs. cleaned notes vs. bullet dump. The summarization approach differs: transcripts need heavy compression, notes need restructuring, bullets need gap-filling via explicit questions back to the user.
2. **Identify the participants and chair.** From the transcript, list who spoke. If only initials are present, ask once — don't guess. The chair (or loudest speaker) is usually the decision-maker; tag their positions separately.
3. **Scan for 4 signal types in one pass.**
   - **Decisions:** statements of the form "we'll do X", "let's go with Y", "agreed that Z". Past-tense "we're doing X" counts too.
   - **Action items:** who owes what by when. If the "when" is missing, mark `DUE: unspecified` — never invent a date.
   - **Blockers / open questions:** things raised but not resolved.
   - **Risks / concerns:** hedges and objections, even if overruled. These are the future "I told you so" and must not be silently dropped.
4. **Attribute every action item to a named person.** "Someone should follow up" is not an action item — it's a rhetorical question. If ownership is genuinely ambiguous in the transcript, list it under "needs owner" and flag it to the user.
5. **Record the dissent.** If two people disagreed and one was overruled, capture that. "Decision X, over objections from Y on grounds of Z" is a more useful artifact than "Decision X" — future meetings routinely relitigate the objection, and the record saves the team an hour.
6. **Do not fabricate.** If the transcript says "we should probably look into that," do NOT render it as "Alex to investigate <thing>." Either it was an action item (someone took ownership) or it wasn't. "Probably" + unnamed owner = parking lot item, not action.
7. **Compress redundancy, preserve specifics.** Numbers, dates, names, versions, costs, URLs — carried through verbatim. Everything else gets compressed. A 90-minute meeting should fit in one page.
8. **Separate what was decided from what was discussed.** "Discussed" is long and mostly irrelevant; "Decided" is short and load-bearing. Put decisions at the top.
9. **Flag gaps for the user.** If the transcript clearly references a document/link/number that was shown on screen but not spoken, note: "mentioned: <artifact> — ask participants for the link." Don't pretend the summary is complete when it isn't.
10. **Output in send-ready form.** Most meeting notes are emailed or Slacked within the hour. Produce the artifact ready to paste — not a draft requiring cleanup.

## Pitfalls
- Inventing action items for passive verbs ("we should" is not an assignment).
- Losing the dissenting voice. A decision without its dissent is brittle.
- Timestamps as pseudo-structure. Don't bullet every 2-minute segment; bullet by topic.
- Mis-attributing quotes. If you can't tell who said something, write "one participant" — never guess a name.
- Overloading one person as owner for everything they said. Speaking about X doesn't mean owning X.
- Summarizing tone. "Intense discussion" is fluff; either it led to a decision or it didn't.
- Turning a 2-person 10-minute call into a 3-page document. Match artifact weight to meeting weight.

## Verification
- Every action item has `[OWNER]` and either `[DUE: <date>]` or `[DUE: unspecified]`.
- Decisions section contains only declarative past-tense statements with the decision-maker attributed where known.
- No fabricated names, dates, numbers, or URLs.
- "Open questions" section is non-empty (if it is, either the meeting had no ambiguity — rare — or you missed the hedges).
- Total length scales with meeting length: ~1 bullet per decision, ~1 line per action, total ≤ 1 page for <=60min meetings.
- Any transcript-referenced artifact not captured (e.g. "as shown in the slide") is explicitly flagged under "Missing artifacts".

## Output format
```
# <Meeting title> — <YYYY-MM-DD>
**Participants:** <names / initials>
**Duration:** <minutes>
**Chair / driver:** <name or "not specified">

## Decisions
- **<Decision 1>** — per <name>. Rationale: <one line>. Dissent: <name raised <concern>, overruled / deferred>.
- **<Decision 2>** — ...

## Action Items
- [ ] **<name>** — <action> [DUE: <date or "unspecified">]
- [ ] **<name>** — ...

## Needs Owner
- <action that was agreed but not assigned — ask participants>

## Open Questions / Blockers
- <question that was raised but not resolved>

## Discussion Highlights (compressed)
- <topic>: <1-2 sentence compression retaining numbers/names>
- ...

## Risks & Concerns Raised
- <concern> — raised by <name>; <status: mitigated / noted / unresolved>

## Missing Artifacts
- <thing the transcript references but wasn't captured — ask participants>

---
_Generated from <source type>. Flagged items above need confirmation._
```
