# regex-engineer-mcp

MCP server for building, testing, explaining, and hardening regular expressions.

## Tools

| Tool | What it does |
|------|--------------|
| `regex_test` | Test a pattern against inputs; return matches, groups, indices |
| `regex_explain` | Tokenize a pattern into human-readable annotations |
| `regex_check_redos` | Detect catastrophic-backtracking (ReDoS) vulnerabilities and confirm via timing tests |
| `regex_build_from_examples` | Generate a starting regex from positive/negative examples |
| `regex_translate` | Translate patterns across JS / Python / PCRE / RE2 / Go / Rust dialects |
| `regex_generate_testcases` | Enumerate boundary test inputs (empty, unicode, emoji, long strings) |

## Install

```bash
cd "MCP tool/regex-engineer-mcp"
npm install
```

## Run

```bash
npm start
```

Or add to an MCP client's config as a stdio server.

## Why ReDoS detection matters

A single bad regex in a login form's email validator can become a DoS vector. The classic `/^([a-zA-Z0-9]+)*@/` takes milliseconds to match most inputs but many seconds to match a 30-char attacker-crafted string. `regex_check_redos` catches the two highest-impact classes (nested quantifiers, overlapping alternations) and confirms with measured timing tests on synthetic evil inputs.
