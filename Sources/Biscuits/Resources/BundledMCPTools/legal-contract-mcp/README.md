# legal-contract-mcp

Offline-first contract intelligence MCP. Ingest a contract as raw text; get back structured clauses,
a risk-scored diff against a configurable playbook, definitions index, party graph, obligation
register, and a ready-to-send redline proposal.

Built for the solo in-house counsel, the founder negotiating their first enterprise MSA, and the
agent that needs to actually understand legalese instead of paraphrasing it.

## What it does that generic LLM contract review doesn't

- **Clause taxonomy first, prose second.** Every clause is classified against a 60+ label taxonomy
  (indemnification, limitation of liability, IP assignment, data processing, termination for
  convenience, MFN, exclusivity, audit rights, ...) BEFORE any risk analysis. You can actually
  answer "show me every cap on liability in the vendor's paper" with one call.
- **Playbook-driven risk scoring.** Ship your fallback positions as a JSON playbook (cap at 12
  months fees, mutual indemnity only, 90-day cure period, etc.). The tool returns a per-clause
  delta-from-playbook with severity (green/yellow/red) and a suggested redline.
- **Definitions as a first-class object.** Every defined term is extracted with its definition
  anchor, all usages counted, and unused/undefined terms flagged. Catches the classic bug where a
  drafter renamed "Services" to "Deliverables" halfway through.
- **Obligation extraction.** Who must do what, by when, triggered by what. Returns a table
  keyed by responsible party, with deadline type (calendar, relative, conditional).
- **Everything is local.** No third-party API calls. The taxonomy, risk rules, and playbook live in
  memory for the duration of the process.

## Install

```bash
cd legal-contract-mcp
npm install
```

## Run

```bash
npm start
```

## Safety posture

- The server does NOT make network calls. It performs pure-text analysis.
- Clause extraction and risk scoring are **heuristic, not legal advice**. Every output includes the
  disclaimer "advisory only" and the confidence score of the classification.
- Redline suggestions are *suggestions*. The tool does not claim authority over your final text.
- Playbooks are ephemeral per-process; they are never written back to disk.

## Tools

| Tool | What it does |
|---|---|
| `contract_ingest` | Load contract text by `contract_id`, normalize formatting, segment into clauses, return stats. |
| `contract_list` | List all ingested contracts with word counts, clause counts, and classification summaries. |
| `contract_clause_extract` | Return the full classified clause list for a contract, with label, confidence, and source span. |
| `contract_clause_by_label` | Filter clauses by label (e.g. "limitation_of_liability"). Supports an array of labels. |
| `contract_definitions` | Extract every defined term, its definition text, and where it's used. Flags undefined + unused. |
| `contract_parties` | Extract all named parties + pronoun mappings (Seller/Purchaser/Licensor/Licensee). |
| `contract_obligations` | Extract obligations: WHO must do WHAT by WHEN, triggered by what event. |
| `contract_termination_triggers` | Extract every termination clause: convenience, cause, insolvency, change-of-control, breach. |
| `contract_risk_score` | Score the contract against a provided playbook. Returns per-clause delta + overall grade. |
| `contract_redline` | Generate markdown redline: strikethroughs + proposed inserts for clauses failing playbook. |
| `contract_compare` | Diff two ingested contracts (e.g. redlined vs. original) at clause granularity. |
| `contract_missing_clauses` | Given a playbook's required clause list, return clauses NOT present in the contract. |
| `contract_dangerous_clauses` | Shortcut: return every clause the built-in risk ruleset considers dangerous. |
| `playbook_load` | Load / override a playbook by name (in-memory). Supply `rules`, `required_clauses`, `fallback_positions`. |
| `playbook_list` | List loaded playbooks with rule counts. |

## Clause taxonomy (60+ labels)

Covered in the built-in classifier:

`indemnification, indemnification_mutual, indemnification_ip, limitation_of_liability, cap_on_liability,
consequential_damages_waiver, warranty, warranty_disclaimer, confidentiality, confidentiality_exceptions,
data_processing, data_security, data_breach_notification, data_retention, sub_processors, audit_rights,
termination_for_convenience, termination_for_cause, termination_for_insolvency, termination_for_change_of_control,
survival, assignment, assignment_change_of_control, governing_law, venue, dispute_resolution, arbitration,
class_action_waiver, most_favored_nation, exclusivity, non_compete, non_solicit, non_poach, ip_assignment,
ip_license_grant, ip_license_scope, ip_retention, moral_rights, work_for_hire, open_source_use,
patent_marking, payment_terms, late_payment_interest, setoff, taxes, expenses, price_escalation,
renewal, auto_renewal, notice_of_non_renewal, force_majeure, compliance_with_law, export_control,
anti_bribery, insurance, publicity, independent_contractor, no_partnership, entire_agreement,
amendment, severability, counterparts, notices, order_of_precedence`

## Playbook format

```json
{
  "name": "standard-vendor-msa",
  "required_clauses": [
    "limitation_of_liability",
    "cap_on_liability",
    "indemnification",
    "confidentiality",
    "termination_for_cause",
    "governing_law"
  ],
  "rules": [
    {
      "label": "cap_on_liability",
      "required": true,
      "max_months_fees": 12,
      "severity_if_missing": "red",
      "severity_if_unlimited": "red"
    },
    {
      "label": "consequential_damages_waiver",
      "required": true,
      "must_be_mutual": true,
      "severity_if_one_sided": "yellow"
    },
    {
      "label": "governing_law",
      "allowed_jurisdictions": ["Delaware", "New York", "California"],
      "severity_if_other": "yellow"
    },
    {
      "label": "auto_renewal",
      "forbidden": true,
      "severity_if_present": "yellow"
    }
  ]
}
```

## Example session

```json
{"tool":"contract_ingest","arguments":{"contract_id":"acme-msa-v3","text":"<paste text here>"}}
{"tool":"playbook_load","arguments":{"name":"standard","rules":[{"label":"cap_on_liability","max_months_fees":12}]}}
{"tool":"contract_risk_score","arguments":{"contract_id":"acme-msa-v3","playbook":"standard"}}
{"tool":"contract_redline","arguments":{"contract_id":"acme-msa-v3","playbook":"standard"}}
```
