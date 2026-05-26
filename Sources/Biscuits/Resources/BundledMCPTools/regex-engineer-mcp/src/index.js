#!/usr/bin/env node
// regex-engineer-mcp
// Build, test, explain, harden, and translate regular expressions.
// Includes ReDoS (catastrophic backtracking) detection — the single
// most common regex production bug.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

// ------------------------- helpers ---------------------------------

function ok(obj) {
  return { content: [{ type: "text", text: JSON.stringify(obj, null, 2) }] };
}
function fail(message) {
  return {
    isError: true,
    content: [{ type: "text", text: JSON.stringify({ error: message }) }],
  };
}
function errText(e) {
  if (!e) return "unknown error";
  if (e instanceof Error) return e.message;
  return typeof e === "string" ? e : JSON.stringify(e);
}

// ------------------------- regex_test ------------------------------
// Test a pattern against a list of inputs, return match/no-match + captures.
function runRegexTest({ pattern, flags = "", inputs = [] }) {
  let re;
  try {
    re = new RegExp(pattern, flags);
  } catch (e) {
    return fail(`Invalid pattern: ${errText(e)}`);
  }
  const results = inputs.map((input) => {
    try {
      const globalRe = new RegExp(pattern, flags.includes("g") ? flags : flags + "g");
      const matches = [...String(input).matchAll(globalRe)];
      return {
        input,
        matches: matches.length,
        details: matches.slice(0, 20).map((m) => ({
          match: m[0],
          index: m.index,
          groups: m.slice(1),
          named: m.groups || null,
        })),
      };
    } catch (e) {
      return { input, error: errText(e) };
    }
  });
  return ok({ pattern, flags, results });
}

// ------------------------- regex_explain ---------------------------
// Break a pattern into annotated tokens.
function explainPattern(pattern) {
  const tokens = [];
  let i = 0;
  const quant = (s) => tokens.push({ kind: "quantifier", text: s, means: explainQuantifier(s) });
  function explainQuantifier(s) {
    if (s === "*") return "zero or more (greedy)";
    if (s === "+") return "one or more (greedy)";
    if (s === "?") return "zero or one (greedy)";
    if (s === "*?") return "zero or more (lazy)";
    if (s === "+?") return "one or more (lazy)";
    if (s === "??") return "zero or one (lazy)";
    if (s.startsWith("{")) return `bounded repetition ${s}`;
    return "quantifier";
  }
  while (i < pattern.length) {
    const c = pattern[i];
    if (c === "\\") {
      const next = pattern[i + 1] || "";
      tokens.push({ kind: "escape", text: "\\" + next, means: explainEscape(next) });
      i += 2;
      continue;
    }
    if (c === "[") {
      let j = i + 1;
      let depth = 0;
      while (j < pattern.length) {
        if (pattern[j] === "\\") { j += 2; continue; }
        if (pattern[j] === "]" && depth === 0) break;
        if (pattern[j] === "[") depth++;
        j++;
      }
      const cls = pattern.slice(i, j + 1);
      tokens.push({ kind: "class", text: cls, means: `character class matching any of ${cls}` });
      i = j + 1;
      continue;
    }
    if (c === "(") {
      let j = i + 1;
      let prefix = "";
      if (pattern[j] === "?") {
        if (pattern[j + 1] === ":") { prefix = "?:"; j += 2; }
        else if (pattern[j + 1] === "=") { prefix = "?="; j += 2; }
        else if (pattern[j + 1] === "!") { prefix = "?!"; j += 2; }
        else if (pattern[j + 1] === "<") { prefix = "?<"; j += 2; }
        else { prefix = "?"; j++; }
      }
      tokens.push({
        kind: "group-open",
        text: "(" + prefix,
        means: prefix === "" ? "capturing group" :
               prefix === "?:" ? "non-capturing group" :
               prefix === "?=" ? "positive lookahead" :
               prefix === "?!" ? "negative lookahead" :
               prefix.startsWith("?<") ? "named group or lookbehind" :
               "group (special)",
      });
      i = j;
      continue;
    }
    if (c === ")") { tokens.push({ kind: "group-close", text: ")", means: "end group" }); i++; continue; }
    if (c === "|") { tokens.push({ kind: "alt", text: "|", means: "alternation (OR)" }); i++; continue; }
    if (c === "^") { tokens.push({ kind: "anchor", text: "^", means: "start of line/string" }); i++; continue; }
    if (c === "$") { tokens.push({ kind: "anchor", text: "$", means: "end of line/string" }); i++; continue; }
    if (c === "." ) { tokens.push({ kind: "wildcard", text: ".", means: "any character except newline (by default)" }); i++; continue; }
    if (c === "*" || c === "+" || c === "?") {
      const next = pattern[i + 1];
      if (next === "?") { quant(c + "?"); i += 2; continue; }
      quant(c); i++; continue;
    }
    if (c === "{") {
      const j = pattern.indexOf("}", i);
      if (j !== -1) {
        quant(pattern.slice(i, j + 1));
        i = j + 1;
        continue;
      }
    }
    tokens.push({ kind: "literal", text: c });
    i++;
  }
  return tokens;
}
function explainEscape(c) {
  const M = {
    d: "digit (0-9)", D: "non-digit",
    w: "word char (A-Z, a-z, 0-9, _)", W: "non-word",
    s: "whitespace", S: "non-whitespace",
    b: "word boundary", B: "non-word-boundary",
    n: "newline", r: "carriage return", t: "tab", f: "form feed", v: "vertical tab",
    0: "null", ".": "literal dot", "\\": "literal backslash", "/": "literal slash",
    "(": "literal (", ")": "literal )", "[": "literal [", "]": "literal ]",
    "{": "literal {", "}": "literal }", "|": "literal |",
    "^": "literal ^", "$": "literal $", "?": "literal ?", "*": "literal *", "+": "literal +",
  };
  return M[c] || `escaped ${c}`;
}

// ------------------------- redos detection ------------------------
// Heuristic (not a formal proof) flagging of catastrophic backtracking
// vulnerabilities: nested quantifiers, overlapping alternations, and
// ambiguous quantifier trails.
function detectReDoS(pattern) {
  const warnings = [];
  // Nested quantifiers: (x+)+ or (x*)+ or (x+)* etc.
  if (/\([^)]*[+*?][^)]*\)[+*?]/.test(pattern)) {
    warnings.push({
      severity: "CRITICAL",
      type: "nested-quantifier",
      detail:
        "Found a quantifier both inside a group and on the group itself (e.g. `(a+)+`). Classic catastrophic-backtracking pattern. On pathological input, match time is exponential in input length.",
      example_exploit: "A string of many repeated chars followed by one non-matching char (e.g. 'aaaa...aaab')",
    });
  }
  // Quantifier on ambiguous alternation: (a|a)+ or (ab|ab)+ or (a|aa)+
  const altQuant = pattern.match(/\(([^)]+\|[^)]+)\)[+*]/g);
  if (altQuant) {
    for (const m of altQuant) {
      const inner = m.slice(1, m.lastIndexOf(")"));
      const alts = inner.split("|");
      for (let i = 0; i < alts.length; i++) {
        for (let j = i + 1; j < alts.length; j++) {
          if (alts[i] === alts[j]) {
            warnings.push({
              severity: "HIGH",
              type: "duplicate-alternation",
              detail: `Duplicate alternation inside quantified group: ${m}. Duplicates like (a|a)+ cause exponential backtracking.`,
            });
            break;
          }
          const a = alts[i];
          const b = alts[j];
          if (a.startsWith(b) || b.startsWith(a)) {
            warnings.push({
              severity: "MEDIUM",
              type: "prefix-overlapping-alternation",
              detail: `Alternations share prefix inside quantified group (${a} vs ${b} in ${m}). On non-matching input the engine must try each alternative exponentially.`,
            });
            break;
          }
        }
      }
    }
  }
  // .* followed by another .* or similar greedy overlap.
  if (/\.[*+].*\.[*+]/.test(pattern) && !/\(\?:/.test(pattern.slice(0, pattern.indexOf(".")))) {
    warnings.push({
      severity: "LOW",
      type: "multiple-unbounded-greedy",
      detail:
        "Multiple unbounded greedy quantifiers (.* or .+) can cause quadratic or worse match times. Consider anchoring or using atomic groups where supported.",
    });
  }
  // Unbounded repetition of optional group: (a?)+ — problematic.
  if (/\([^)]*\?\)[+*]/.test(pattern)) {
    warnings.push({
      severity: "HIGH",
      type: "optional-inside-quantified-group",
      detail:
        "Optional inside a quantified group (e.g. `(a?)+`) creates an ambiguous match path — each character can be consumed by any of many quantifier states.",
    });
  }
  // Quantifier on a class that overlaps with a literal following.
  // (simple check) \w+@ or \d+\. etc are fine; but [\s\S]+X where X is
  // common is risky.
  if (/\[\\s\\S\]\*/.test(pattern) || /\[\\s\\S\]\+/.test(pattern)) {
    warnings.push({
      severity: "LOW",
      type: "any-char-unbounded",
      detail:
        "`[\\s\\S]*` or `[\\s\\S]+` matches any character, including newlines. Cheap but can run long on big inputs; anchor if possible.",
    });
  }
  // ReDoS timing test — actually run the pattern against synthetic evil input
  // with increasing length and measure time.
  const evilTests = [];
  try {
    // Try to build an "evil" input: repeat the first literal-looking char
    // from inside the pattern that occurs before a quantified group.
    const evilChar = guessEvilChar(pattern);
    if (evilChar) {
      for (const len of [10, 20, 30, 40]) {
        const input = evilChar.repeat(len) + "!"; // trigger failure
        const t0 = Date.now();
        let timedOut = false;
        try {
          const re = new RegExp(pattern);
          // Run with a 1s hard cap — not enforceable from JS, but measure.
          re.test(input);
        } catch {
          timedOut = true;
        }
        const ms = Date.now() - t0;
        evilTests.push({ input_length: len, ms, note: timedOut ? "exception" : "ok" });
        if (ms > 2000) {
          warnings.push({
            severity: "CRITICAL",
            type: "measured-exponential-time",
            detail: `Test with input of length ${len} took ${ms}ms — confirms exponential backtracking.`,
          });
          break;
        }
      }
    }
  } catch (e) {
    // Can't build evil input; skip.
  }

  const verdict =
    warnings.some((w) => w.severity === "CRITICAL") ? "CRITICAL" :
    warnings.some((w) => w.severity === "HIGH") ? "HIGH" :
    warnings.some((w) => w.severity === "MEDIUM") ? "MEDIUM" :
    warnings.length > 0 ? "LOW" : "OK";

  return { verdict, warnings, evil_input_tests: evilTests };
}
function guessEvilChar(pattern) {
  const m = pattern.match(/\(([^)]+)\)[+*]/);
  if (!m) return null;
  const inner = m[1];
  // Pick the first literal char
  for (const c of inner) {
    if (/[A-Za-z0-9]/.test(c)) return c;
  }
  return null;
}

// ------------------------- regex_build ----------------------------
// Generate a regex from a description + positive/negative examples.
// Heuristic: identify the common prefix / suffix / class of positives;
// verify it rejects negatives. This is NOT an LLM — it's a sensible
// starting point the caller can refine.
function buildFromExamples({ positives = [], negatives = [], anchor = true }) {
  if (positives.length === 0) return fail("Provide at least one positive example");
  // Find common character class — are all digits? all word chars? mixed?
  const allDigits = positives.every((s) => /^\d+$/.test(s));
  const allWord = positives.every((s) => /^\w+$/.test(s));
  const sameLen = positives.every((s) => s.length === positives[0].length);
  // Common prefix / suffix
  const prefix = longestCommonPrefix(positives);
  const suffix = longestCommonSuffix(positives);
  let pattern;
  if (allDigits) {
    const lens = positives.map((s) => s.length);
    const min = Math.min(...lens), max = Math.max(...lens);
    pattern = sameLen ? `\\d{${min}}` : `\\d{${min},${max}}`;
  } else if (allWord) {
    pattern = `\\w+`;
  } else if (prefix && suffix && prefix.length + suffix.length < positives[0].length) {
    pattern = `${escapeForRegex(prefix)}.*?${escapeForRegex(suffix)}`;
  } else if (prefix) {
    pattern = `${escapeForRegex(prefix)}.*`;
  } else {
    // Fallback: alternation of escaped literals
    pattern = positives.map(escapeForRegex).join("|");
  }
  if (anchor) pattern = `^(?:${pattern})$`;
  // Verify
  let re;
  try { re = new RegExp(pattern); } catch (e) { return fail(`Generated invalid pattern: ${errText(e)}`); }
  const posResults = positives.map((s) => ({ input: s, matches: re.test(s) }));
  const negResults = negatives.map((s) => ({ input: s, matches: re.test(s) }));
  const passed = posResults.every((r) => r.matches) && negResults.every((r) => !r.matches);
  return ok({
    pattern,
    anchored: anchor,
    passed,
    positives: posResults,
    negatives: negResults,
    notes: passed
      ? "Pattern accepts all positives and rejects all negatives. Review for generalization."
      : "Pattern failed. Consider providing more examples or using an LLM to refine.",
  });
}
function longestCommonPrefix(strs) {
  if (!strs.length) return "";
  let p = strs[0];
  for (const s of strs) {
    while (s.indexOf(p) !== 0) {
      p = p.slice(0, -1);
      if (!p) return "";
    }
  }
  return p;
}
function longestCommonSuffix(strs) {
  if (!strs.length) return "";
  let s = strs[0];
  for (const t of strs) {
    while (!t.endsWith(s)) {
      s = s.slice(1);
      if (!s) return "";
    }
  }
  return s;
}
function escapeForRegex(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

// ------------------------- regex_translate -------------------------
// Translate features across dialects.
function translateRegex({ pattern, from = "javascript", to = "python" }) {
  let result = pattern;
  const notes = [];
  // Named group conversion
  if (from === "javascript" && to === "python") {
    result = result.replace(/\(\?<([a-zA-Z_][a-zA-Z0-9_]*)>/g, "(?P<$1>");
    result = result.replace(/\\k<([a-zA-Z_][a-zA-Z0-9_]*)>/g, "(?P=$1)");
    notes.push("Converted JavaScript named groups (?<name>) to Python (?P<name>)");
  }
  if (from === "python" && to === "javascript") {
    result = result.replace(/\(\?P<([a-zA-Z_][a-zA-Z0-9_]*)>/g, "(?<$1>");
    result = result.replace(/\(\?P=([a-zA-Z_][a-zA-Z0-9_]*)\)/g, "\\k<$1>");
    notes.push("Converted Python (?P<name>) to JavaScript (?<name>)");
  }
  // RE2 (Go) features — no lookaround, no backreferences
  if (to === "re2" || to === "go") {
    if (/\(\?[=!]/.test(result) || /\(\?<[=!]/.test(result)) {
      notes.push("WARNING: Lookaround (?=...) / (?!...) / (?<=...) / (?<!...) is NOT supported in RE2/Go. You must rewrite the logic.");
    }
    if (/\\\d/.test(result)) {
      notes.push("WARNING: Numeric backreferences (\\1, \\2) are NOT supported in RE2/Go.");
    }
  }
  // PCRE vs JS differences
  if (to === "pcre" && from === "javascript") {
    if (result.includes("(?<")) {
      notes.push("PCRE supports (?P<name>) AND (?<name>) — current form should work.");
    }
  }
  // Rust regex crate — similar to RE2
  if (to === "rust") {
    if (/\(\?[=!]/.test(result) || /\\\d/.test(result)) {
      notes.push("WARNING: Rust's default regex crate does NOT support lookaround or backrefs. Use the `fancy-regex` crate if you need them.");
    }
  }
  return ok({
    original: pattern,
    translated: result,
    from,
    to,
    notes,
    compatible: notes.filter((n) => n.startsWith("WARNING")).length === 0,
  });
}

// ------------------------- regex_generate_testcases ----------------
// Given a pattern, enumerate boundary test cases.
function generateTestCases({ pattern, count = 10 }) {
  const cases = [];
  // Empty string
  cases.push({ input: "", description: "empty string (boundary)" });
  // Single whitespace
  cases.push({ input: " ", description: "single space" });
  cases.push({ input: "\n", description: "newline" });
  // Short / long random-ish
  cases.push({ input: "a", description: "single char" });
  cases.push({ input: "aaaaaaaaaaaaaa", description: "repeated char" });
  cases.push({ input: "12345", description: "digits only" });
  cases.push({ input: "ABCDEF", description: "uppercase only" });
  cases.push({ input: "abc 123 def", description: "mixed with spaces" });
  // Unicode
  cases.push({ input: "café", description: "non-ASCII" });
  cases.push({ input: "🙂", description: "emoji / astral plane" });
  // Pattern-specific: if pattern references \d, test digit boundary
  if (/\\d/.test(pattern)) {
    cases.push({ input: "0", description: "zero (digit boundary)" });
    cases.push({ input: "9", description: "nine (digit boundary)" });
  }
  // Try the pattern against each
  let re;
  try { re = new RegExp(pattern); } catch (e) { return fail(`Invalid pattern: ${errText(e)}`); }
  const results = cases.slice(0, count).map((c) => ({
    ...c,
    matches: re.test(c.input),
  }));
  return ok({ pattern, test_cases: results });
}

// ------------------------- MCP server -----------------------------

const server = new Server(
  { name: "regex-engineer-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: [
    {
      name: "regex_test",
      description: "Test a regex pattern against one or more input strings. Returns match counts, indices, captured groups, and named groups.",
      inputSchema: {
        type: "object",
        properties: {
          pattern: { type: "string", description: "Regex pattern (JavaScript dialect)" },
          flags: { type: "string", description: "Flags e.g. 'gi', 'ms', 'u'" },
          inputs: { type: "array", items: { type: "string" }, description: "Strings to test against" },
        },
        required: ["pattern", "inputs"],
      },
    },
    {
      name: "regex_explain",
      description: "Break a regex pattern into annotated tokens (class, quantifier, anchor, group, escape, literal) with human-readable meanings.",
      inputSchema: {
        type: "object",
        properties: { pattern: { type: "string" } },
        required: ["pattern"],
      },
    },
    {
      name: "regex_check_redos",
      description: "Analyze a pattern for ReDoS (catastrophic backtracking) vulnerabilities: nested quantifiers, overlapping alternations, ambiguous quantifier trails. Returns severity (CRITICAL / HIGH / MEDIUM / LOW / OK) and specific warnings. Also runs timing tests on synthetic evil inputs to confirm exponential behavior.",
      inputSchema: {
        type: "object",
        properties: { pattern: { type: "string" } },
        required: ["pattern"],
      },
    },
    {
      name: "regex_build_from_examples",
      description: "Generate a starting regex pattern from positive and negative examples. Heuristic (not ML); best for simple formats (IDs, codes, dates).",
      inputSchema: {
        type: "object",
        properties: {
          positives: { type: "array", items: { type: "string" }, description: "Examples the regex MUST match" },
          negatives: { type: "array", items: { type: "string" }, description: "Examples the regex MUST NOT match" },
          anchor: { type: "boolean", description: "Wrap in ^...$ (default true)" },
        },
        required: ["positives"],
      },
    },
    {
      name: "regex_translate",
      description: "Translate a regex pattern between dialects (javascript / python / pcre / re2 / go / rust). Flags incompatibilities (e.g. lookaround in RE2).",
      inputSchema: {
        type: "object",
        properties: {
          pattern: { type: "string" },
          from: { type: "string", enum: ["javascript", "python", "pcre", "re2", "go", "rust"] },
          to:   { type: "string", enum: ["javascript", "python", "pcre", "re2", "go", "rust"] },
        },
        required: ["pattern", "from", "to"],
      },
    },
    {
      name: "regex_generate_testcases",
      description: "Given a pattern, generate boundary and edge-case test inputs (empty, whitespace, unicode, emoji, repeated chars, long strings) and report whether each matches.",
      inputSchema: {
        type: "object",
        properties: {
          pattern: { type: "string" },
          count: { type: "integer", description: "Max number of test cases (default 10)" },
        },
        required: ["pattern"],
      },
    },
  ],
}));

server.setRequestHandler(CallToolRequestSchema, async (request) => {
  try {
    const name = request.params.name;
    const args = request.params.arguments || {};
    switch (name) {
      case "regex_test":
        return runRegexTest(args);
      case "regex_explain": {
        const tokens = explainPattern(String(args.pattern || ""));
        return ok({ pattern: args.pattern, tokens });
      }
      case "regex_check_redos": {
        const result = detectReDoS(String(args.pattern || ""));
        return ok({ pattern: args.pattern, ...result });
      }
      case "regex_build_from_examples":
        return buildFromExamples(args);
      case "regex_translate":
        return translateRegex(args);
      case "regex_generate_testcases":
        return generateTestCases(args);
      default:
        return fail(`Unknown tool: ${name}`);
    }
  } catch (e) {
    return fail(errText(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
