---
name: conference-talk-prep
description: Build a conference talk that earns the applause — one memorable idea, a narrative arc, concrete examples, and a rehearsal protocol that catches the mistakes.
trust: curated
version: 1.0.0
categories: [speaking, writing, communication]
---

# conference-talk-prep

## When to use
Invoke when someone has a talk accepted (conference, internal all-hands, user group, podcast-as-talk), or is preparing a CFP submission. Triggered by: "talk prep", "conference talk", "I'm giving a keynote", "help with my slides", "CFP for <conference>", "practice my talk".

## Procedure

1. **Find the ONE idea**. Before outlining anything, finish: "If the audience remembers only one sentence from my talk, it is ____." Bad: "AI is changing software engineering." Good: "The agent that makes the fewest tool calls almost always wins — here's why." Specificity wins. If you can't find one sentence, you're not ready.
2. **Pick a shape — classic narrative shapes that work**:
   - **Problem → Insight → Solution**. Open with a problem the audience shares. State your insight. Walk through the solution.
   - **Before / After**. Here's how we did it before. Here's what broke. Here's what we changed. Here's what it looks like now.
   - **The myth / the truth**. State the myth everyone believes. Demolish it with evidence. Offer the replacement.
   - **The journey**. We started with X, failed at Y, learned Z. Personal and honest; hardest to pull off without ego.
3. **Structure by TIME, not slide count**:
   - 30-min talk = ~3,500 words of narration
   - Hook: 30-90 seconds
   - Body: 3-5 sections, each a smaller version of the arc
   - Close: 60-90 seconds, restate the ONE idea
   - Q&A: reserved, NOT baked into your time (organizers will tell you)
4. **Write the opening 60 seconds on paper**. Not in slides. Not in bullets. Full sentences, read aloud. This is the part everyone will either tune in for or tune out at. It must:
   - Name the audience's existing belief/feeling/frustration in their words
   - Promise the shift this talk will make in their thinking
   - NOT start with "Hi, I'm X from Y. Today I'm going to talk about Z. Let's dive in." — every talk starts this way; your talk stands out by not doing this.
5. **Build slides LAST**. Outline and script first. The slide is a visual aid for ONE idea; if a slide has 40 words, it's a handout, not a slide.
   - Headline slide: ≤10 words, no period
   - Content slide: one image / chart / concept, ≤15 words of text
   - Code slide: only if you can defend every line live; font ≥24pt; syntax highlighting; one idea per slide
   - NEVER read your slides aloud. The audience can read faster than you can talk.
6. **Concrete examples at every transition**. Every abstract claim needs a story. "We found this scales well" is weaker than "One of our customers sent 40M requests through it on Black Friday; here's the latency chart." Specifics persuade; generalities don't.
7. **Rehearse at least 4 times, with at least one in front of a real human**:
   - Rehearsal 1: alone, seated, reading. Time it.
   - Rehearsal 2: alone, standing, with slides advanced. Time it. Cut 20%.
   - Rehearsal 3: to one friend, no interruptions. Ask them afterward: "What was the one idea?" If they can't say, you haven't nailed it.
   - Rehearsal 4: to 3+ humans if possible, full production (clicker, screen, mic). Record the video; watch it once.
8. **Memorize the opening and the closing, wing the middle**. Memorized middles sound robotic; spontaneous middles are more alive. But stumble-free opens and closes make or break the impression.
9. **Handle the demo**. Either (a) don't live-demo, use a polished recording; or (b) rehearse the live demo 10+ times with backup recordings queued. "I know this was working 5 minutes ago" is the speaker's kiss of death.
10. **Prep the 3 most likely questions**. "How do you handle X?" "What about Y?" "Have you tried Z?" Pre-scripted 30-second answers. For tough questions you don't know: "I don't know — do you have a take?" is a totally valid answer.
11. **Logistics day-of**:
   - Arrive early; test YOUR laptop on THEIR projector 30+ minutes before
   - Adapter for HDMI / USB-C / VGA in your bag
   - Clicker with extra batteries (or borrow the conference's)
   - Wired backup if wi-fi is slow
   - Water on stage, phone in flight mode
   - Know where the clock is and how much time remains
12. **Post-talk assets**: post the slides within 24 hours (slideshare/Speaker Deck/blog). Tweet the one-sentence takeaway. Write a 500-word blog post so the talk lives beyond the stage.

## Pitfalls
- Too many ideas. A talk trying to land five ideas lands zero. One big idea, three supporting examples.
- Reading the slides. Audience can read. If your slides are your script, either trust your slides (and say less) or trust yourself (and use fewer slides).
- Live demos without backup. Wi-fi dies, laptops sleep, auth tokens expire. Always a recorded backup.
- Inside-baseball jargon. Even a technical audience has a wide range; define terms once, plainly.
- Generic corporate intro slide ("At Acme we do..."). No one came for your company's marketing. Dive into the idea.
- Running over time. Organizers will be upset; the audience remembers you went long. Practice cutting 10%; aim to finish 1-2 minutes early.
- Apologizing for nerves / tech issues / being first after lunch. Every apology lowers the audience's trust. Power through.
- Treating Q&A as afterthought. Script the 3 hardest questions. Know what you'd say.
- Bragging framing: "We built the fastest X in the world." Audience tunes out instantly. Show evidence, let them conclude.

## Verification
- The one-sentence takeaway is named in the opening and restated in the closing.
- Slide count ≈ time/minute (one slide per minute is a sane default).
- Every abstract claim has a concrete example.
- Live demo has a recorded backup.
- Total time ≤ time slot minus 2 minutes.
- A test audience member can articulate the ONE idea in their words after a dry run.

## Output format
```
# Talk Plan: <Title>
Venue: <conference>, Date: <>, Length: <N min + Q&A>
One-sentence takeaway: "<>"
Shape: Problem → Insight → Solution  |  Before/After  |  Myth/Truth  |  Journey

## Opening (~60s)
<full script, not bullets>

## Section 1: <heading> (~Xm)
- Claim: <>
- Example: <>
- Transition: <>

## Section 2: ... 
## Section 3: ...

## Closing (~90s)
<full script restating the one-sentence takeaway>

## Slides
1. Title: <≤10 words>
2. <content>
3. <content>
...
(N slides total for N minutes)

## Demo plan (if any)
- Pre-staged: <>
- Live portion: <>
- Backup recording: <path>

## Rehearsal log
- [ ] Solo seated — time: __
- [ ] Solo standing — time: __  (cut: __)
- [ ] One-person dry run — feedback: __
- [ ] Final rehearsal with recording

## Q&A anticipated
1. Q: <>
   A: <>
2. Q: <>
   A: <>
3. Q: <>
   A: <>

## Day-of checklist
- [ ] Adapter
- [ ] Clicker + batteries
- [ ] Water
- [ ] Phone on flight mode
- [ ] Slides uploaded to backup drive
- [ ] 30-min early projector test
```
