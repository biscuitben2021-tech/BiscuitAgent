#!/usr/bin/env node
// legal-contract-mcp
// Offline contract intelligence over raw contract text. No network calls.
// Tools: ingest, clause extraction, playbook-based risk scoring, redline generation,
//        definitions index, party graph, obligation extraction, termination triggers.
//
// This is heuristic clause analysis. Output labelled "advisory only." Not legal advice.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

// -----------------------------------------------------------------------------
// In-memory stores. Ephemeral per-process. No disk writes.
// -----------------------------------------------------------------------------
const contracts = new Map(); // contract_id -> { text, clauses, defs, parties, ... }
const playbooks = new Map(); // name -> playbook object

// Seed a default playbook so calls work without explicit setup.
playbooks.set("default", {
  name: "default",
  required_clauses: [
    "limitation_of_liability",
    "cap_on_liability",
    "indemnification",
    "confidentiality",
    "termination_for_cause",
    "governing_law",
    "data_processing",
  ],
  rules: [
    { label: "cap_on_liability", required: true, max_months_fees: 12, severity_if_missing: "red", severity_if_unlimited: "red" },
    { label: "consequential_damages_waiver", required: true, must_be_mutual: true, severity_if_one_sided: "yellow" },
    { label: "indemnification", required: true, must_be_mutual: true, severity_if_one_sided: "yellow" },
    { label: "governing_law", allowed_jurisdictions: ["Delaware", "New York", "California"], severity_if_other: "yellow" },
    { label: "auto_renewal", forbidden: true, severity_if_present: "yellow" },
    { label: "most_favored_nation", forbidden: true, severity_if_present: "red" },
    { label: "class_action_waiver", severity_if_present: "yellow" },
    { label: "exclusivity", forbidden: true, severity_if_present: "red" },
    { label: "non_compete", severity_if_present: "yellow" },
    { label: "termination_for_convenience", must_be_mutual: true, severity_if_one_sided: "yellow" },
    { label: "ip_assignment", severity_if_broad: "red" },
  ],
});

// -----------------------------------------------------------------------------
// Clause taxonomy + heuristics.
// Each entry: label, cue patterns (case-insensitive), weight (1-3), and a
// "dangerous_if" rule of thumb for the risk scorer.
// -----------------------------------------------------------------------------
const TAXONOMY = [
  { label: "indemnification", cues: [/indemnif(y|ies|ication)/i, /hold harmless/i, /defend.*against.*claim/i] },
  { label: "indemnification_ip", cues: [/indemnif.*(infring|intellectual property|patent|copyright)/i] },
  { label: "limitation_of_liability", cues: [/limitation of liability/i, /in no event.*liable/i, /total aggregate liability/i] },
  { label: "cap_on_liability", cues: [/(aggregate|total).*liabilit.*(exceed|shall not exceed|limited to|capped)/i, /cap on liability/i] },
  { label: "consequential_damages_waiver", cues: [/consequential.*(damages|losses)/i, /indirect.*incidental.*punitive/i, /lost profits/i] },
  { label: "warranty", cues: [/\bwarrant(y|ies|s)\b/i, /\brepresents and warrants\b/i] },
  { label: "warranty_disclaimer", cues: [/AS IS/i, /without warranty/i, /disclaim.*warrant/i, /no warranty/i] },
  { label: "confidentiality", cues: [/confidential(ity| information)/i, /non-disclosure/i, /\bNDA\b/i, /proprietary information/i] },
  { label: "confidentiality_exceptions", cues: [/exceptions to confidentiality/i, /publicly (available|known)/i, /independently developed/i, /required by law/i] },
  { label: "data_processing", cues: [/data processing (addendum|agreement)/i, /\bDPA\b/i, /processor.*controller/i, /process.*personal data/i] },
  { label: "data_security", cues: [/data security/i, /security (measures|controls|standards)/i, /encryption.*(rest|transit)/i, /ISO 27001/i, /SOC ?2/i] },
  { label: "data_breach_notification", cues: [/breach notification/i, /security incident.*notify/i, /personal data breach/i] },
  { label: "data_retention", cues: [/retention (period|of data)/i, /retain.*personal data/i, /delete.*data.*termination/i] },
  { label: "sub_processors", cues: [/sub-?processor/i, /engage.*third part.*process/i] },
  { label: "audit_rights", cues: [/audit (right|clause)/i, /right to audit/i, /inspect.*records/i] },
  { label: "termination_for_convenience", cues: [/terminate.*for convenience/i, /terminate.*without cause/i, /terminate.*upon.*days.*notice/i] },
  { label: "termination_for_cause", cues: [/terminate.*for cause/i, /material breach/i, /fail.*cure.*breach/i] },
  { label: "termination_for_insolvency", cues: [/terminate.*insolvency/i, /bankruptcy/i, /receiver|assignment.*creditors/i] },
  { label: "termination_for_change_of_control", cues: [/change of control/i, /terminate.*acquisition/i, /terminate.*merger/i] },
  { label: "survival", cues: [/surviv(e|al).*termination/i, /provisions shall survive/i] },
  { label: "assignment", cues: [/\bassign(ment)?\b.*(consent|prohibited|not permitted)/i, /may not assign/i] },
  { label: "assignment_change_of_control", cues: [/assign.*change of control/i, /deemed.*assignment.*acquisition/i] },
  { label: "governing_law", cues: [/governed by.*laws of/i, /governing law/i] },
  { label: "venue", cues: [/venue.*(courts|jurisdiction)/i, /courts of.*shall have.*jurisdiction/i] },
  { label: "dispute_resolution", cues: [/dispute resolution/i, /mediat(e|ion)/i] },
  { label: "arbitration", cues: [/arbitration/i, /\bAAA\b/i, /\bJAMS\b/i, /binding arbitration/i] },
  { label: "class_action_waiver", cues: [/class action/i, /class-wide/i, /representative action/i, /collective action/i] },
  { label: "most_favored_nation", cues: [/most favored/i, /\bMFN\b/i, /no other.*more favorable.*terms/i] },
  { label: "exclusivity", cues: [/\bexclusiv(e|ity)\b.*(supplier|provider|partner)/i, /shall not.*engage.*competitor/i] },
  { label: "non_compete", cues: [/non-?compet(e|ition)/i, /shall not compete/i] },
  { label: "non_solicit", cues: [/non-?solicit/i, /shall not solicit/i, /solicit.*(employee|customer)/i] },
  { label: "non_poach", cues: [/non-?poach/i, /not.*hire.*employee/i] },
  { label: "ip_assignment", cues: [/assign.*(all right.*title.*interest|intellectual property)/i, /work made for hire/i] },
  { label: "ip_license_grant", cues: [/grant.*license/i, /licensor.*grants.*licensee/i, /hereby grants/i] },
  { label: "ip_license_scope", cues: [/(non-)?exclusive.*(worldwide|perpetual|royalty-free|irrevocable)/i] },
  { label: "ip_retention", cues: [/retain.*(all right|ownership)/i, /reserves all rights/i] },
  { label: "moral_rights", cues: [/moral rights/i, /waive.*moral rights/i] },
  { label: "work_for_hire", cues: [/work (made )?for hire/i, /\bWFH\b/i] },
  { label: "open_source_use", cues: [/open source.*(software|license|component)/i, /OSS.*(license|component)/i] },
  { label: "patent_marking", cues: [/patent marking/i, /mark.*patent/i] },
  { label: "payment_terms", cues: [/payment (terms|due)/i, /net (15|30|45|60|90)/i, /invoice.*payable/i] },
  { label: "late_payment_interest", cues: [/late (fee|payment|charge)/i, /interest.*overdue/i, /\d+.*% per (month|annum)/i] },
  { label: "setoff", cues: [/set-?off/i, /right.*withhold.*payment/i] },
  { label: "taxes", cues: [/\btax(es)?\b/i, /\bVAT\b/i, /withholding.*tax/i, /sales.*use tax/i] },
  { label: "expenses", cues: [/reimburs.*expenses/i, /out-of-pocket/i, /travel.*expenses/i] },
  { label: "price_escalation", cues: [/price.*(increase|escalate|adjust)/i, /\bCPI\b/i] },
  { label: "renewal", cues: [/(auto(-| )?)?renew(al|s)?/i, /\brenewal term\b/i] },
  { label: "auto_renewal", cues: [/auto(-| )?renew/i, /automatically renew/i, /evergreen/i] },
  { label: "notice_of_non_renewal", cues: [/notice of (non-)?renewal/i, /written notice.*days.*prior.*expir/i] },
  { label: "force_majeure", cues: [/force majeure/i, /act of God/i, /unforeseen.*circumstances/i, /pandemic|epidemic/i] },
  { label: "compliance_with_law", cues: [/comply with.*law/i, /in compliance with/i, /applicable law/i] },
  { label: "export_control", cues: [/export (control|regulation)/i, /\bEAR\b/i, /\bOFAC\b/i, /sanctions/i] },
  { label: "anti_bribery", cues: [/anti-?bribery/i, /\bFCPA\b/i, /Bribery Act/i] },
  { label: "insurance", cues: [/maintain.*insurance/i, /commercial general liability/i, /\bCGL\b/i, /cyber liability/i] },
  { label: "publicity", cues: [/publicity/i, /press release/i, /use.*(name|logo|trademark).*without.*consent/i] },
  { label: "independent_contractor", cues: [/independent contractor/i] },
  { label: "no_partnership", cues: [/no (partnership|joint venture|agency)/i, /not.*partnership/i] },
  { label: "entire_agreement", cues: [/entire agreement/i, /integration clause/i, /supersede.*prior/i] },
  { label: "amendment", cues: [/amendment/i, /modif(y|ication).*writing/i, /shall be in writing.*signed/i] },
  { label: "severability", cues: [/severab(le|ility)/i, /invalid.*remaining.*effect/i] },
  { label: "counterparts", cues: [/counterparts/i, /electronic signature/i] },
  { label: "notices", cues: [/notices?.*(in writing|shall be)/i, /deemed.*received/i] },
  { label: "order_of_precedence", cues: [/order of precedence/i, /in the event of.*conflict/i] },
];

// -----------------------------------------------------------------------------
// Helpers
// -----------------------------------------------------------------------------
function argText(a) {
  return { content: [{ type: "text", text: typeof a === "string" ? a : JSON.stringify(a, null, 2) }] };
}
function errText(msg) {
  return { content: [{ type: "text", text: `ERROR: ${msg}` }], isError: true };
}
function normalizeText(raw) {
  if (!raw || typeof raw !== "string") return "";
  return raw
    .replace(/\r\n/g, "\n")
    .replace(/\f/g, "\n")
    .replace(/[ \t]+\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}
function segmentClauses(text) {
  // Segment by enumerated headings (1., 1.1, Section N, Article N) + paragraphs.
  // Return array of { index, heading, body, start, end }.
  const lines = text.split("\n");
  const clauses = [];
  let current = null;
  let charPos = 0;

  const headingRe =
    /^\s*(?:(?:Section|SECTION|Article|ARTICLE)\s+\d+[A-Z]?(?:\.\d+)*\.?|\d+(?:\.\d+)*\.?|\([a-z]\)|\([ivx]+\))\b/;

  for (const rawLine of lines) {
    const line = rawLine;
    const isHeading = headingRe.test(line) && line.trim().length < 180;
    if (isHeading) {
      if (current) {
        current.end = charPos - 1;
        current.body = current.body.trim();
        if (current.body || current.heading) clauses.push(current);
      }
      current = {
        index: clauses.length,
        heading: line.trim(),
        body: "",
        start: charPos,
        end: -1,
      };
    } else if (current) {
      current.body += (current.body ? "\n" : "") + line;
    } else {
      // Preamble/recitals, no heading yet.
      current = {
        index: 0,
        heading: "(Preamble)",
        body: line,
        start: 0,
        end: -1,
      };
    }
    charPos += rawLine.length + 1;
  }
  if (current) {
    current.end = charPos - 1;
    current.body = current.body.trim();
    if (current.body || current.heading) clauses.push(current);
  }
  // Merge tiny clauses (< 40 chars body) into their successor.
  const merged = [];
  for (let i = 0; i < clauses.length; i++) {
    const c = clauses[i];
    if (c.body.length < 40 && merged.length > 0 && i < clauses.length - 1) {
      const next = clauses[i + 1];
      next.body = `${c.heading} ${c.body}\n${next.body}`.trim();
      next.start = c.start;
    } else {
      c.index = merged.length;
      merged.push(c);
    }
  }
  return merged;
}
function classifyClause(clause) {
  const hay = `${clause.heading}\n${clause.body}`;
  const labels = [];
  for (const entry of TAXONOMY) {
    let hits = 0;
    for (const re of entry.cues) {
      if (re.test(hay)) hits += 1;
    }
    if (hits > 0) {
      const score = Math.min(1.0, hits / entry.cues.length + 0.2);
      labels.push({ label: entry.label, confidence: Number(score.toFixed(2)), cue_hits: hits });
    }
  }
  labels.sort((a, b) => b.confidence - a.confidence);
  return labels.slice(0, 6);
}

// Defined-terms extraction: "Services" means X, "Licensee" shall mean X, etc.
function extractDefinitions(text) {
  const defs = new Map();
  const patterns = [
    /["\u201C]([A-Z][A-Za-z0-9 \-\/]{1,60})["\u201D]\s+(?:shall\s+)?means?\s+([^.\n]{5,400}\.)/g,
    /["\u201C]([A-Z][A-Za-z0-9 \-\/]{1,60})["\u201D]\)\s+(?:shall\s+)?means?\s+([^.\n]{5,400}\.)/g,
    /\(the\s+["\u201C]([A-Z][A-Za-z0-9 \-\/]{1,60})["\u201D]\)/g,
    /(?:hereinafter\s+referred\s+to\s+as|hereafter\s+called)\s+["\u201C]?([A-Z][A-Za-z0-9 \-\/]{1,60})["\u201D]?/g,
  ];
  for (const re of patterns) {
    let m;
    while ((m = re.exec(text)) !== null) {
      const term = (m[1] || "").trim();
      const def = (m[2] || "").trim();
      if (!term) continue;
      if (!defs.has(term)) {
        defs.set(term, { term, definition: def || "(inline)", usage_count: 0 });
      }
    }
  }
  // Count usages of each defined term in the body (case-sensitive, word boundary).
  for (const [term, d] of defs) {
    const escaped = term.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const usageRe = new RegExp(`\\b${escaped}\\b`, "g");
    const matches = text.match(usageRe) || [];
    d.usage_count = Math.max(0, matches.length - 1); // exclude the definition itself
  }
  return Array.from(defs.values()).sort((a, b) => b.usage_count - a.usage_count);
}

function extractParties(text) {
  const parties = [];
  const seen = new Set();

  // "between X, a <state> <entity type>, and Y, a ..."
  const betweenRe =
    /between\s+([A-Z][A-Za-z0-9&.,'\- ]{2,80}?)(?:,\s*a[n]?\s+[^,]{1,80})?\s*,?\s+and\s+([A-Z][A-Za-z0-9&.,'\- ]{2,80}?)(?:,\s*a[n]?\s+[^,.]{1,80})?[.,]/g;
  let m;
  while ((m = betweenRe.exec(text)) !== null) {
    for (const name of [m[1], m[2]]) {
      const clean = name.trim().replace(/\s+/g, " ");
      if (!seen.has(clean)) {
        parties.push({ name: clean, source: "between clause" });
        seen.add(clean);
      }
    }
  }

  // Defined-role phrases: (the "Seller"), (the "Licensor"), (the "Company")
  const roleRe =
    /\((?:the\s+)?["\u201C](Buyer|Seller|Purchaser|Licensor|Licensee|Customer|Supplier|Vendor|Provider|Client|Company|Contractor|Consultant|Disclosing Party|Receiving Party|Controller|Processor)["\u201D]\)/gi;
  while ((m = roleRe.exec(text)) !== null) {
    const role = m[1];
    if (!seen.has(`role:${role}`)) {
      parties.push({ name: `[Role: ${role}]`, source: "role phrase" });
      seen.add(`role:${role}`);
    }
  }
  return parties;
}

// Termination triggers
function extractTerminationTriggers(clauses) {
  const triggers = [];
  for (const c of clauses) {
    const hay = `${c.heading}\n${c.body}`;
    const kinds = [];
    if (/terminate.*for convenience|terminate.*without cause/i.test(hay)) kinds.push("convenience");
    if (/material breach|fail.*cure/i.test(hay)) kinds.push("cause");
    if (/insolven|bankruptcy|receiver|creditor/i.test(hay)) kinds.push("insolvency");
    if (/change of control|acquisition|merger/i.test(hay)) kinds.push("change_of_control");
    if (/force majeure/i.test(hay) && /terminate/i.test(hay)) kinds.push("force_majeure");
    if (/uncured|fail to cure.*\d+\s*day/i.test(hay)) kinds.push("cure_period_lapse");
    if (kinds.length > 0) {
      // Extract the notice period if present.
      const noticeMatch = hay.match(/(\d+)\s*day[s']?\s*(prior\s+)?(written\s+)?notice/i);
      const cureMatch = hay.match(/(\d+)\s*day[s']?\s*(to\s+)?cure/i);
      triggers.push({
        clause_index: c.index,
        heading: c.heading,
        kinds,
        notice_period_days: noticeMatch ? parseInt(noticeMatch[1], 10) : null,
        cure_period_days: cureMatch ? parseInt(cureMatch[1], 10) : null,
        excerpt: hay.slice(0, 300),
      });
    }
  }
  return triggers;
}

// Obligation extraction: who / what / when / trigger.
function extractObligations(clauses) {
  const obligations = [];
  const subjectRe =
    /\b(The\s+(?:Company|Supplier|Vendor|Customer|Provider|Buyer|Seller|Purchaser|Licensor|Licensee|Contractor|Client|Disclosing Party|Receiving Party|Controller|Processor|Parties?))\b/i;
  for (const c of clauses) {
    const sentences = `${c.heading}. ${c.body}`.split(/(?<=[.!?])\s+/);
    for (const s of sentences) {
      if (s.length < 20 || s.length > 600) continue;
      const modalMatch = s.match(/\b(shall|must|will|is required to|agrees to|undertakes to)\b/i);
      if (!modalMatch) continue;
      const subject = (s.match(subjectRe) || [])[1] || "(unspecified party)";
      const deadlineMatch =
        s.match(/within\s+(\d+)\s*(business\s+)?days?/i) ||
        s.match(/no\s+later\s+than\s+([^,.;]+)/i) ||
        s.match(/by\s+([A-Z][a-z]+\s+\d{1,2}(?:,\s*\d{4})?)/) ||
        s.match(/prior\s+to\s+([^,.;]+)/i);
      const triggerMatch =
        s.match(/upon\s+([^,.;]+)/i) ||
        s.match(/if\s+([^,.;]+)/i) ||
        s.match(/in\s+the\s+event\s+([^,.;]+)/i);
      obligations.push({
        clause_index: c.index,
        clause_heading: c.heading,
        responsible_party: subject.trim(),
        obligation: s.trim(),
        deadline: deadlineMatch ? deadlineMatch[0] : null,
        trigger: triggerMatch ? triggerMatch[0] : null,
      });
    }
  }
  return obligations;
}

// -----------------------------------------------------------------------------
// Risk scoring vs. playbook
// -----------------------------------------------------------------------------
function scoreContractAgainstPlaybook(contract, playbook) {
  const findings = [];
  const presentLabels = new Set();
  const labelToClauses = new Map();

  for (const c of contract.clauses) {
    for (const lbl of c.labels) {
      presentLabels.add(lbl.label);
      if (!labelToClauses.has(lbl.label)) labelToClauses.set(lbl.label, []);
      labelToClauses.get(lbl.label).push(c);
    }
  }

  // Missing required clauses.
  for (const required of playbook.required_clauses || []) {
    if (!presentLabels.has(required)) {
      findings.push({
        severity: "red",
        kind: "missing_required_clause",
        label: required,
        message: `Required clause "${required}" not found in the contract.`,
        suggested_redline: `Insert a ${required.replace(/_/g, " ")} clause aligned with the playbook's fallback position.`,
      });
    }
  }

  // Rule-by-rule evaluation.
  for (const rule of playbook.rules || []) {
    const instances = labelToClauses.get(rule.label) || [];
    if (rule.forbidden && instances.length > 0) {
      for (const clause of instances) {
        findings.push({
          severity: rule.severity_if_present || "yellow",
          kind: "forbidden_clause_present",
          label: rule.label,
          clause_index: clause.index,
          clause_heading: clause.heading,
          message: `${rule.label} is on the playbook's forbidden list.`,
          suggested_redline: `Delete this clause in its entirety.`,
        });
      }
    }
    if (rule.required && instances.length === 0 && (playbook.required_clauses || []).indexOf(rule.label) === -1) {
      findings.push({
        severity: rule.severity_if_missing || "red",
        kind: "missing_required_clause",
        label: rule.label,
        message: `Required clause "${rule.label}" missing per playbook rule.`,
      });
    }
    if (rule.label === "cap_on_liability") {
      const hasCap = instances.some((c) =>
        /(aggregate|total).*exceed|cap.*liability|limited to/i.test(c.body)
      );
      const looksUnlimited = instances.some((c) =>
        /unlimited.*liability|no.*cap/i.test(c.body)
      );
      if (!hasCap) {
        findings.push({
          severity: rule.severity_if_missing || "red",
          kind: "cap_on_liability_missing",
          label: rule.label,
          message: "No explicit monetary cap on liability detected.",
          suggested_redline: `Add: "The total aggregate liability of either party shall not exceed the fees paid in the 12 months preceding the claim."`,
        });
      }
      if (looksUnlimited) {
        findings.push({
          severity: rule.severity_if_unlimited || "red",
          kind: "cap_on_liability_unlimited",
          label: rule.label,
          message: "Contract references unlimited liability — playbook requires a cap.",
        });
      }
    }
    if (rule.label === "consequential_damages_waiver" && rule.must_be_mutual) {
      const oneSided = instances.some((c) => {
        const hay = c.body;
        // Heuristic: waiver appears but only references one party.
        const partiesMentioned = (hay.match(/\b(Supplier|Vendor|Customer|Licensee|Licensor|Company|Client|Contractor)\b/gi) || []).length;
        return /consequential/i.test(hay) && partiesMentioned <= 1;
      });
      if (oneSided) {
        findings.push({
          severity: rule.severity_if_one_sided || "yellow",
          kind: "waiver_one_sided",
          label: rule.label,
          message: "Consequential-damages waiver appears one-sided; playbook requires mutual.",
          suggested_redline: `Change to: "Neither party shall be liable to the other for consequential, incidental, indirect, special, or punitive damages."`,
        });
      }
    }
    if (rule.label === "indemnification" && rule.must_be_mutual) {
      const instances2 = labelToClauses.get("indemnification") || [];
      const mutualLang = instances2.some((c) =>
        /each party.*indemnif|mutually indemnif/i.test(c.body)
      );
      if (instances2.length > 0 && !mutualLang) {
        findings.push({
          severity: rule.severity_if_one_sided || "yellow",
          kind: "indemnification_one_sided",
          label: rule.label,
          message: "Indemnification may be one-sided; playbook requires mutual.",
          suggested_redline: `Rewrite as: "Each party shall indemnify, defend and hold harmless the other party from and against any third-party claims ..."`,
        });
      }
    }
    if (rule.label === "governing_law" && rule.allowed_jurisdictions) {
      const instances3 = labelToClauses.get("governing_law") || [];
      for (const c of instances3) {
        const ok = rule.allowed_jurisdictions.some((j) => new RegExp(`\\b${j}\\b`, "i").test(c.body));
        if (!ok) {
          findings.push({
            severity: rule.severity_if_other || "yellow",
            kind: "governing_law_out_of_scope",
            label: rule.label,
            clause_index: c.index,
            clause_heading: c.heading,
            message: `Governing law is outside allowed jurisdictions: ${rule.allowed_jurisdictions.join(", ")}.`,
            suggested_redline: `Change governing law to ${rule.allowed_jurisdictions[0]}.`,
          });
        }
      }
    }
    if (rule.label === "auto_renewal" && rule.forbidden) {
      const inst = labelToClauses.get("auto_renewal") || [];
      for (const c of inst) {
        findings.push({
          severity: rule.severity_if_present || "yellow",
          kind: "auto_renewal_present",
          label: rule.label,
          clause_index: c.index,
          clause_heading: c.heading,
          message: "Auto-renewal clause present. Playbook prohibits evergreen terms.",
          suggested_redline: `Replace with: "This Agreement shall expire at the end of the Initial Term unless the parties execute a written renewal."`,
        });
      }
    }
    if (rule.label === "ip_assignment" && rule.severity_if_broad) {
      const inst = labelToClauses.get("ip_assignment") || [];
      for (const c of inst) {
        if (/all right,?\s*title,?\s*and\s*interest/i.test(c.body) || /including.*future/i.test(c.body)) {
          findings.push({
            severity: rule.severity_if_broad || "red",
            kind: "ip_assignment_overbroad",
            label: rule.label,
            clause_index: c.index,
            clause_heading: c.heading,
            message: "IP assignment is extraordinarily broad (all right/title/interest, incl. future IP).",
            suggested_redline: `Narrow the scope to deliverables created specifically under the SOW, excluding pre-existing IP and background tools.`,
          });
        }
      }
    }
  }

  // Overall grade.
  const reds = findings.filter((f) => f.severity === "red").length;
  const yellows = findings.filter((f) => f.severity === "yellow").length;
  let grade;
  if (reds >= 3) grade = "F";
  else if (reds >= 1) grade = "D";
  else if (yellows >= 4) grade = "C";
  else if (yellows >= 2) grade = "B";
  else grade = "A";

  return {
    grade,
    red_count: reds,
    yellow_count: yellows,
    findings,
    disclaimer: "Advisory only. Heuristic analysis. Not legal advice.",
  };
}

function generateRedline(contract, playbook) {
  const score = scoreContractAgainstPlaybook(contract, playbook);
  const lines = [];
  lines.push(`# Redline Proposal — ${contract.contract_id}`);
  lines.push(`_Playbook: ${playbook.name}. Grade: ${score.grade}. Red: ${score.red_count}. Yellow: ${score.yellow_count}._`);
  lines.push("");
  lines.push("> Advisory only. Review every edit with counsel.");
  lines.push("");
  for (const f of score.findings) {
    lines.push(`## ${f.severity.toUpperCase()} — ${f.label} — ${f.kind}`);
    if (f.clause_heading) lines.push(`**Clause:** ${f.clause_heading}`);
    lines.push(`**Issue:** ${f.message}`);
    if (f.suggested_redline) {
      lines.push(`**Proposed edit:**`);
      lines.push("");
      lines.push("```diff");
      lines.push(`+ ${f.suggested_redline.replace(/\n/g, "\n+ ")}`);
      lines.push("```");
    }
    lines.push("");
  }
  return lines.join("\n");
}

// Contract vs. contract comparison (clause-by-clause).
function compareContracts(a, b) {
  const aHeadings = new Map(a.clauses.map((c) => [c.heading.toLowerCase(), c]));
  const bHeadings = new Map(b.clauses.map((c) => [c.heading.toLowerCase(), c]));
  const results = [];
  for (const [key, aClause] of aHeadings) {
    const bClause = bHeadings.get(key);
    if (!bClause) {
      results.push({ heading: aClause.heading, change: "removed_from_b", a_index: aClause.index });
      continue;
    }
    if (aClause.body === bClause.body) {
      results.push({ heading: aClause.heading, change: "unchanged", a_index: aClause.index, b_index: bClause.index });
    } else {
      results.push({
        heading: aClause.heading,
        change: "modified",
        a_index: aClause.index,
        b_index: bClause.index,
        a_len: aClause.body.length,
        b_len: bClause.body.length,
      });
    }
  }
  for (const [key, bClause] of bHeadings) {
    if (!aHeadings.has(key)) {
      results.push({ heading: bClause.heading, change: "added_in_b", b_index: bClause.index });
    }
  }
  return results;
}

// -----------------------------------------------------------------------------
// Tool handlers
// -----------------------------------------------------------------------------
const HANDLERS = {
  async contract_ingest(args) {
    const contractID = args?.contract_id;
    const rawText = args?.text;
    if (!contractID) return errText("contract_id is required");
    if (!rawText) return errText("text is required");
    const text = normalizeText(rawText);
    const rawClauses = segmentClauses(text);
    const clauses = rawClauses.map((c) => ({ ...c, labels: classifyClause(c) }));
    const defs = extractDefinitions(text);
    const parties = extractParties(text);
    contracts.set(contractID, { contract_id: contractID, text, clauses, defs, parties });
    return argText({
      contract_id: contractID,
      word_count: text.split(/\s+/).length,
      clause_count: clauses.length,
      defined_terms: defs.length,
      parties: parties.length,
      top_labels: topNLabels(clauses, 8),
    });
  },
  async contract_list() {
    const out = [];
    for (const [id, c] of contracts) {
      out.push({
        contract_id: id,
        clause_count: c.clauses.length,
        word_count: c.text.split(/\s+/).length,
        top_labels: topNLabels(c.clauses, 5),
      });
    }
    return argText(out);
  },
  async contract_clause_extract(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    return argText(c.clauses.map((cl) => ({
      index: cl.index,
      heading: cl.heading,
      labels: cl.labels,
      body_excerpt: cl.body.slice(0, 400),
    })));
  },
  async contract_clause_by_label(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    const labels = Array.isArray(args?.labels) ? args.labels : [args?.label].filter(Boolean);
    if (labels.length === 0) return errText("labels or label is required");
    const out = c.clauses.filter((cl) => cl.labels.some((l) => labels.includes(l.label)));
    return argText(out.map((cl) => ({
      index: cl.index,
      heading: cl.heading,
      labels: cl.labels,
      body: cl.body,
    })));
  },
  async contract_definitions(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    const unused = c.defs.filter((d) => d.usage_count === 0);
    return argText({
      total: c.defs.length,
      defined_terms: c.defs,
      unused_terms: unused.map((d) => d.term),
    });
  },
  async contract_parties(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    return argText(c.parties);
  },
  async contract_obligations(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    return argText(extractObligations(c.clauses));
  },
  async contract_termination_triggers(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    return argText(extractTerminationTriggers(c.clauses));
  },
  async contract_risk_score(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    const pb = playbooks.get(args?.playbook || "default");
    if (!pb) return errText(`playbook not loaded: ${args?.playbook}`);
    return argText(scoreContractAgainstPlaybook(c, pb));
  },
  async contract_redline(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    const pb = playbooks.get(args?.playbook || "default");
    if (!pb) return errText(`playbook not loaded: ${args?.playbook}`);
    return argText(generateRedline(c, pb));
  },
  async contract_compare(args) {
    const a = contracts.get(args?.contract_id_a);
    const b = contracts.get(args?.contract_id_b);
    if (!a || !b) return errText("both contracts must be ingested");
    return argText(compareContracts(a, b));
  },
  async contract_missing_clauses(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    const pb = playbooks.get(args?.playbook || "default");
    if (!pb) return errText(`playbook not loaded: ${args?.playbook}`);
    const present = new Set();
    for (const cl of c.clauses) for (const l of cl.labels) present.add(l.label);
    const missing = (pb.required_clauses || []).filter((r) => !present.has(r));
    return argText({ missing, total_required: (pb.required_clauses || []).length });
  },
  async contract_dangerous_clauses(args) {
    const c = contracts.get(args?.contract_id);
    if (!c) return errText("contract not ingested");
    const dangerous = [];
    const dangerLabels = new Set([
      "most_favored_nation",
      "exclusivity",
      "non_compete",
      "class_action_waiver",
      "auto_renewal",
      "ip_assignment",
      "warranty_disclaimer",
      "assignment_change_of_control",
    ]);
    for (const cl of c.clauses) {
      const hits = cl.labels.filter((l) => dangerLabels.has(l.label));
      if (hits.length > 0) {
        dangerous.push({
          index: cl.index,
          heading: cl.heading,
          labels: hits,
          body_excerpt: cl.body.slice(0, 400),
        });
      }
    }
    return argText(dangerous);
  },
  async playbook_load(args) {
    const name = args?.name;
    if (!name) return errText("name is required");
    const pb = {
      name,
      required_clauses: Array.isArray(args?.required_clauses) ? args.required_clauses : [],
      rules: Array.isArray(args?.rules) ? args.rules : [],
    };
    playbooks.set(name, pb);
    return argText({ ok: true, name, required_count: pb.required_clauses.length, rule_count: pb.rules.length });
  },
  async playbook_list() {
    const out = [];
    for (const [name, pb] of playbooks) {
      out.push({ name, required: pb.required_clauses.length, rules: pb.rules.length });
    }
    return argText(out);
  },
};

function topNLabels(clauses, n) {
  const counts = new Map();
  for (const cl of clauses) {
    for (const l of cl.labels) {
      counts.set(l.label, (counts.get(l.label) || 0) + 1);
    }
  }
  return Array.from(counts.entries())
    .sort((a, b) => b[1] - a[1])
    .slice(0, n)
    .map(([label, n]) => ({ label, count: n }));
}

// -----------------------------------------------------------------------------
// Tool registration + transport
// -----------------------------------------------------------------------------
const TOOLS = [
  { name: "contract_ingest", description: "Load contract text and segment/classify into clauses.",
    inputSchema: { type: "object", required: ["contract_id", "text"],
      properties: { contract_id: { type: "string" }, text: { type: "string" } } } },
  { name: "contract_list", description: "List all ingested contracts.",
    inputSchema: { type: "object", properties: {} } },
  { name: "contract_clause_extract", description: "Return classified clauses for a contract.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" } } } },
  { name: "contract_clause_by_label", description: "Filter clauses by taxonomy label(s).",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" }, label: { type: "string" }, labels: { type: "array", items: { type: "string" } } } } },
  { name: "contract_definitions", description: "Extract defined terms, usages, and unused terms.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" } } } },
  { name: "contract_parties", description: "Extract named parties and role phrases.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" } } } },
  { name: "contract_obligations", description: "Extract who-must-do-what-by-when.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" } } } },
  { name: "contract_termination_triggers", description: "Enumerate termination triggers with notice/cure periods.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" } } } },
  { name: "contract_risk_score", description: "Score contract against a playbook; return findings + grade.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" }, playbook: { type: "string" } } } },
  { name: "contract_redline", description: "Produce a markdown redline proposal against a playbook.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" }, playbook: { type: "string" } } } },
  { name: "contract_compare", description: "Clause-level diff between two ingested contracts.",
    inputSchema: { type: "object", required: ["contract_id_a", "contract_id_b"],
      properties: { contract_id_a: { type: "string" }, contract_id_b: { type: "string" } } } },
  { name: "contract_missing_clauses", description: "Required-by-playbook clauses absent from the contract.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" }, playbook: { type: "string" } } } },
  { name: "contract_dangerous_clauses", description: "Shortcut: clauses flagged by built-in dangerous-label list.",
    inputSchema: { type: "object", required: ["contract_id"],
      properties: { contract_id: { type: "string" } } } },
  { name: "playbook_load", description: "Load or override a playbook in memory.",
    inputSchema: { type: "object", required: ["name"],
      properties: { name: { type: "string" },
        required_clauses: { type: "array", items: { type: "string" } },
        rules: { type: "array", items: { type: "object" } } } } },
  { name: "playbook_list", description: "List loaded playbooks.",
    inputSchema: { type: "object", properties: {} } },
];

const server = new Server({ name: "legal-contract-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));
server.setRequestHandler(CallToolRequestSchema, async (request) => {
  const { name, arguments: args } = request.params;
  const fn = HANDLERS[name];
  if (!fn) return errText(`unknown tool: ${name}`);
  try {
    return await fn(args || {});
  } catch (err) {
    return errText(String(err?.message || err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
