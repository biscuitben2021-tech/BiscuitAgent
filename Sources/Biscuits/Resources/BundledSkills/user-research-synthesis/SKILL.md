---
name: user-research-synthesis
description: Turn a stack of interview notes into decisions your team can act on — affinity-map themes, quote-backed insights, ranked opportunities, and a research report executives actually read.
trust: curated
version: 1.0.0
categories: [research, product, ux]
---

# user-research-synthesis

## When to use
Invoke after conducting 5+ user interviews, after running a usability study, after fielding a survey with free-text responses, or when synthesizing a quarter's worth of customer feedback into actionable themes. Triggered by: "synthesize the interviews", "research synthesis", "what did we learn from user research", "write up the user study", "make sense of these interviews".

## Procedure

1. **Before synthesis — verify you have enough signal**:
   - Minimum 5 interviews for qualitative saturation in a single user segment (most patterns emerge by interview 5; rare ones need 8-10)
   - If you have ≤4 interviews, do more before synthesizing — you WILL over-fit patterns from a too-small sample
   - If interviews span multiple segments (ICs vs managers, SMB vs enterprise), synthesize each segment separately first; only later compare across
2. **Read EVERY transcript in one sitting**. No skimming. Note the vocabulary the user uses in their words, not yours. If five users say "this is annoying" about the same thing, "annoying" is the word that goes in your report — not your translation of it into "friction."
3. **Tag as you read — 4 tag types**:
   - **Observation**: something the user literally said or did (quoted verbatim)
   - **Behavior**: what they did, including what they tried and abandoned
   - **Need**: a job they were trying to get done
   - **Pain**: a frustration / blocker / workaround
   Each tag timestamps / sources back to the interview (e.g., "P3, 14:22").
4. **Affinity map — physical or in Miro/FigJam**. Take every tagged Post-It / card / row and cluster by similarity. The clusters name themselves — don't force-fit pre-existing categories (e.g., don't say "this goes in 'onboarding' because I was expecting onboarding issues"; let the clusters emerge from the data).
5. **Name the themes**. Each cluster becomes a theme. Write a theme name in the user's own words where possible:
   - Good: "I can't tell which version is the latest"
   - Bad: "Version control UX"
   The user's phrasing carries signal; your translation loses it.
6. **Count the theme — frequency + severity**:
   - Frequency: how many users mentioned it (4/6 = 67%)
   - Severity: how much pain when it happens (low / medium / high / blocking)
   - A theme mentioned by 2 of 6 users but rated blocking is more important than one mentioned by 5 of 6 at "mild annoyance" level
7. **Extract 2-3 verbatim quotes per theme**. One-sentence quotes in the user's voice. Attribution: "Participant 3, Head of Ops, 200-person SaaS." Quotes are what make research land with executives — abstracted insights slide off; quotes stick.
8. **Write each theme up in the same structure**:
   - Theme name (user's words)
   - One-sentence summary of the finding
   - Frequency (X of Y users)
   - Severity
   - 2-3 verbatim quotes
   - Observed behaviors / workarounds
   - Implication for the product (what this means for our roadmap / UX / positioning)
9. **From themes to opportunities — rank by impact × reach × feasibility**:
   - For each theme, name 1-3 candidate opportunities (features / UX fixes / content / changes)
   - Score each opportunity: Impact (if we do this, how much pain is removed? 1-5), Reach (what % of our users does this affect? 1-5), Feasibility (how hard is it? 1-5, inverted)
   - Rank opportunities by total score; focus exec conversation on the top 5
10. **Separate OBSERVATIONS from RECOMMENDATIONS**:
    - Observations ("Users don't notice the 'share' button") belong in the findings section
    - Recommendations ("Move share to the top right and increase contrast") belong in a separate section, clearly labeled
    - Mixing them tempts execs to reject observations because they disagree with recommendations
11. **Report structure — one-page summary + full findings**:
    - **Page 1 (exec summary)**: 3 bullet themes, 3 opportunities, 1 recommended next step. Stop there. If exec reads only page 1, they have enough.
    - **Pages 2-N**: full themes with quotes, participant details, methodology
    - **Appendix**: raw notes anonymized, video clips linked (consent permitting), interview guide used
12. **Socialize findings**:
    - Share-out to product + design + eng + leadership within 5 business days of last interview
    - Play 3-4 video clips (15-30 seconds each) — clips land harder than written quotes
    - Publish the report URL in a persistent location (not just Slack); future teams will reference it

## Pitfalls
- Forcing themes into your pre-existing mental model. Let the data speak first.
- Cherry-picking quotes that support what you hoped to find. Commit to mapping every finding, including ones that contradict.
- Single-interview insights reported as themes. "One user said..." is not a theme; it's an anecdote.
- Tiny sample sizes over-claimed. 4 interviews = qualitative patterns; 4 interviews ≠ "users want X."
- Confusing what users SAY with what users DO. They often disagree. Behaviors beat stated preferences.
- Research theater: a 40-page deck no one reads. 1-page summary or it doesn't exist.
- Skipping the quotes. Research without verbatim quotes is advocacy, not research.
- Writing the report in your language. "Users desire frictionless onboarding" — users never said "frictionless"; they said "it took me 20 minutes to figure out what to do first."
- Recommendations disguised as observations. Keep them separate.
- Shipping the synthesis without the team that will act on it in the room. Invite them to a 60-min share-out; ship slides as follow-up, not as substitute.

## Verification
- At least 5 interviews per segment synthesized.
- Every transcript read; tagging distributed across all 4 types (observation/behavior/need/pain).
- Themes named in users' words where possible.
- Every theme has 2-3 verbatim quotes with participant attribution.
- Opportunities ranked by Impact × Reach × Feasibility.
- Observations separated from recommendations.
- Exec summary on page 1; full detail in appendix.
- Report shared with the team that will act on it within 5 business days.

## Output format
```
# User Research Synthesis: <Study Name>

**Dates**: <start> - <end>
**Participants**: <N interviews, segment descriptors>
**Researcher(s)**: <>
**Method**: <semi-structured interviews / usability tests / diary study>

## Executive summary (page 1)
**Three themes:**
1. **<Theme in user's words>** — <frequency>, severity: <>
2. **<>** — <>
3. **<>** — <>

**Three opportunities, ranked:**
1. <Opportunity>: <Impact × Reach × Feasibility score>
2. <>
3. <>

**Recommended next step:** <one specific action with owner and deadline>

---

## Full findings

### Theme 1: <Name in user's words>
**Summary**: <one sentence>
**Frequency**: <X of N users>
**Severity**: <low / medium / high / blocking>

**Quotes:**
> "<verbatim>" — P3, <role>, <company sketch>
> "<verbatim>" — P5, <role>
> "<verbatim>" — P8, <role>

**Observed behaviors:**
- <specific behavior observed>
- <workaround observed>

**Implication:**
<what this means for the product, product positioning, or research direction>

### Theme 2: ...
### Theme 3: ...

## Opportunities
| # | Opportunity | Theme | Impact | Reach | Feasibility | Total |
|---|-------------|-------|--------|-------|-------------|-------|
| 1 | <>          | <>    | 5/5    | 4/5   | 3/5         | 12    |
| 2 | <>          | <>    | 4/5    | 5/5   | 2/5         | 11    |

## Observations vs recommendations
### Observations
- <>
- <>

### Recommendations (distinct from observations)
- <> — owner: <>
- <> — owner: <>

## Methodology
- Interview guide: <link>
- Recruiting criteria: <>
- Sample: <N, key demographics>
- Consent & anonymization: <>
- Tools used: <recording, transcription, affinity-mapping tool>

## Appendix
- Raw anonymized notes: <link>
- Selected video clips (consented): <links>
- Interview guide used: <link>
- Tagging rubric: <link>
```
