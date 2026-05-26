---
name: adr-decision-record
description: Write Architectural Decision Records (ADRs) that capture the decision, the forces, and the consequences — future-you will thank present-you.
trust: curated
version: 1.0.0
categories: [engineering, writing, architecture]
---

# adr-decision-record

## When to use
Invoked when the user asks to document an architectural decision, record a "why did we pick X" choice, or backfill reasoning for an already-shipped system. Triggered by phrases: "write an ADR", "decision record", "architectural decision", "document why we chose", "Michael Nygard ADR", "log this decision".

## Procedure

1. **Confirm the decision is ADR-worthy.** ADRs capture decisions that are: (a) architecturally significant (touches 2+ components OR constrains future choices), (b) contested (there were real alternatives), and (c) costly to reverse. Library choices, naming conventions, and formatting rules do NOT get ADRs.
2. **Number sequentially, never reuse.** `ADR-001`, `ADR-002`, ... — numbers are permanent, even for superseded records. Folder convention: `docs/adr/NNNN-short-title.md`.
3. **Title is a noun phrase, not a command.** "Use PostgreSQL for event store" not "Choose PostgreSQL". The ADR is a record of a decision, not the decision itself.
4. **Status lifecycle.** `Proposed → Accepted → (Deprecated | Superseded by ADR-NNN)`. Never delete an ADR; supersede it. The supersessor ADR links back.
5. **Context section.** Describe the forces in play at the time of the decision. This is the most-quoted section years later. Include: business pressure, team composition, known constraints, existing tech, what we don't yet know. Write in past tense.
6. **Decision section.** One paragraph, imperative voice. "We will use X." No hedging.
7. **Consequences section — three subsections.** Positive (what we gain), Negative (what we give up), Neutral (what changes). Every ADR has tradeoffs. Writers who only list positives are signaling they haven't thought about it.
8. **Alternatives considered.** For each rejected alternative: one sentence describing it, one sentence on why it was rejected. If the rejected alternative becomes relevant later, the supersessor ADR will want this context.
9. **Date with timezone.** Day the decision was accepted. ADRs are historical records; exact dates matter.
10. **References.** Link to RFCs, PRDs, issues, and prior art. ADR is a decision record, not a research paper — the research lives elsewhere.
11. **Immutable after acceptance.** Once `Accepted`, the ADR content is frozen. Errors get an errata note at the bottom. Changes get a new ADR that supersedes.
12. **Keep it short.** Michael Nygard's template (the canonical ADR) fits on one screen. If yours doesn't, cut. Long ADRs are unread ADRs.

## Pitfalls
- **ADRs written after the fact without capturing real forces.** "We chose X because it's good" is useless. The value is the context — what pressure forced this decision now?
- **ADR sprawl.** Teams writing ADRs for every library import produce noise that buries the architecturally-significant ones. Use the three criteria (significant + contested + costly) as a gate.
- **Mutable ADRs.** Editing an accepted ADR to reflect new learnings corrupts the historical record. Supersede instead.
- **Missing negative consequences.** If you can't articulate what you give up, you didn't make a decision — you guessed.
- **ADRs without numbers.** Unnumbered ADRs become impossible to reference in code comments, commit messages, and other ADRs.
- **ADR as specification.** ADRs record why, not how. Implementation details belong in the RFC or the code.

## Verification
- The decision is architecturally significant, contested, and costly to reverse.
- Title is a noun phrase.
- Status is one of: Proposed / Accepted / Deprecated / Superseded by ADR-N.
- Context section describes forces in past tense.
- Decision section is one imperative sentence.
- Consequences has Positive, Negative, AND Neutral subsections.
- Alternatives considered lists each with rejection reason.
- Date includes timezone.
- Full record fits on one screen.

## Output format
Markdown with sections: Number + Title, Status, Context, Decision, Consequences (Positive / Negative / Neutral), Alternatives Considered, Date, References. Filename: `NNNN-short-kebab-title.md`.
