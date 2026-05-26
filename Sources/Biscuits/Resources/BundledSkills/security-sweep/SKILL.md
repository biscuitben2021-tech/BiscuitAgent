---
name: security-sweep
description: Sweep a codebase for OWASP Top-10 class flaws — injection, authn/authz, secrets, SSRF, deserialisation, crypto misuse — producing a prioritised report.
trust: curated
version: 1.0.0
categories: [security, review, audit]
---

# security-sweep

## When to use
Invoke when the user asks for a security review, audit, penetration-test prep, or before a release. Triggered by phrases: "security audit", "OWASP", "pentest", "security review", "vulnerabilities", "hardening", "before release", "compliance check".

## Procedure

1. **Set scope explicitly**. Which repos, which branches, which deployments? Which threat actors (remote anonymous, authenticated user, insider, supply-chain)? A review without a threat model becomes checkbox theatre.
2. **Sweep in this fixed order — don't skip**:
   1. **Secrets in source / git history** — scan with `trufflehog`, `gitleaks`. Active credentials rotate immediately; historic matters too (git history is forever).
   2. **Dependency vulns** — SCA scan (`npm audit`, `pip-audit`, `cargo audit`, `trivy`, `snyk`). Prioritise: direct deps > transitives, runtime > dev, exploitable-in-context > CVSS.
   3. **SAST (static analysis)** — `semgrep`, `codeql`, language-specific (bandit/gosec/brakeman). Tune rules; zero-tune scans are 95% noise.
   4. **Injection surfaces** — every sink that takes external input:
      - SQL → parameterised queries, no string interpolation. ORMs don't save you from `.raw()`.
      - Shell exec → no `system(cmd + user_input)`; use `execve`-style argv arrays or POSIX single-quote wrap with `'\''` escape.
      - OS path → resolve, canonicalise, check containment, `O_NOFOLLOW`.
      - HTML → escape on output per context (body/attr/JS/URL). CSP as defence-in-depth.
      - XML/YAML/JSON deserialisation → disable external entities, polymorphic-type gadgets.
      - Template engines → never pass user input as the template body.
      - LDAP / NoSQL / regex / format strings → same principle, language-specific sinks.
   5. **Authn/Authz**:
      - Password storage: argon2id / scrypt / bcrypt with per-user salt. No SHA256(password).
      - Session tokens: 128+ bits, random, HttpOnly+Secure+SameSite cookies.
      - Every endpoint: is it authenticated? Is the authenticated user *authorised* for this resource? Direct object references (`/users/123`) without ownership check = IDOR.
      - MFA on privileged ops. Rate-limit login + password reset.
   6. **SSRF** — outbound fetches: deny private IPs (10/8, 172.16/12, 192.168/16, 127/8, 169.254/16, fc00::/7, fe80::/10), link-local IPv6 (bit-level check, not prefix match), cloud metadata (`169.254.169.254`, `metadata.google.internal`). DNS-rebind-resistant check (resolve, then connect to resolved IP, not hostname).
   7. **Crypto** — MD5/SHA1 dead for anything adjacent to authentication. AES-GCM or ChaCha20-Poly1305 for symmetric. RSA-OAEP/PSS or Ed25519/ECDSA for asymmetric. No ECB. No custom crypto; use libsodium / CryptoKit / Tink.
   8. **TLS / transport** — TLS 1.2+ only, HSTS, no mixed content, cert pinning for mobile/native where feasible.
   9. **Rate limiting & abuse** — login, password reset, signup, expensive endpoints. Per-IP AND per-account.
   10. **Secrets at rest** — config, env files, backups, logs. Redact, encrypt, or move to a vault.
   11. **Logging hygiene** — never log passwords, tokens, PII. Log enough to investigate incidents. Tamper-resistant.
   12. **Supply chain** — pin versions, verify signatures, reproducible builds, SBOM.
3. **For each finding, record**: CWE, CVSS/severity, file:line, proof-of-exploit sketch, remediation, effort.
4. **Verify each finding manually** before shipping the report. SAST false-positive rate is high. Write the exploit — or prove it can't reach.
5. **Rank by exploitability × impact**. An auth bypass on a public endpoint is P0. An XSS in an admin-only page gated by MFA is P3.
6. **Deliver a triage-ready report** — Blockers first, then Major, then Minor. Every Blocker has an owner and an ETA.

## Pitfalls
- Running tools, dumping raw output, calling it a report. That's a scan, not an audit.
- "Defense in depth" used as an excuse to skip the real fix. Depth is a bonus; correctness is the baseline.
- Treating every SAST warning as equal. Triage.
- Ignoring the client. Web/mobile clients leak API structure, secrets, and logic.
- Skipping the build/deploy pipeline. A vulnerable CI runner is a full supply-chain compromise.
- Missing the business logic. "I can transfer money to my own account from someone else's account" won't show up in any scanner.
- Over-rotating on crypto while the site has a missing authz check.
- Filing a CVE-style report with no repro. Developers can't fix what they can't reproduce.

## Verification
- Blockers have exploits / POCs. Re-run confirms.
- Remediation PRs linked.
- Dependency scan: zero known-exploitable CVEs > CVSS 7 with no mitigation.
- Secrets scan: clean, and git history rewritten if needed.
- Authz tests cover horizontal (same-role different-user) and vertical (low-role accessing high-role) attempts.

## Output format
```
# Security Sweep — <scope> — YYYY-MM-DD

## Executive Summary
<2-3 sentences: posture, number of blockers, recommended release decision>

## Methodology
- Tools used
- Scope in/out
- Threat model

## Findings
### 🔴 Blockers (P0/P1)
1. **<Title>** — <CWE> — <file:line>
   - Impact: ...
   - Repro: ...
   - Fix: ...
   - Owner: ...

### 🟠 Major (P2)
...

### 🟡 Minor (P3)
...

## Appendix
- Raw scan output (artifacts linked)
```
