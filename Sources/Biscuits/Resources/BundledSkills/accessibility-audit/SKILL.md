---
name: accessibility-audit
description: Audit a web/mobile UI for WCAG 2.2 AA compliance with keyboard, screen-reader, color-contrast, and cognitive-load checks that produce fix-grade tickets.
trust: curated
version: 1.0.0
categories: [frontend, accessibility, quality]
---

# accessibility-audit

## When to use
Invoke when the user says "accessibility audit", "a11y review", "WCAG check", "screen-reader test", "make this accessible", "contrast issue", "keyboard trap", "ADA compliance", "section 508", "VPAT prep". Use before any marketing push that will drive regulated-sector traffic (education, government, healthcare, banking), or when there is any user complaint about unusable UI for assistive-tech users.

## Procedure

1. **Audit the flow, not the page.** A "Settings" page might pass every automated check, but if the user can't REACH it via keyboard from the home screen, the feature is inaccessible. Walk the 3-5 most critical user journeys (sign-up, primary task, checkout, settings, logout). Each journey is the unit of audit. A page that scores 100 on aXe can still fail a journey.
2. **Use axe-core / pa11y / Lighthouse for AUTOMATION — but never stop there.** Automated tools catch ~30-40% of WCAG issues. The rest (focus order, meaningful labels, ARIA misuse, cognitive load, keyboard trap depth) require manual testing. Treat automated results as a STARTING FLOOR, not a passing grade.
3. **Keyboard-only pass.** Unplug the mouse. Tab through each journey. What you're checking: (a) every interactive element is focusable, (b) focus order matches visual order, (c) focus is VISIBLE at all times — no `outline: none` without a replacement ring, (d) there's no keyboard trap (you can always tab out), (e) modals trap focus within the modal (but ESC closes them), (f) skip-link exists and works. Note every friction point as a ticket.
4. **Screen-reader pass.** Use VoiceOver on Mac (⌘F5), NVDA on Windows (free), TalkBack on Android, VoiceOver on iOS. DO NOT rely solely on the browser's built-in DevTools accessibility tree — it misses issues a real SR exposes. What you're checking: (a) landmarks announce correctly (header/nav/main/footer), (b) headings create a sensible outline (h1 → h2 → h3, no skipping), (c) every form input has an associated label, (d) every button has an accessible name (not "click here"), (e) every image has alt text OR is marked decorative, (f) dynamic updates announce via ARIA live regions where appropriate, (g) state changes (expanded/collapsed, selected/unselected) announce.
5. **Contrast pass.** Use a contrast-ratio tool against the design system's color tokens, not one-off pages. WCAG AA: 4.5:1 for normal text, 3:1 for large text (≥18pt or ≥14pt bold), 3:1 for UI components and graphical objects. Check ALL states: default, hover, focus, disabled, error, in light/dark themes. "Disabled" buttons are still often tested against contrast rules in legal audits — do not pass them off as exempt.
6. **Zoom / reflow pass.** Zoom the page to 200% and 400% in the browser. At 400%, content should reflow — no horizontal scroll, no overlap, no cut-off controls, no lost functionality. Users with low vision routinely run at 200-400%. A design that breaks at zoom is a design that excluded them.
7. **Motion, animation, and time limits.** Respect `prefers-reduced-motion` — auto-playing carousels, parallax effects, and decorative motion must pause or switch to static when the user sets the preference. No flashing content at >3 flashes/sec (seizure risk). Session timeouts must warn before expiring and offer an extend option.
8. **Forms: labels, errors, instructions.** Every input has a visible label connected via `<label for>` or `aria-labelledby`. Placeholder text is NOT a label. Errors: (a) associated with the field (aria-describedby), (b) announced via `role="alert"` or live region, (c) actionable ("enter a valid email", not "invalid input"). Instructions before the field, not only after. Required fields indicated in label text, not only by color or asterisk.
9. **Headings and landmarks as structure.** The document has exactly one h1. Landmarks (header/nav/main/aside/footer) appear once each where semantically correct. Don't create landmarks where none exist; don't omit them where they do. A skip-link to main bypasses navigation for keyboard and SR users.
10. **Touch targets ≥ 24×24 CSS pixels (WCAG 2.2 AA 2.5.8).** Taps too small for motor-impaired users or on mobile viewports fail. 44×44 is the iOS HIG recommendation and is safer. Adjacent touch targets need sufficient spacing or padding.
11. **Cognitive load & plain language.** Forms have the minimum number of fields. Error messages are in plain language ("Enter a date in the future" not "Invalid: date < now()"). Jargon is defined inline or linked. Multi-step processes show progress. Nothing auto-advances without user action.
12. **Test with real assistive-tech users if the stakes are real.** Automated tools + expert testing catch most issues, but watching a full-time SR user navigate your flow in an hour reveals class-of-issues no audit can predict. Paid user-testing panels (e.g. fable, knowbility) are ~$300-500 per session and pay for themselves on the first shipped fix.
13. **Ticket every finding at severity + location + fix.** "Button has no accessible name" is not a ticket. "`<button class='icon-x'>` in `CloseModalButton.tsx:42` has no accessible name; screen-reader announces only 'button'; fix by adding `aria-label='Close dialog'`; WCAG 4.1.2 violation; severity P1" is a ticket. Every finding cites the WCAG criterion so the fix can be verified.
14. **Re-test after fixes, track longitudinally.** A score today is a snapshot. Ship the audit as a dashboard: number of issues by severity, % coverage of critical journeys, score over time. Without tracking, regressions re-enter on the next design refresh.

## Pitfalls
- Auditing only the happy path. Real users hit errors. Audit the error states — a11y bugs cluster there.
- Treating WCAG like a checklist. A page can tick every SC box and still be unusable. Flow-level testing is the real test.
- `aria-label` overuse. If the visible text is already descriptive, don't duplicate it. aria-label OVERRIDES visible text for SR — a mismatch causes confusion.
- `role="button"` on a `<div>`. Use `<button>`. ARIA is "replace when there is no native semantic", not "first choice."
- Adding ARIA to things the browser already handles. `<nav role="navigation">` is redundant; `<nav>` already is a navigation landmark.
- Contrast tested only in light mode. Dark mode is often worse because of lazy color choices.
- Auto-playing video/audio without controls. Same for carousels — autoplay breaks SR and cognitive users alike.
- "Accessibility is a compliance task" framing. It's a usability task. You pay once in design+build; the compliance story is a byproduct.
- Adding an "accessibility widget" (e.g. userway). These often make things WORSE by injecting scripted overrides that conflict with assistive tech. There is no shortcut.
- Testing only with DevTools. The accessibility tree in DevTools doesn't expose SR-announce timing, focus management bugs, or live-region race conditions.
- Fixing the screen-reader-facing text without fixing keyboard navigation. They're correlated but not equivalent — you need both.
- Missing `lang` attribute on the html element. One line, but without it, SRs use the wrong voice/pronunciation.

## Verification
- Every critical journey has been walked keyboard-only and with a real screen reader.
- axe-core / Lighthouse automated report attached with severity triage.
- Contrast checked for every component state (default, hover, focus, disabled) in both themes.
- Zoom 400% pass — no horizontal scroll, no overlap.
- `prefers-reduced-motion` respected.
- Every form has labeled inputs, actionable errors, instruction-before-field pattern.
- Headings form a valid outline (exactly one h1, no skipped levels).
- Touch targets ≥ 24×24 CSS pixels.
- Findings tickets cite WCAG criterion, severity, location, and fix.
- Regression dashboard exists and has an owner.

## Output format
```
# Accessibility Audit: <Product / Surface> — <YYYY-MM-DD>

## Scope
- **Surfaces audited:** <pages / flows>
- **Critical journeys tested:** <list>
- **Assistive technologies used:** VoiceOver (macOS <ver>), NVDA (<ver>), TalkBack (<ver>), keyboard-only
- **Auditor(s):** <name + expertise level>
- **WCAG target:** 2.2 AA (cite specific deviations if audit is 2.1 or AAA)

## Summary
- **Total findings:** <N>
- **P0 (blocks use):** <N>
- **P1 (significant barrier):** <N>
- **P2 (usability friction):** <N>
- **P3 (polish):** <N>
- **Automated score (axe/lighthouse):** <score>, <N violations>

## P0 findings (must fix before ship)

### 1. <Short title — e.g. "Modal dialog has no focus trap">
- **Location:** `<ComponentName>.tsx:<line>`
- **Journey affected:** <journey>
- **WCAG SC:** <2.4.3 Focus Order / 4.1.2 Name, Role, Value / etc.>
- **Observed:** <what happens — what SR announces, where focus lands, etc.>
- **Expected:** <correct behavior>
- **Fix:** <one-paragraph actionable steps>
- **Verified by:** <keyboard test, SR announcement, screenshot>

### 2. ...

## P1 findings
### 1. ...

## P2 findings
### 1. ...

## Contrast audit

| Element | Token | Default | Hover | Focus | Disabled | Dark mode default |
|---|---|---|---|---|---|---|
| Primary button text | `--btn-primary-fg` | 4.52:1 ✓ | 3.2:1 ✗ | 4.8:1 ✓ | 2.1:1 ✗ | 7.1:1 ✓ |
| ... |

## Keyboard navigation audit

| Journey | Tab order OK | Focus visible | Focus trap correct | ESC works | Skip-link present | Notes |
|---|---|---|---|---|---|---|
| Sign-up | ✓ | ✗ (lost on step 2) | ✓ | ✓ | ✗ | Add skip-link |
| ... |

## Screen-reader audit

| Journey | Landmarks | Headings outline | Form labels | Button names | Live regions | Notes |
|---|---|---|---|---|---|---|
| Home → checkout | ✓ | ✗ (h1 missing) | ✓ | ✗ (icon buttons) | ✗ (no cart update) | |
| ... |

## Tooling & automated results
- axe-core run: <N critical, N serious, N moderate, N minor>
- Lighthouse a11y score: <0-100>
- pa11y CI: <pass/fail>

## Regression tracking
- Dashboard URL: <>
- Owner: <name>
- SLA: P0 fixed within <N> days; P1 within <N> days; P2 within next sprint

## Recommendations
1. <highest-leverage recommendation — e.g. "Adopt a headless UI library with a11y primitives built-in">
2. <e.g. "Add axe-core to CI with 0-critical threshold">
3. <e.g. "Run a user-test session with 2 full-time SR users within 30 days">
```
