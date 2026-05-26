---
name: runbook-author
description: Write operational runbooks that on-call can execute at 3AM under stress — specific commands, explicit preconditions, measurable verification, rollback built in.
trust: curated
version: 1.0.0
categories: [operations, reliability, documentation]
---

# runbook-author

## When to use
Invoke when the user says "write a runbook", "document this procedure", "ops playbook", "incident recipe", "the on-call should know this", "the docs are out of date", "how do I restart service X safely", "standard operating procedure". Use for a new service going on-call, a recurring incident pattern that needs a playbook, a destructive/irreversible operation that needs a checklist, or a deploy/rollback procedure.

## Procedure

1. **Runbooks are written for 3AM you, not for trainer you.** The reader is sleep-deprived, stressed, context-switched in. Every sentence should pass the "could a fresh on-call execute this without asking anyone" test. If the answer is no, the sentence needs more specificity.
2. **One runbook = one triggering condition, one outcome.** "Deploy service X" is a runbook. "Everything about service X" is documentation. Runbooks are atomic and named after the triggering event: "High-error-rate on checkout-api" not "Checkout-api troubleshooting".
3. **Top of the runbook, in this order, always:**
   - **Triggering signal(s):** exact alert name, dashboard link, or log pattern that causes you to open this runbook.
   - **Impact:** who is affected when this fires? (internal users / paying customers / all traffic / dev-only)
   - **Severity:** P0-P3 with criteria.
   - **Estimated time to resolve:** order of magnitude. "5 minutes" vs "30 minutes" vs "hours-to-days" vs "escalate immediately — do not attempt solo".
   - **Required access:** which IAM roles, which production systems, which consoles.
4. **Make commands copy-pastable.** If I'd need to modify a command before running it, factor out the variable and name it at the top:
   - Bad: `kubectl --context prod-us-east rollout restart deployment/<YOUR_DEPLOYMENT>`
   - Good: `export DEPL=checkout-api && kubectl --context prod-us-east rollout restart deployment/$DEPL`
   All variables defined in a single "Set these first" block at the top of the commands section.
5. **Every destructive command has a preflight check and a rollback.**
   - Preflight: "run THIS first to confirm you're pointing at the right thing." `kubectl config current-context` before the rollout restart. `SELECT COUNT(*) FROM ...` before the DELETE.
   - Rollback: written BEFORE the destructive step. "If the restart makes things worse, run: X." Not "if things go wrong, page the platform team".
6. **Verify with a command, not a vibe.** "Check that traffic is flowing" is not a verification step. "Curl `https://checkout-api/healthz` and confirm 200" is. Verification must produce a specific observable output; the runbook must state what that output looks like ("response body contains `"healthy":true`").
7. **Include the no-op branch.** The most common case: the symptom resolves itself before the runbook completes. The runbook must tell you how to EXIT cleanly — what to verify, what dashboards to screenshot, where to record "no action taken, self-resolved at T+Xm". Without this, on-callers hack away at a healthy system and cause a follow-on incident.
8. **Escalation path is a phone number, not a Slack channel.** "Escalate to @platform" at 3AM means a DM to an empty channel. Each escalation tier: named human, primary contact (phone/SMS), secondary (Slack channel), escalation after <N minutes without response>. PagerDuty schedule link for the role, not for a specific person.
9. **Time-box each step.** "If step 3 does not produce the expected output within 5 minutes, escalate to step 7 (rollback)." On-callers will loop forever on a non-responsive step without a timeout in the runbook. Every "try this" needs a "for how long".
10. **Write the 'why' briefly, inline.** "Run `kubectl drain NODE --ignore-daemonsets` (daemonsets are not evicted; this is intentional because some are the metrics collectors we need during the drain)." One-sentence rationale helps the reader adapt when the command fails in a new way.
11. **End with a 'when this runbook didn't fit' section.** "If the observed symptom doesn't match section 2, this runbook may be wrong for the situation. DO NOT improvise. Escalate to <tier 2>, and file a ticket to author a new runbook." This prevents the "I kept following the wrong runbook" class of incident amplification.
12. **Test the runbook.** Run it in staging OR have a colleague execute it cold (without your help) in production during business hours. If they succeed, ship it. If they get stuck, the runbook is wrong — rewrite. Untested runbooks are decoration.
13. **Version and date it.** "Last verified: <YYYY-MM-DD> by <human>. Next review: <YYYY-MM-DD>". A runbook without a verification date becomes a liability quickly — APIs move, tools rename, credentials rotate. Set a review cadence (90-180 days typical).
14. **Link the runbook from the alert.** The alert that triggers the runbook should contain the direct URL in its annotation. If on-callers have to search for the runbook after the page, you've lost 5 minutes and measurable SLO budget.

## Pitfalls
- "Just do X" with no command. Assumes familiarity. On-call at 3AM does not have familiarity.
- Prose paragraphs instead of numbered steps. Prose is for onboarding docs. Runbooks are lists.
- Missing preconditions. "Restart pod X" without "first confirm kubectl context is prod, not staging" = a staging outage that escalated to a prod outage.
- No verification. You did the step; how do you know it worked? Write the check.
- Success-only paths. "If step 3 succeeds, go to step 4." What if it fails? Every step needs an "if this fails → X" branch.
- Deep nesting of conditionals. If-this-then-that-else-try-this beyond 2 levels, the runbook is doing logic the author should have factored. Pull out pre-conditions into a quick-triage table at the top.
- Secrets in the runbook. Never. Reference the secret-manager ("get the staging DB password from 1Password / Vault at <path>"), never inline.
- Shell pipelines that look clever. Every pipe stage adds failure modes. `kubectl get pods | grep X | awk '{print $1}' | xargs kubectl delete pod` — this is a trap. Use native selectors; pipelines obscure what's happening.
- Out-of-date URLs. Dashboard URLs change. Put ONE canonical doc with all dashboard URLs and link to it from every runbook; update the canonical doc, all runbooks benefit.
- No rollback. Every destructive procedure gets a rollback SECTION, not a hand-wave. If no rollback is possible, say so explicitly at the top so on-call knows what's at stake.
- Runbooks that read like troubleshooting blogs. Runbook = sequence of commands. Diagnosis is what leads to PICKING a runbook; the runbook itself is deterministic.
- "Call X if you're stuck." Who is X? What's their phone? What time zone? If it's a role, what's the schedule link? Vague escalations produce delays.
- Runbook authored by the engineer who KNOWS the system. Write it or validate it with someone who DOESN'T — they'll find the "obvious" missing preconditions.

## Verification
- Triggering signal, impact, severity, ETA are in a table at the top.
- Every variable is declared in a single block; commands use variables, not inlined values.
- Every destructive step has: preflight check, the command, verification, rollback.
- Verification steps are executable (curl / kubectl / SQL), not descriptive ("check the dashboard looks ok").
- All escalation tiers have: named role, primary contact method, backup contact, timeout.
- Runbook has "last verified" date within 180 days.
- A colleague who didn't write the runbook has executed it start-to-end at least once.
- The alert that triggers the runbook has the runbook URL in its annotation.

## Output format
```
# Runbook: <Exact triggering condition>

| | |
|---|---|
| **Alert name** | <alert-id> |
| **Impact** | <customer / internal / data / availability> |
| **Severity** | P<0-3> |
| **Expected resolution time** | <minutes / hours / escalate-immediately> |
| **Required access** | <IAM role, production console, tool access> |
| **Last verified** | <YYYY-MM-DD by NAME> |
| **Next review** | <YYYY-MM-DD> |

## Symptom
<One paragraph: what does the operator SEE when this fires? Screenshot of dashboard, sample alert payload, example log line. If the symptom does not match, this runbook is not for the current situation — STOP and re-assess.>

## Quick triage (30 seconds)
| Is X true? | Then | Otherwise |
|---|---|---|
| <condition> | <Go to Section N> | <Go to Section M> |
| <condition> | <Go to ...> | <Go to ...> |

## Variables (set these first)
```bash
export CONTEXT=prod-us-east     # kubectl context
export DEPL=<deployment-name>   # the affected deployment
export NS=<namespace>
# Verify:
kubectl config current-context  # must match $CONTEXT
```

## Section A — <scenario A>

### Preflight
1. Confirm you are on the right cluster:
   ```bash
   kubectl config current-context
   ```
   Expected output: `prod-us-east`. If not: **STOP.** Change context first.
2. Confirm the deployment exists:
   ```bash
   kubectl get deployment -n "$NS" "$DEPL"
   ```
   Expected: 1 row returned with STATUS `Running`.

### Action
3. Restart the deployment (gracefully, respecting PDB):
   ```bash
   kubectl rollout restart deployment/"$DEPL" -n "$NS"
   ```
4. Monitor rollout (**time box: 5 minutes**):
   ```bash
   kubectl rollout status deployment/"$DEPL" -n "$NS" --timeout=5m
   ```
   Expected: `deployment "<DEPL>" successfully rolled out`.

### Verify
5. Check health endpoint returns 200:
   ```bash
   curl -fsS https://<service>/healthz
   ```
   Expected body: `{"healthy":true,"version":"<expected>"}`.
6. Check error rate dashboard: <URL>. Expected: <1% for 3 consecutive minutes.

### Rollback (if step 4 times out or step 5/6 fails)
7. Roll back to previous revision:
   ```bash
   kubectl rollout undo deployment/"$DEPL" -n "$NS"
   kubectl rollout status deployment/"$DEPL" -n "$NS" --timeout=5m
   ```
8. If rollback also fails: **ESCALATE** (see Escalation section).

## Section B — <scenario B>
...

## Self-resolution
If during step 2 the alert auto-clears (symptom resolves):
- Do NOT continue executing steps.
- Verify by checking the dashboard: <URL>.
- Post in <#incident-channel>: "Alert auto-resolved at T+Nm. Runbook not executed."
- Tag the alert as "self-resolved" in <system>.
- Proceed to Post-incident.

## When this runbook is not the right fit
If any of the following:
- Symptom in Section "Symptom" does not match what you observe.
- Preflight in the relevant section fails in a way not covered above.
- Actions do not resolve after two cycles.

**Do NOT improvise.** Escalate to Tier 2 and file a ticket tagged `runbook-gap` so a matching runbook can be authored.

## Escalation

| Tier | Role | Primary | Secondary | After |
|---|---|---|---|---|
| 1 | Service on-call | PagerDuty: <schedule-link> | #oncall-<service> | 10 min |
| 2 | Platform on-call | PagerDuty: <schedule-link> | #platform | 15 min |
| 3 | Incident commander | PagerDuty: <schedule-link> | #incident | 30 min or P0 |

## Post-incident
- Record: timestamps, actions taken, outcome, verification screenshots → <incident-log-template>.
- If the runbook itself was unclear or wrong: open a PR against this file with a note in the commit: "runbook-gap: <describe>".
- If a new scenario appeared: author a new section OR a new runbook; link from the quick-triage table.

## Change log
- YYYY-MM-DD <author>: <change>
- YYYY-MM-DD <author>: <change>
```
