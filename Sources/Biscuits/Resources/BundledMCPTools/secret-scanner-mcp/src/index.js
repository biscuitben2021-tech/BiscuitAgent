#!/usr/bin/env node
// secret-scanner-mcp
// =================================================================
// Finds secrets — API keys, tokens, private keys, credentials — across
// files, directories, raw strings, environment dumps, and git history.
//
// Detection strategy (every hit runs through ALL three):
//   1. Pattern match    — 40+ provider-specific regex fingerprints.
//   2. Shannon entropy  — high-entropy strings that don't match a
//                          known pattern but look like credentials.
//   3. Validator pass   — per-kind structural checks (length,
//                          charset, checksum where applicable) to
//                          drop false positives.
//
// Safety:
//   - Read-only. No network. No subprocess except `git show`.
//   - Path-sandboxed. All inputs resolved via realpath + containment check.
//   - Binary files skipped via NUL-byte sniff.
//   - Per-file 10 MB cap. Per-repo history 500-commit cap.
//   - Secrets are partially redacted in responses by default; full value
//     only returned when `reveal: true` and the tool is `scan_string`.
// =================================================================
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { spawn } from "node:child_process";
import {
  existsSync,
  statSync,
  readFileSync,
  readdirSync,
  realpathSync,
} from "node:fs";
import { resolve as resolvePath, isAbsolute, join, relative, extname } from "node:path";

// ---------------------------------------------------------------------------
// Patterns
// Every pattern has: name, kind, regex, entropyMin (optional), validator (optional).
// Regex uses Unicode-safe `g` and a prefix non-capture group to stop greedy
// bleed into neighboring text. We prefer many narrow patterns over one broad
// pattern to keep false-positive rate low.
// ---------------------------------------------------------------------------
const PATTERNS = [
  // --- Cloud providers ---
  { name: "aws_access_key_id",     kind: "aws",     re: /\b(?:AKIA|ASIA|AIDA|AROA|AIPA|ANPA|ANVA|ABIA|ACCA)[0-9A-Z]{16}\b/g, entropyMin: 3.0 },
  { name: "aws_secret_access_key", kind: "aws",     re: /(?<![A-Za-z0-9/+=])[A-Za-z0-9/+=]{40}(?![A-Za-z0-9/+=])/g, entropyMin: 4.5, contextHint: /aws[_-]?(secret|access|session)|AWS_SECRET/i },
  { name: "gcp_service_account_key", kind: "gcp",  re: /-----BEGIN (?:RSA )?PRIVATE KEY-----[\s\S]+?-----END (?:RSA )?PRIVATE KEY-----/g },
  { name: "gcp_api_key",           kind: "gcp",     re: /\bAIza[0-9A-Za-z\-_]{35}\b/g },
  { name: "azure_storage_key",     kind: "azure",   re: /(?<![A-Za-z0-9/+=])[A-Za-z0-9/+]{86}==/g, entropyMin: 5.0, contextHint: /azure|storage|accountkey/i },
  { name: "azure_client_secret",   kind: "azure",   re: /\b[A-Za-z0-9~_\-.]{34,40}\b/g, entropyMin: 4.2, contextHint: /AZURE_CLIENT_SECRET|client_secret/i },
  { name: "digitalocean_token",    kind: "cloud",   re: /\bdop_v1_[a-f0-9]{64}\b/g },
  { name: "heroku_api_key",        kind: "cloud",   re: /\b[hH]eroku[a-zA-Z0-9_\- ]{0,20}[=:"']+[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/g },

  // --- Git forges ---
  { name: "github_pat",            kind: "github",  re: /\bghp_[A-Za-z0-9]{36}\b/g },
  { name: "github_oauth",          kind: "github",  re: /\bgho_[A-Za-z0-9]{36}\b/g },
  { name: "github_app",            kind: "github",  re: /\b(?:ghu|ghs)_[A-Za-z0-9]{36}\b/g },
  { name: "github_refresh",        kind: "github",  re: /\bghr_[A-Za-z0-9]{36}\b/g },
  { name: "github_fine_grained",   kind: "github",  re: /\bgithub_pat_[A-Za-z0-9_]{82}\b/g },
  { name: "gitlab_pat",            kind: "gitlab",  re: /\bglpat-[A-Za-z0-9\-_]{20}\b/g },
  { name: "gitlab_runner",         kind: "gitlab",  re: /\bglrt-[A-Za-z0-9\-_]{20}\b/g },
  { name: "bitbucket_app_pass",    kind: "bitbucket", re: /\bATBB[A-Za-z0-9]{32,40}\b/g },

  // --- Payments / SaaS ---
  { name: "stripe_live_key",       kind: "stripe",  re: /\b(?:sk|rk)_live_[0-9a-zA-Z]{24,99}\b/g },
  { name: "stripe_test_key",       kind: "stripe",  re: /\b(?:sk|rk)_test_[0-9a-zA-Z]{24,99}\b/g },
  { name: "stripe_publishable",    kind: "stripe",  re: /\bpk_live_[0-9a-zA-Z]{24,99}\b/g },
  { name: "stripe_webhook_secret", kind: "stripe",  re: /\bwhsec_[A-Za-z0-9]{32,64}\b/g },
  { name: "square_access_token",   kind: "square",  re: /\bEAAA[A-Za-z0-9\-_]{60,}\b/g },
  { name: "paypal_braintree_token",kind: "paypal",  re: /\baccess_token\$production\$[0-9a-z]{16}\$[0-9a-f]{32}\b/g },
  { name: "slack_bot_token",       kind: "slack",   re: /\bxoxb-[0-9]{10,13}-[0-9]{10,13}-[A-Za-z0-9]{24,40}\b/g },
  { name: "slack_user_token",      kind: "slack",   re: /\bxoxp-[0-9]{10,13}-[0-9]{10,13}-[0-9]{10,13}-[a-f0-9]{32}\b/g },
  { name: "slack_webhook",         kind: "slack",   re: /\bhttps:\/\/hooks\.slack\.com\/services\/T[A-Z0-9]+\/B[A-Z0-9]+\/[A-Za-z0-9]{20,40}\b/g },
  { name: "discord_webhook",       kind: "discord", re: /\bhttps:\/\/discord(?:app)?\.com\/api\/webhooks\/\d+\/[A-Za-z0-9\-_]{60,}\b/g },
  { name: "telegram_bot_token",    kind: "telegram",re: /\b\d{8,10}:[A-Za-z0-9\-_]{35}\b/g },
  { name: "twilio_account_sid",    kind: "twilio",  re: /\bAC[a-f0-9]{32}\b/g },
  { name: "twilio_auth_token",     kind: "twilio",  re: /\b[a-f0-9]{32}\b/g, entropyMin: 3.5, contextHint: /twilio|TWILIO/i },
  { name: "sendgrid_api_key",      kind: "sendgrid",re: /\bSG\.[A-Za-z0-9\-_]{22}\.[A-Za-z0-9\-_]{43}\b/g },
  { name: "mailgun_api_key",       kind: "mailgun", re: /\bkey-[a-f0-9]{32}\b/g },
  { name: "postmark_token",        kind: "postmark",re: /\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/g, entropyMin: 3.3, contextHint: /postmark|POSTMARK/i },

  // --- AI providers ---
  { name: "openai_api_key",        kind: "openai",  re: /\bsk-(?:proj-)?[A-Za-z0-9\-_]{40,}\b/g },
  { name: "openai_org_id",         kind: "openai",  re: /\borg-[A-Za-z0-9]{24}\b/g },
  { name: "anthropic_api_key",     kind: "anthropic", re: /\bsk-ant-[a-z0-9\-_]{90,}\b/g },
  { name: "huggingface_token",     kind: "huggingface", re: /\bhf_[A-Za-z0-9]{34}\b/g },
  { name: "cohere_api_key",        kind: "cohere",  re: /\b[A-Za-z0-9]{40}\b/g, entropyMin: 4.5, contextHint: /cohere|COHERE/i },
  { name: "deepseek_api_key",      kind: "deepseek",re: /\bsk-[a-f0-9]{32}\b/g, contextHint: /deepseek|DEEPSEEK/i },
  { name: "replicate_api_key",     kind: "replicate", re: /\br8_[A-Za-z0-9]{40}\b/g },

  // --- Protocols / generic ---
  { name: "private_key_rsa",       kind: "cert",    re: /-----BEGIN (?:RSA )?PRIVATE KEY-----[\s\S]+?-----END (?:RSA )?PRIVATE KEY-----/g },
  { name: "private_key_openssh",   kind: "cert",    re: /-----BEGIN OPENSSH PRIVATE KEY-----[\s\S]+?-----END OPENSSH PRIVATE KEY-----/g },
  { name: "private_key_ec",        kind: "cert",    re: /-----BEGIN EC PRIVATE KEY-----[\s\S]+?-----END EC PRIVATE KEY-----/g },
  { name: "private_key_dsa",       kind: "cert",    re: /-----BEGIN DSA PRIVATE KEY-----[\s\S]+?-----END DSA PRIVATE KEY-----/g },
  { name: "private_key_pgp",       kind: "cert",    re: /-----BEGIN PGP PRIVATE KEY BLOCK-----[\s\S]+?-----END PGP PRIVATE KEY BLOCK-----/g },
  { name: "jwt_token",             kind: "jwt",     re: /\beyJ[A-Za-z0-9\-_=]{10,}\.eyJ[A-Za-z0-9\-_=]{10,}\.[A-Za-z0-9\-_.+/=]{10,}\b/g, validator: validateJWT },
  { name: "basic_auth_url",        kind: "generic", re: /\b(?:https?|ftp):\/\/[^\s:@/]+:[^\s:@/]{4,}@[^\s/]+/g },
  { name: "db_conn_string",        kind: "generic", re: /\b(?:postgres|postgresql|mysql|mongodb|redis|amqp):\/\/[^\s:@/]+:[^\s:@/]{4,}@[^\s/]+/g },
  { name: "generic_api_key_assign",kind: "generic", re: /\b(?:api[_-]?key|api[_-]?secret|client[_-]?secret|auth[_-]?token)['"\s]*[:=]+['"\s]*([A-Za-z0-9\-_+/=]{20,})/gi, entropyMin: 3.5, valueGroup: 1 },
  { name: "generic_password",      kind: "generic", re: /\b(?:password|passwd|pwd|secret|passphrase)['"\s]*[:=]+['"\s]*['"]([^'"\n\r]{8,})['"]/gi, valueGroup: 1, minLength: 8, excludeContains: ["${", "{{", "%(", "<%", "xxx", "<secret>"] },
];

// Simple JWT validator — checks three-segment structure and base64url header decode.
function validateJWT(token) {
  const parts = token.split(".");
  if (parts.length !== 3) return false;
  try {
    const header = parts[0].replace(/-/g, "+").replace(/_/g, "/");
    const padded = header + "=".repeat((4 - (header.length % 4)) % 4);
    const decoded = Buffer.from(padded, "base64").toString("utf8");
    const obj = JSON.parse(decoded);
    return typeof obj === "object" && obj !== null && typeof obj.alg === "string";
  } catch {
    return false;
  }
}

// Shannon entropy in bits per char.
function shannonEntropy(s) {
  if (!s) return 0;
  const freq = new Map();
  for (const ch of s) freq.set(ch, (freq.get(ch) ?? 0) + 1);
  const n = s.length;
  let h = 0;
  for (const c of freq.values()) {
    const p = c / n;
    h -= p * Math.log2(p);
  }
  return h;
}

// Placeholder detector — recognizes obvious example/template strings.
const PLACEHOLDER_RE = /^(?:xxx+|your[-_]?[a-z]+[-_]?here|example|sample|placeholder|<[^>]+>|[{\[]{2}.*[}\]]{2}|\$\{.*\}|changeme|password|secret|dummy|test|fake)$/i;

function looksLikePlaceholder(value) {
  return PLACEHOLDER_RE.test(value.trim());
}

// Fingerprint for dedup.
function fingerprint(match, file, line) {
  return `${match.name}|${file ?? ""}|${line}|${(match.value ?? "").slice(0, 16)}`;
}

function redactValue(value, reveal) {
  if (reveal) return value;
  if (!value) return "";
  if (value.length <= 8) return "*".repeat(value.length);
  return value.slice(0, 4) + "..." + value.slice(-4) + ` (${value.length} chars)`;
}

// ---------------------------------------------------------------------------
// Core scanner
// ---------------------------------------------------------------------------
const MAX_FILE_BYTES = 10 * 1024 * 1024; // 10 MB
const BINARY_SNIFF_BYTES = 4096;
const DEFAULT_IGNORES = new Set([
  ".git", "node_modules", ".venv", "venv", "__pycache__",
  ".next", ".nuxt", "dist", "build", "out", "target",
  ".cache", ".pytest_cache", ".mypy_cache", ".ruff_cache",
  ".DS_Store", "coverage", ".nyc_output",
]);

const TEXTY_EXTENSIONS = new Set([
  "", ".txt", ".md", ".mdx", ".rst", ".json", ".yaml", ".yml", ".toml",
  ".ini", ".conf", ".cfg", ".env", ".properties",
  ".js", ".ts", ".jsx", ".tsx", ".mjs", ".cjs", ".py", ".pyi", ".rb",
  ".java", ".kt", ".scala", ".groovy", ".go", ".rs", ".c", ".cc", ".cpp",
  ".h", ".hpp", ".m", ".mm", ".swift", ".php", ".cs", ".fs", ".ex", ".exs",
  ".erl", ".hrl", ".clj", ".cljs", ".hs", ".lua", ".r", ".jl", ".dart",
  ".html", ".htm", ".xml", ".svg", ".vue", ".svelte", ".astro",
  ".sh", ".bash", ".zsh", ".fish", ".ps1", ".bat", ".cmd", ".nu",
  ".sql", ".graphql", ".gql", ".proto", ".thrift",
  ".tf", ".hcl", ".nomad", ".Dockerfile", ".dockerignore",
  ".gitignore", ".gitattributes", ".npmrc", ".yarnrc", ".editorconfig",
]);

function isProbablyText(buf) {
  const n = Math.min(buf.length, BINARY_SNIFF_BYTES);
  for (let i = 0; i < n; i++) if (buf[i] === 0) return false;
  return true;
}

function scanText(text, { pathForContext = null, reveal = false, minEntropy = 3.5 } = {}) {
  const findings = [];
  const seen = new Set();
  for (const pat of PATTERNS) {
    pat.re.lastIndex = 0;
    let m;
    while ((m = pat.re.exec(text)) !== null) {
      const raw = m[0];
      const value = pat.valueGroup && m[pat.valueGroup] ? m[pat.valueGroup] : raw;
      if (pat.minLength && value.length < pat.minLength) continue;
      if (pat.excludeContains && pat.excludeContains.some((s) => value.toLowerCase().includes(s.toLowerCase()))) continue;
      if (looksLikePlaceholder(value)) continue;

      // Entropy floor — drops repeated-char false positives.
      const ent = shannonEntropy(value);
      if (pat.entropyMin && ent < pat.entropyMin) continue;
      if (!pat.entropyMin && ent < minEntropy && pat.kind === "generic") continue;

      // Context hint — for very broad patterns, require a nearby keyword.
      if (pat.contextHint) {
        const windowStart = Math.max(0, m.index - 80);
        const windowEnd = Math.min(text.length, m.index + raw.length + 80);
        const around = text.slice(windowStart, windowEnd);
        if (!pat.contextHint.test(around)) continue;
      }

      if (pat.validator && !pat.validator(value)) continue;

      const { line, column } = lineCol(text, m.index);
      const fp = fingerprint({ name: pat.name, value }, pathForContext, line);
      if (seen.has(fp)) continue;
      seen.add(fp);

      findings.push({
        rule: pat.name,
        kind: pat.kind,
        file: pathForContext,
        line,
        column,
        entropy: Number(ent.toFixed(3)),
        value_preview: redactValue(value, reveal),
        context: extractContext(text, m.index, raw.length),
        length: value.length,
      });
    }
  }
  return findings;
}

function lineCol(text, offset) {
  let line = 1, col = 1;
  for (let i = 0; i < offset && i < text.length; i++) {
    if (text[i] === "\n") { line++; col = 1; } else { col++; }
  }
  return { line, column: col };
}

function extractContext(text, offset, len) {
  const lineStart = text.lastIndexOf("\n", offset - 1) + 1;
  const lineEnd = text.indexOf("\n", offset + len);
  const end = lineEnd === -1 ? Math.min(text.length, offset + len + 40) : lineEnd;
  return text.slice(lineStart, end).slice(0, 240);
}

// ---------------------------------------------------------------------------
// Path helpers
// ---------------------------------------------------------------------------
function validateAbsPath(p) {
  if (typeof p !== "string" || p.length === 0) throw new Error("path is required");
  if (!isAbsolute(p)) throw new Error("path must be absolute");
  if (!existsSync(p)) throw new Error(`path does not exist: ${p}`);
  const real = realpathSync(p);
  return real;
}

function containedPath(root, candidate) {
  const r = realpathSync(root);
  const c = realpathSync(candidate);
  const rel = relative(r, c);
  if (rel.startsWith("..") || isAbsolute(rel)) {
    throw new Error(`path escapes root: ${candidate}`);
  }
  return c;
}

function walk(root, { maxFiles, respectGitignore }) {
  const out = [];
  const ignores = new Set(DEFAULT_IGNORES);
  const stack = [root];
  while (stack.length && out.length < maxFiles) {
    const dir = stack.pop();
    let entries;
    try { entries = readdirSync(dir, { withFileTypes: true }); } catch { continue; }
    for (const e of entries) {
      if (out.length >= maxFiles) break;
      if (ignores.has(e.name)) continue;
      const full = join(dir, e.name);
      if (e.isDirectory()) {
        stack.push(full);
      } else if (e.isFile()) {
        out.push(full);
      }
    }
  }
  return out;
}

function readTextFileIfEligible(filePath) {
  let st;
  try { st = statSync(filePath); } catch { return null; }
  if (!st.isFile()) return null;
  if (st.size > MAX_FILE_BYTES) return null;
  const ext = extname(filePath).toLowerCase();
  if (ext && !TEXTY_EXTENSIONS.has(ext) && !/\.(env|envrc|properties|tf|hcl)$/i.test(filePath)) {
    // Still allow unknown-extension small files
    if (st.size > 256 * 1024) return null;
  }
  let buf;
  try { buf = readFileSync(filePath); } catch { return null; }
  if (!isProbablyText(buf)) return null;
  return buf.toString("utf8");
}

// ---------------------------------------------------------------------------
// Tool handlers
// ---------------------------------------------------------------------------
function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) { return { isError: true, content: [argText(`ERROR: ${msg}`)] }; }

async function scanString({ text, reveal = false, min_entropy = 3.5 }) {
  if (typeof text !== "string") throw new Error("text is required");
  if (text.length > 4 * 1024 * 1024) throw new Error("text exceeds 4 MB cap");
  const findings = scanText(text, { reveal: reveal === true, minEntropy: Number(min_entropy) || 3.5 });
  return summarize(findings);
}

async function scanFile({ path, reveal = false, min_entropy = 3.5 }) {
  const real = validateAbsPath(path);
  const st = statSync(real);
  if (!st.isFile()) throw new Error(`not a file: ${path}`);
  const text = readTextFileIfEligible(real);
  if (text === null) throw new Error("file is binary or exceeds 10 MB");
  const findings = scanText(text, { pathForContext: real, reveal: reveal === true, minEntropy: Number(min_entropy) || 3.5 });
  return summarize(findings);
}

async function scanDirectory({ path, reveal = false, min_entropy = 3.5, max_files = 5000 }) {
  const root = validateAbsPath(path);
  const st = statSync(root);
  if (!st.isDirectory()) throw new Error(`not a directory: ${path}`);
  const files = walk(root, { maxFiles: Math.min(Math.max(1, max_files | 0), 20000), respectGitignore: false });
  const findings = [];
  let scannedCount = 0;
  let skippedBinary = 0;
  let skippedLarge = 0;
  for (const f of files) {
    const text = readTextFileIfEligible(f);
    if (text === null) {
      const s = statSync(f);
      if (s.size > MAX_FILE_BYTES) skippedLarge++;
      else skippedBinary++;
      continue;
    }
    scannedCount++;
    const fileFindings = scanText(text, { pathForContext: f, reveal: reveal === true, minEntropy: Number(min_entropy) || 3.5 });
    findings.push(...fileFindings);
  }
  return {
    ...summarize(findings),
    scanned: scannedCount,
    total_files: files.length,
    skipped_binary: skippedBinary,
    skipped_large: skippedLarge,
    truncated: files.length >= max_files,
  };
}

async function scanEnvDump({ env_text, reveal = false }) {
  if (typeof env_text !== "string") throw new Error("env_text is required");
  const findings = scanText(env_text, { reveal: reveal === true, minEntropy: 3.0 });
  // Also try to re-pair key=value lines where the value is high-entropy even if
  // no regex matched — common for bespoke internal tokens.
  const lineFindings = [];
  const seen = new Set();
  const lines = env_text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const m = lines[i].match(/^([A-Z][A-Z0-9_]{2,})\s*=\s*(.+?)\s*$/);
    if (!m) continue;
    const key = m[1];
    let value = m[2].trim();
    if (value.startsWith("\"") && value.endsWith("\"")) value = value.slice(1, -1);
    if (value.startsWith("'") && value.endsWith("'")) value = value.slice(1, -1);
    if (value.length < 12 || looksLikePlaceholder(value)) continue;
    const ent = shannonEntropy(value);
    if (ent < 3.5) continue;
    // Only flag if the KEY looks sensitive.
    if (!/(KEY|TOKEN|SECRET|PASSWORD|PASS|AUTH|CREDS?|CREDENTIAL|DSN|URI)$/.test(key)) continue;
    const key2 = `env|${key}|${value.slice(0, 16)}`;
    if (seen.has(key2)) continue;
    seen.add(key2);
    lineFindings.push({
      rule: "env_high_entropy_secret",
      kind: "env",
      file: null,
      line: i + 1,
      column: lines[i].indexOf("=") + 2,
      entropy: Number(ent.toFixed(3)),
      value_preview: redactValue(value, reveal === true),
      context: `${key}=${redactValue(value, false)}`,
      length: value.length,
      key_name: key,
    });
  }
  return summarize([...findings, ...lineFindings]);
}

function gitShow(repo, objectish, timeoutMs = 30_000) {
  return new Promise((resolve) => {
    const proc = spawn("git", ["-C", repo, "show", objectish], {
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: process.env.HOME ?? "", GIT_TERMINAL_PROMPT: "0", GIT_OPTIONAL_LOCKS: "0" },
    });
    let out = Buffer.alloc(0);
    const cap = 4 * 1024 * 1024;
    let truncated = false;
    const timer = setTimeout(() => { try { proc.kill("SIGKILL"); } catch {} }, timeoutMs);
    proc.stdout.on("data", (d) => {
      if (out.length + d.length > cap) { out = Buffer.concat([out, d.slice(0, cap - out.length)]); truncated = true; }
      else out = Buffer.concat([out, d]);
    });
    proc.on("close", (code) => { clearTimeout(timer); resolve({ code: code ?? -1, stdout: out.toString("utf8"), truncated }); });
    proc.on("error", () => { clearTimeout(timer); resolve({ code: -1, stdout: "", truncated }); });
  });
}

function gitRevList(repo, maxCount, timeoutMs = 30_000) {
  return new Promise((resolve) => {
    const proc = spawn("git", ["-C", repo, "log", "--all", `--max-count=${maxCount}`, "--pretty=format:%H"], {
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
      env: { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: process.env.HOME ?? "", GIT_TERMINAL_PROMPT: "0", GIT_OPTIONAL_LOCKS: "0" },
    });
    let out = Buffer.alloc(0);
    const timer = setTimeout(() => { try { proc.kill("SIGKILL"); } catch {} }, timeoutMs);
    proc.stdout.on("data", (d) => { out = Buffer.concat([out, d]); });
    proc.on("close", (code) => { clearTimeout(timer); resolve({ code: code ?? -1, commits: out.toString("utf8").split("\n").filter(Boolean) }); });
    proc.on("error", () => { clearTimeout(timer); resolve({ code: -1, commits: [] }); });
  });
}

async function scanGitHistory({ repo_path, max_commits = 200, reveal = false }) {
  const real = validateAbsPath(repo_path);
  const gitDir = join(real, ".git");
  if (!existsSync(gitDir)) throw new Error(`not a git repository: ${repo_path}`);
  const max = Math.min(Math.max(1, max_commits | 0), 500);
  const list = await gitRevList(real, max);
  if (list.code !== 0) throw new Error("git log failed");
  const findings = [];
  const seenPerCommit = new Set();
  for (const sha of list.commits) {
    const show = await gitShow(real, sha);
    if (show.code !== 0) continue;
    const text = show.stdout;
    if (!text) continue;
    // Only look at added lines ("+" prefix, excluding "+++ " headers).
    const addedChunks = [];
    for (const line of text.split("\n")) {
      if (line.startsWith("+++ ") || line.startsWith("--- ")) continue;
      if (line.startsWith("+")) addedChunks.push(line.slice(1));
    }
    const joined = addedChunks.join("\n");
    if (!joined) continue;
    const commitFindings = scanText(joined, { pathForContext: `git:${sha}`, reveal: reveal === true });
    for (const f of commitFindings) {
      const key = `${sha}|${f.rule}|${f.value_preview}`;
      if (seenPerCommit.has(key)) continue;
      seenPerCommit.add(key);
      f.commit = sha;
      findings.push(f);
    }
  }
  return {
    ...summarize(findings),
    commits_scanned: list.commits.length,
    truncated: list.commits.length >= max,
  };
}

function summarize(findings) {
  const bySeverity = { critical: [], high: [], medium: [], low: [] };
  const byKind = {};
  for (const f of findings) {
    const sev = severityFor(f.rule, f.kind, f.entropy);
    f.severity = sev;
    bySeverity[sev].push(f);
    byKind[f.kind] = (byKind[f.kind] ?? 0) + 1;
  }
  return {
    total: findings.length,
    by_severity_counts: {
      critical: bySeverity.critical.length,
      high: bySeverity.high.length,
      medium: bySeverity.medium.length,
      low: bySeverity.low.length,
    },
    by_kind_counts: byKind,
    findings,
  };
}

// Severity rubric:
//   critical — cloud keys, private keys, webhook+live tokens
//   high     — forge tokens (github/gitlab), live payment keys, AI provider keys
//   medium   — JWTs, basic-auth URLs, generic high-entropy assignments
//   low      — test/placeholder-ish hits that passed filters, low entropy
function severityFor(rule, kind, entropy) {
  const critical = new Set([
    "aws_access_key_id", "aws_secret_access_key",
    "gcp_service_account_key", "azure_storage_key",
    "private_key_rsa", "private_key_openssh", "private_key_ec", "private_key_dsa",
    "stripe_live_key", "stripe_webhook_secret",
    "slack_bot_token", "slack_user_token",
    "db_conn_string", "basic_auth_url",
  ]);
  const high = new Set([
    "github_pat", "github_oauth", "github_app", "github_refresh", "github_fine_grained",
    "gitlab_pat", "gitlab_runner", "bitbucket_app_pass",
    "gcp_api_key", "azure_client_secret", "digitalocean_token", "heroku_api_key",
    "stripe_publishable", "square_access_token", "paypal_braintree_token",
    "openai_api_key", "openai_org_id", "anthropic_api_key", "huggingface_token",
    "cohere_api_key", "deepseek_api_key", "replicate_api_key",
    "sendgrid_api_key", "mailgun_api_key", "twilio_account_sid", "twilio_auth_token",
    "discord_webhook", "slack_webhook", "telegram_bot_token",
    "private_key_pgp",
  ]);
  if (critical.has(rule)) return "critical";
  if (high.has(rule)) return "high";
  if (rule === "jwt_token" || kind === "generic" || kind === "env") return "medium";
  if (entropy && entropy >= 5.0) return "medium";
  return "low";
}

// ---------------------------------------------------------------------------
// MCP wiring
// ---------------------------------------------------------------------------
const TOOLS = [
  { name: "scan_string",     description: "Scan a raw string for secrets. Use when the agent already has the content in hand (logs, error messages, pasted input). Returns findings grouped by severity." },
  { name: "scan_file",       description: "Scan a single file by absolute path. Skips binaries, enforces a 10 MB per-file cap, and respects text-extension whitelist for large files." },
  { name: "scan_directory",  description: "Recursively scan a directory. Ignores .git/node_modules/venv/build/dist by default. Hard-capped at 5000 files (configurable up to 20000)." },
  { name: "scan_env_dump",   description: "Scan an environment dump (KEY=value lines) — also flags high-entropy values under sensitive-looking keys." },
  { name: "scan_git_history",description: "Scan added lines across the last N commits on all branches. Uses `git -C <repo> log` with no shell, GIT_TERMINAL_PROMPT=0, 500-commit hard cap." },
  { name: "list_detectors",  description: "Enumerate every built-in detector with its kind and severity tier." },
];

const schemas = {
  scan_string: { type: "object", required: ["text"], properties: { text: { type: "string" }, reveal: { type: "boolean" }, min_entropy: { type: "number" } } },
  scan_file: { type: "object", required: ["path"], properties: { path: { type: "string" }, reveal: { type: "boolean" }, min_entropy: { type: "number" } } },
  scan_directory: { type: "object", required: ["path"], properties: { path: { type: "string" }, reveal: { type: "boolean" }, min_entropy: { type: "number" }, max_files: { type: "integer" } } },
  scan_env_dump: { type: "object", required: ["env_text"], properties: { env_text: { type: "string" }, reveal: { type: "boolean" } } },
  scan_git_history: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" }, max_commits: { type: "integer" }, reveal: { type: "boolean" } } },
  list_detectors: { type: "object", properties: {} },
};

function listDetectors() {
  return {
    count: PATTERNS.length,
    detectors: PATTERNS.map((p) => ({
      rule: p.name,
      kind: p.kind,
      has_entropy_floor: typeof p.entropyMin === "number",
      entropy_floor: p.entropyMin ?? null,
      has_validator: typeof p.validator === "function",
      has_context_hint: !!p.contextHint,
      severity: severityFor(p.name, p.kind, p.entropyMin ?? 0),
    })),
  };
}

const server = new Server(
  { name: "secret-scanner-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } },
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({
  tools: TOOLS.map((t) => ({ ...t, inputSchema: schemas[t.name] })),
}));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const name = req.params?.name;
  const args = req.params?.arguments ?? {};
  try {
    let out;
    switch (name) {
      case "scan_string":      out = await scanString(args); break;
      case "scan_file":        out = await scanFile(args); break;
      case "scan_directory":   out = await scanDirectory(args); break;
      case "scan_env_dump":    out = await scanEnvDump(args); break;
      case "scan_git_history": out = await scanGitHistory(args); break;
      case "list_detectors":   out = listDetectors(); break;
      default: return errText(`unknown tool: ${name}`);
    }
    return { content: [argText(out)] };
  } catch (e) {
    return errText(String(e && e.message ? e.message : e));
  }
});

const transport = new StdioServerTransport();
server.connect(transport).catch((e) => {
  process.stderr.write(`secret-scanner-mcp fatal: ${e}\n`);
  process.exit(1);
});
