---
name: soc2-readiness
description: Assess a company's readiness for a SOC 2 Type II audit across the Trust Services Criteria, produce a gap-analysis with prioritised remediation plan.
trust: curated
version: 1.0.0
categories: [security, compliance, audit]
---

# soc2-readiness

## When to use
Invoke when the user asks about SOC 2 readiness, audit prep, Trust Services Criteria (TSC), control gaps, evidence collection, or compliance-tooling selection. Trigger phrases: "SOC 2 audit", "ready for SOC 2", "gap analysis", "what controls do we need", "pick a SOC 2 tool" (Vanta / Drata / Secureframe / Oneleg / Tugboat), "Type 1 vs Type 2".

## Procedure

1. **Scope the audit FIRST.** SOC 2 is not a checklist — it's an attestation that the user's chosen controls work. Pin down: (a) which of the 5 TSCs — Security is mandatory, Availability / Confidentiality / Processing Integrity / Privacy are optional; (b) Type 1 (point-in-time) vs Type 2 (observation window, usually 3-12 months); (c) in-scope systems, environments, and personnel; (d) carve-out vs inclusive for sub-processors. A mis-scoped audit is worse than no audit.
2. **Map the user's environment to the CC (Common Criteria) series.** The 9 common-criteria groups: CC1 Control Environment, CC2 Communication & Information, CC3 Risk Assessment, CC4 Monitoring, CC5 Control Activities, CC6 Logical & Physical Access, CC7 System Operations, CC8 Change Management, CC9 Risk Mitigation. Every control the user runs must trace to one of these. Controls with no CC mapping are nice-to-have, not audit-relevant.
3. **Conduct the readiness gap analysis.** For each in-scope CC control, ask: (a) is the control DESIGNED (written policy + procedure), (b) is it IMPLEMENTED (actually running in production), (c) is it OPERATING EFFECTIVELY (evidence of continuous execution). Most companies score 80% design, 50% implementation, 20% operating-effectiveness. The last 20% is where Type 2 audits fail.
4. **Specifically check the high-miss controls.**
   - **CC6.1** access provisioning — every joiner/mover/leaver must have a timestamped ticket. Missing evidence = control fail.
   - **CC6.6** logical access review — quarterly access review with sign-off by owner + IT. Most orgs do this annually = fail.
   - **CC6.8** malware protection on endpoints — MDM + EDR coverage ≥ 95% continuously, not just during inventory.
   - **CC7.2** system monitoring — actionable alerts with runbooks, tied to on-call rota, with MTTR metrics.
   - **CC7.4** incident response — IR plan, annual tabletop exercise, post-mortem templates, breach notification SLA.
   - **CC8.1** change management — 100% of production changes tied to a ticket + peer review + CI gate. "Emergency changes" logged separately.
   - **CC9.1** risk assessment — documented annual risk register with owner + treatment plan per risk.
5. **Evidence-collection reality check.** For a Type 2 audit, the auditor samples evidence across the observation window (usually 3-12 months). For a 6-month window, each control needs ~6 evidence points (one per month). If the user just "turned on" logging 2 weeks ago, a Type 2 covering the last 6 months will FAIL the control regardless of current state. Push back on aggressive timelines.
6. **Prioritise by impact × effort.** Use a 2×2: P0 (high-impact, audit-blocking, low-effort like enabling MFA everywhere), P1 (audit-blocking, higher effort like building change management), P2 (important but not blocking like formalising vendor risk), P3 (polish, like DLP tooling). Do P0/P1 first. Never spend P0 time on P3 work.
7. **Policy documentation.** SOC 2 requires ~20-30 policies: Information Security, Access Control, Acceptable Use, Data Classification, Data Retention, Incident Response, Change Management, Vendor Risk, Business Continuity, Risk Assessment, Encryption, Password, Remote Work, Mobile Device, Software Development, Vulnerability Management, Backup, Physical Security, Privacy, etc. Use a policy template library — do NOT write from scratch. Customise > 20% per policy to avoid the "obviously a template" audit finding.
8. **Sub-processor inventory.** Every vendor that processes customer data = sub-processor. Each needs a signed DPA + their own SOC 2 (or equivalent ISO 27001). Carve-out vs inclusive: inclusive means the auditor audits their controls; carve-out means you rely on their attestation. Document clearly.
9. **Tooling selection.** Compliance-automation platforms (Vanta / Drata / Secureframe / Tugboat / Oneleg) reduce audit prep from ~12 months to ~3-6 months for a mature org by auto-collecting evidence from AWS/GCP/Azure, Google Workspace, GitHub, Okta, etc. Pick based on: (a) integrations for the user's stack, (b) pricing tiers, (c) customer support quality (ask for references), (d) auditor partnerships — the user should choose their auditor first, then pick tooling that integrates with that auditor's workflow.
10. **Engage the auditor EARLY.** Get 2-3 firm quotes before picking one. Red flags: (a) refuses to do a readiness assessment, (b) won't specify their sampling methodology, (c) pushes aggressive timelines. Auditor firms by price: Big 4 (most expensive, strongest letter) > regional firms (mid) > SOC 2 specialists like A-LIGN / Schellman / Prescient (cheapest, fastest, letters accepted by 99% of customers).
11. **Build the evidence repository.** Single source of truth — a shared drive or a tool like Drata. Every control has a folder with: policy PDF, procedure doc, evidence samples, ownership assignment, review cadence. This is what the auditor asks for on day one of fieldwork.
12. **Internal audit before the auditor arrives.** Walk through 10% of controls yourself using the auditor's methodology. Find gaps before they do — changes you make after fieldwork starts are MUCH harder to evidence.

## Pitfalls
- **Thinking SOC 2 is a certification.** It's an attestation by YOUR chosen auditor that YOUR chosen controls work. There's no SOC 2 "standard" — it's whatever controls you defined. This is both flexibility and responsibility.
- **Going for Type 2 in the first year.** Type 1 is a point-in-time; Type 2 requires months of observation. First year is almost always Type 1, transitioning to Type 2 thereafter.
- **Writing policies from scratch.** Ten years of refined templates exist. Use them. Auditors will recognise your template provenance anyway.
- **Under-scoping to pass faster.** If you scope out Production and only cover Corp IT, customers reading the report will notice and lose trust. Scope the systems customers care about.
- **Over-scoping to look impressive.** Every additional TSC roughly doubles the controls you need to evidence. Start Security-only; add others in year 2+.
- **Automating before you understand the control.** Turning on Vanta before writing policies produces a machine-readable gap analysis that maps to nothing. Policies first, automation second.
- **Confusing "in-scope" with "secure".** An in-scope system with bad security fails the audit. A secure system that's out-of-scope doesn't help you pass. Scope what you can actually operate.
- **Missing CC6.7 data transmission controls.** Every customer-data-in-transit must be encrypted (TLS 1.2+). Internal service-to-service unencrypted calls kill this control.
- **Forgetting the HR side.** Background checks (CC1.4), annual security training (CC2.2), joiner/mover/leaver process (CC6.2), code of conduct acknowledgements (CC1.1). HR controls are the top surprise finding.

## Verification
- Every TSC in scope is named and every out-of-scope TSC is documented with rationale.
- Every required CC control has owner + evidence location + review cadence.
- A 6-month evidence plan exists for every Type 2 control.
- All sub-processors have DPA + compliance attestation on file.
- All ~20-30 policies are drafted, approved, and distributed to staff.
- An internal mock-audit has been conducted BEFORE the external auditor starts.
- The auditor has a readiness-assessment report from you before they arrive.

## Output format
```
# SOC 2 Readiness Assessment — <Company>
_Scope: <TSCs>, Type <1|2>, Observation window: <dates>_
_Target audit completion: <date>_

## Executive Summary
- Readiness score: <0-100>
- Critical gaps (audit-blocking): <count>
- Estimated time to Type 1: <months>
- Estimated time to Type 2: <months>

## Scope
- In-scope TSCs: [Security, Availability, ...]
- In-scope systems: ...
- Sub-processor strategy: carve-out / inclusive, per vendor

## Gap Analysis by Common Criteria
### CC1 Control Environment
| Control | Design | Implemented | Operating | Evidence Location | Owner |
|---|---|---|---|---|---|
| CC1.1 Code of Conduct | ✅ | ✅ | ⚠️ | Drive/Policies/COC.pdf | People Ops |
| CC1.4 Background Checks | ✅ | ❌ | ❌ | None | People Ops |

### CC6 Logical & Physical Access
...

## Prioritised Remediation Plan (P0 → P3)
**P0 (audit-blocking, low effort)**
1. Enable MFA enforcement org-wide — 1 week
2. Publish information-security policy — 2 weeks
...

**P1 (audit-blocking, higher effort)**
1. Implement change management with 100% PR coverage — 4 weeks
...

## Policy Inventory
| Policy | Status | Owner | Last Reviewed |
|---|---|---|---|
| Information Security | Draft | CISO | — |
| Access Control | Published | IT Lead | 2026-01 |
...

## Sub-Processor Inventory
| Vendor | Data Access | DPA on File | SOC 2 Type | Handling |
|---|---|---|---|---|
| AWS | All | ✅ | 2 | Inclusive |
| OpenAI | Prompts | ⚠️ | — | Carve-out |

## Auditor Shortlist
1. <Firm> — quoted <price>, partnership with <tool>, ref: <customer>
2. <Firm> — ...

## Tooling Recommendation
- Chosen: <Vanta/Drata/Secureframe/etc>
- Rationale: integrates with <stack>, pricing <tier>, auditor-partnered

## Next 30 Days
- Week 1-2: <actions>
- Week 3-4: <actions>
```
