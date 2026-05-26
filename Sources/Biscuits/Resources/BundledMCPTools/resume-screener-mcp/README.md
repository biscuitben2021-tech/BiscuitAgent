# resume-screener-mcp

Parse PDF / DOCX / TXT resumes, extract structured fields (name, email, phone, URLs, education, experience years, skills), compare against a job description, and bulk-rank candidates with a transparent score breakdown that a human reviewer can actually defend.

## Why this is worth $1000

A mid-size recruiter pays:
- **Greenhouse** — $6,500/year minimum
- **Lever** — $4,000/year minimum
- **Manatal / Loxo / Paradox** — $1,500–$3,000/year minimum
- **A wasted screening hour at $75/hr** — $75. Twelve wasted hours screening 200 irrelevant resumes for a single req is a $1000 problem, and it happens every single hiring cycle.

This tool does the extraction + matching step an agent can then integrate into any conversation — you paste a JD once, drop a folder of 200 resumes, and get back a ranked list with per-candidate evidence: "scored 0.83: 6 of 8 required skills matched, 5 years experience (req: 3+), seniority keyword 'staff' present, missing 'kubernetes'". No SaaS, no data leaves the machine, no GDPR paper trail, no candidate data in a third-party ATS.

## Install

```bash
cd "MCP tool/resume-screener-mcp"
npm install
```

## Tools (8)

- `resume_parse_file` — parse one resume (PDF, DOCX, or TXT). Returns `{ name, email, phone, urls, education, skills, years_experience, raw_text_length }`.
- `resume_parse_dir` — parse every resume in a directory (recursive, with extension filter)
- `resume_extract_skills` — given a block of text and an optional skill vocabulary, return the skills detected with line-number evidence
- `resume_extract_experience` — infer years of experience from date ranges in the work-history section
- `jd_register` — store a job description with required skills, nice-to-have skills, min years, and seniority keywords. Named so multiple reqs can coexist.
- `jd_list` — list registered job descriptions
- `resume_match` — score one resume against one JD. Returns `{ score: 0-1, breakdown: [...], missing: [...], matched: [...] }`
- `resume_bulk_rank` — score every parsed resume in a directory against a JD, return top N with per-candidate breakdown

## Scoring model

Each score is a weighted sum of:
- **Required-skill hit rate** (0.40 weight) — fraction of JD's `required_skills` found in resume
- **Nice-to-have skill hit rate** (0.15 weight) — fraction of JD's `nice_to_have` found
- **Experience sufficiency** (0.20 weight) — 1.0 if resume_years >= jd_min_years, else scaled
- **Seniority keyword match** (0.10 weight) — presence of JD seniority tokens (e.g. "staff", "principal", "lead")
- **Education match** (0.10 weight) — bachelor/master/phd keyword match if JD specifies a minimum
- **Contact completeness** (0.05 weight) — email + phone present = 1.0

The breakdown object is always returned with every score — no black box. A hiring manager can audit exactly why candidate X was ranked above candidate Y.

## Safety

- **Local-only**: no cloud API, no data egress
- **Read-only**: the tool only reads resume files, never modifies or deletes them
- **State directory**: `~/.resume-screener-mcp/` at 0700, JD registry at 0600
- **Input caps**: rejects files > 20 MB (weaponized PDF defense); caps extracted text at 500 KB per resume

## Example session

```
> jd_register name="staff-swe-2026" required_skills='["python","distributed_systems","postgres","kubernetes"]' nice_to_have='["rust","grpc","terraform"]' min_years=5 seniority='["staff","principal","lead"]'
Registered JD staff-swe-2026

> resume_bulk_rank dir="~/Applicants/staff-swe-2026" jd="staff-swe-2026" top_n=10
1. alice_nguyen.pdf — 0.91 (4/4 required, 3/3 nice, 8 yrs exp, "staff" ✓, contact complete)
2. bob_patel.docx    — 0.83 (4/4 required, 1/3 nice, 6 yrs exp, "lead" ✓)
3. carol_k.pdf       — 0.74 (3/4 required [missing: kubernetes], 2/3 nice, 7 yrs exp, "principal" ✓)
...
10. dave_m.pdf       — 0.41 (2/4 required, 0/3 nice, 3 yrs exp, no seniority keywords)
```

## License

MIT
