---
name: incident-response
description: Run a live production incident — declare, stabilise, communicate, resolve, postmortem — minimising user impact and preserving learning.
trust: curated
version: 1.0.0
categories: [ops, incident, oncall]
---

# incident-response

## When to use
Invoke when the user says production is broken, users are affected, an alert fired, a dashboard is red, or a customer escalation is live. Triggered by phrases: "prod is down", "incident", "outage", "P0", "pager went off", "users complaining", "rollback", "hotfix", "statuspage".

## Procedure

1. **Declare the incident in the first 5 minutes**. Open a dedicated channel, name it, assign three roles: **Incident Commander** (drives), **Scribe** (timeline), **Comms Lead** (status page + internal updates). One person can hold two roles on small teams; never zero.
2. **Stabilise before investigating**. The goal of the first hour is to stop the bleeding, not to understand. Rollback, feature-flag off, failover, rate-limit, or drain the bad node. Understanding comes later.
3. **Assign severity early**:
   - **P0** — total outage or data loss for >1% of users. All hands, exec notified.
   - **P1** — major feature broken or performance severely degraded. Dedicated responders.
   - **P2** — partial/scoped; workaround exists. Handled in business hours.
   - **P3** — single customer or cosmetic.
4. **Write a status message within 10 minutes**. "We're aware of [symptom]. [Impact]. Investigating. Next update in 30 min." Internal and external audiences. Never "everything is fine" if it isn't.
5. **Keep a live timeline (UTC)**. Every action, every hypothesis, every page. This is the postmortem's raw material. Scribe owns this.
6. **One change at a time**. Under pressure the urge is to try five fixes at once. That invalidates causal inference. One change, observe 5 minutes, then next.
7. **Document what you ruled out, not just what you tried**. "CDN cache looked normal, ruled out" is as useful as the thing that worked.
8. **Mitigate vs. fix**. Don't conflate them. A rollback or feature flag mitigates. A root-cause fix comes after the incident is closed. Users don't care which — they care the symptom stopped.
9. **Close the incident explicitly**. IC declares resolved, posts final status message, schedules the postmortem within 48 hours (or 1 week for P2+). Never leave an incident in limbo.
10. **Blameless postmortem**. Use the RCA template from `debug-rca`. The root cause is a system property, not a person. Action items have owners and dates.

## Pitfalls
- "It'll be faster if I just fix it" — without an IC, two engineers unknowingly undo each other's changes.
- Skipping external comms because "we'll have it fixed in 5 minutes." You won't. Post.
- Debugging in prod without a timeline. An hour later no one remembers what you tried.
- Making the postmortem about a person. Action items about "train John to not do X" are worthless — fix the system that let X matter.
- Declaring resolved because the alert cleared. Confirm with an end-to-end test or synthetic monitor.
- Skipping the postmortem because "everyone's tired." You will have the same incident in 6 weeks.
- Using the incident channel for unrelated chat. Enforce focus.
- Reaching for the scariest mitigation (DB restore, cache flush) before the obvious one (rollback the last deploy).

## Verification
- Status page updated within 10 min of declaration and at least every 30 min until resolved.
- Timeline has every action, timestamped.
- Mitigation confirmed by end-to-end check, not just alert clearing.
- Postmortem scheduled before incident closes.
- Action items tracked in the team's issue tracker with owners + dates.

## Output format
During the incident, maintain a running doc:
```
# INCIDENT — <short name> — <P0/P1/P2/P3>
**Declared:** YYYY-MM-DD HH:MM UTC
**IC:** @x — **Scribe:** @y — **Comms:** @z
**Status:** investigating | mitigating | monitoring | resolved

## Impact
- Users affected: ~
- Symptoms: ~
- Start time: ~

## Timeline (UTC)
- HH:MM — page fired (alert name)
- HH:MM — declared P1, IC=@x
- HH:MM — hypothesis: <x>. Ruled out.
- HH:MM — rollback deployed
- HH:MM — symptom cleared, monitoring
- HH:MM — resolved

## Mitigations applied
- ...

## Next
- Postmortem scheduled: YYYY-MM-DD
```
