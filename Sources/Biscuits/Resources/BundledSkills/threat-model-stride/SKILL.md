---
name: threat-model-stride
description: STRIDE-based threat model of a system — data flow diagram, per-component threat enumeration, rated mitigations, and a prioritised action list.
trust: curated
version: 1.0.0
categories: [security, architecture, review]
---

# threat-model-stride

## When to use
Invoke when the user asks for a threat model, security architecture review, "what can go wrong with this design", pre-launch security sign-off, or an attack tree. Triggered by phrases: "threat model", "STRIDE", "security review of the design", "what are the risks of", "attack surface", "pre-launch security".

## Procedure

1. **Define the subject in one diagram.** Before any STRIDE enumeration, produce a data flow diagram (DFD) in ASCII or Mermaid. Required elements: external entities (rectangles), processes (circles), data stores (cylinders), data flows (arrows with labels). A threat model without a DFD is pattern-matching, not analysis.
2. **Draw trust boundaries as dashed lines.** Every boundary crossing is where threats concentrate. A system with no visible trust boundaries is under-drawn — go back and find them: internet edge, authN/authZ boundary, tenant isolation, privileged process, third-party API boundary.
3. **Enumerate assets AND abuser goals separately.** Assets: what valuable things the system holds (credentials, PII, IP, funds, uptime, reputation). Abuser goals: what attackers want (exfiltrate corpus, pivot to cloud account, disrupt competitor, extort, fraud, defacement). Map each asset to the abusers that want it — this is more honest than generic "protect all data."
4. **Run STRIDE per DFD element, not per asset.** Go element-by-element and ask the 6 questions. Skip none.
   - **S — Spoofing:** can an actor pose as another (user, service, device)? Applies to processes and external entities.
   - **T — Tampering:** can data be modified in transit or at rest? Applies to data flows and data stores.
   - **R — Repudiation:** can an action be denied after the fact? Applies to processes, logs.
   - **I — Information disclosure:** can confidential data leak? Applies to stores and flows.
   - **D — Denial of service:** can availability be degraded? Applies to processes and flows.
   - **E — Elevation of privilege:** can an attacker gain capability beyond authorisation? Applies to processes crossing trust boundaries.
5. **For each threat, rate Likelihood × Impact on a 1-5 scale.** Don't collapse to a single "severity" number too early — the two dimensions argue differently. Low-likelihood/high-impact (catastrophic but rare) needs controls; high-likelihood/low-impact (noisy but cheap) needs acceptance or rate-limit, not engineering effort.
6. **Name a concrete mitigation per threat.** "Use encryption" is not a mitigation — it's a category. A mitigation is "TLS 1.3 with HSTS preload and mTLS on the /admin subpath, cert pinning on the iOS client." If you can't be concrete, the threat is under-analysed.
7. **Separate existing controls from required controls.** If the design already mitigates a threat, say so — "MITIGATED by: JWT signature verify on all /api/* endpoints (Auth middleware, requestAuth.ts)." If it's missing, it's a gap. Don't conflate the two; the user needs to know what to SHIP, not what they already have.
8. **Identify the assumptions that, if wrong, break everything.** "Assumes the Kubernetes control plane is not attacker-controlled." "Assumes the JWT signing key in Secrets Manager has not leaked." Every threat model rests on 2-5 foundational assumptions — surface them.
9. **Write an abuser narrative, not just a threat list.** For the 3 highest-priority findings, write a 4-6 sentence story: "An attacker with <capability> who learns <assumption> can <steps> resulting in <impact>." Narratives beat tables for convincing engineers to invest in mitigations.
10. **Produce a prioritised action list.** Sort by Likelihood × Impact. Each row: finding ID, one-line description, mitigation, owner (if known), effort (S/M/L), target date. This is the deliverable decision-makers actually use.

## Pitfalls
- STRIDE applied to assets instead of DFD elements. Leads to duplicated threats and missed ones (nothing surfaces for specific data flows).
- Skipping the DFD. A verbal description of the system hides the trust boundaries where the threats live.
- "Use HTTPS" as a mitigation. What version, which certificates, which HSTS policy, which pinning, on which subdomain.
- Treating OWASP Top 10 as a checklist. OWASP is a prior — useful — but not the frame. STRIDE asks the design questions; OWASP answers the common-mitigation ones. Use both.
- Ignoring repudiation. It's the most-skipped letter because developers think "we don't need non-repudiation." They do — regulated buyers require audit logs, incident response needs audit logs, blame assignment in multi-tenant systems requires audit logs.
- Abuser goals invented to fit mitigations you want to suggest. Start from what the system holds and who wants it — derive mitigations from that, not the reverse.
- Assuming perfect TLS. Real systems terminate TLS at a load balancer, re-encrypt internally with a weaker config, log plaintext at an APM sidecar, forward across a VPC peering to a less-hardened service. Trace the data flow, don't stop at the edge.
- Over-rating exotic threats. Supply-chain compromise of a 3rd-party npm package is real but ranks lower than "our login form has no rate limit" on most systems. Be honest about what's likely.

## Verification
- DFD present and includes: external entities, processes, data stores, data flows, AND ≥1 labeled trust boundary.
- STRIDE enumerated for every DFD element — processes check S/R/D/E; stores check T/R/I; flows check T/I/D; external entities check S/R.
- Every threat has: (a) likelihood 1-5, (b) impact 1-5, (c) concrete mitigation, (d) existing-or-required status.
- ≥3 abuser narratives written for the highest-rated findings.
- Assumptions section lists ≥3 load-bearing assumptions.
- Prioritised action list has effort estimates, not just findings.

## Output format
```
# Threat Model: <System name> (<date>)

## Scope
<1 paragraph: what's in, what's out>

## Data Flow Diagram
```mermaid
flowchart LR
    User[User] -->|HTTPS| Web[Web App]
    Web -->|JWT| API[(API Service)]
    API -->|SQL| DB[(Database)]
    ...
```
_Trust boundary: <dashed line 1> between <A> and <B>; <dashed line 2>..._

## Assets
- <Asset>: <one line on value + sensitivity>
- ...

## Abusers & Goals
- <Abuser class>: goal — <what they want>; capability — <what they can do>
- ...

## Assumptions (load-bearing)
- <Assumption 1>
- <Assumption 2>
- <Assumption 3>

## STRIDE Enumeration
### <Component 1 name> (<type: process/store/flow/entity>)
| Category | Threat | L | I | Mitigation | Status |
|---|---|---|---|---|---|
| S | <threat description> | 4 | 5 | <concrete mitigation> | REQUIRED |
| T | ... | 2 | 3 | ... | MITIGATED by <existing control> |
...

### <Component 2 name>
...

## Abuser Narratives (top 3)
### Narrative 1: <short title>
<4-6 sentence story: capability → assumption → steps → impact>

### Narrative 2: ...
### Narrative 3: ...

## Prioritised Action List
| # | Finding | Mitigation | Owner | Effort | Target | Status |
|---|---|---|---|---|---|---|
| F1 | ... | ... | ... | M | <date> | REQUIRED |
| F2 | ... | ... | ... | S | <date> | REQUIRED |
...

## Out of scope for this model
- <things deliberately not analysed — name them>
```
