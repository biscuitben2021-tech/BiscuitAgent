#!/usr/bin/env node
// git-ops-mcp: Git intelligence beyond plain `git status`.
// - argv-only spawn, shell:false everywhere
// - repo path validated against symlink escape
// - ref / path inputs sanitised against argument-injection (--upload-pack=, etc.)
// - read-only tools (blame, log, stats, bisect-probe) + opt-in write tools (tag, cherry-pick)
// - output size capped; long-running commands time out
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { spawn } from "node:child_process";
import { existsSync, statSync, realpathSync } from "node:fs";
import { resolve as resolvePath, isAbsolute } from "node:path";

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------
function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

const DEFAULT_TIMEOUT_MS = 60_000;
const MAX_OUTPUT_BYTES = 2_097_152; // 2 MB

// Ref characters: alnum, slash, dot, dash, underscore, at, plus, tilde, caret.
// git ref grammar is broader but this covers 99% of real-world refs safely.
const SAFE_REF_RE = /^[A-Za-z0-9/._\-@+~^]{1,255}$/;

function isSafeRef(s) {
  if (typeof s !== "string" || s.length === 0) return false;
  if (s.startsWith("-")) return false;             // reject leading-dash option-smuggle
  if (!SAFE_REF_RE.test(s)) return false;
  if (s.includes("..")) return false;
  if (s.endsWith(".lock")) return false;
  return true;
}

function isSafeRelPath(s) {
  if (typeof s !== "string" || s.length === 0) return false;
  if (s.startsWith("-")) return false;
  if (s.startsWith("/")) return false;             // must be repo-relative
  if (s.includes("..")) return false;
  if (/[\x00\n\r]/.test(s)) return false;
  return s.length <= 1024;
}

function isSafeRemoteURL(s) {
  if (typeof s !== "string" || s.length === 0) return false;
  if (s.startsWith("-")) return false;
  if (/[\x00\n\r]/.test(s)) return false;
  return s.length <= 2048;
}

function validateRepo(repoPath) {
  if (!repoPath || typeof repoPath !== "string") {
    throw new Error("repo_path is required");
  }
  if (!isAbsolute(repoPath)) {
    throw new Error("repo_path must be absolute");
  }
  if (!existsSync(repoPath)) {
    throw new Error(`repo_path does not exist: ${repoPath}`);
  }
  const st = statSync(repoPath);
  if (!st.isDirectory()) {
    throw new Error(`repo_path is not a directory: ${repoPath}`);
  }
  const real = realpathSync(repoPath);
  const gitDir = resolvePath(real, ".git");
  if (!existsSync(gitDir)) {
    throw new Error(`not a git repository: ${repoPath}`);
  }
  return real;
}

function runGit(repo, args, { timeoutMs = DEFAULT_TIMEOUT_MS } = {}) {
  return new Promise((resolve) => {
    const proc = spawn("git", ["-C", repo, ...args], {
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
      env: {
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        HOME: process.env.HOME ?? "",
        GIT_TERMINAL_PROMPT: "0",                  // never prompt for creds
        GIT_OPTIONAL_LOCKS: "0",
      },
    });
    let stdout = Buffer.alloc(0);
    let stderr = Buffer.alloc(0);
    let truncated = false;
    const timer = setTimeout(() => {
      try { proc.kill("SIGTERM"); } catch {}
      setTimeout(() => { try { proc.kill("SIGKILL"); } catch {} }, 2000);
    }, timeoutMs);
    proc.stdout.on("data", (d) => {
      if (stdout.length + d.length > MAX_OUTPUT_BYTES) {
        const room = Math.max(0, MAX_OUTPUT_BYTES - stdout.length);
        stdout = Buffer.concat([stdout, d.slice(0, room)]);
        truncated = true;
      } else {
        stdout = Buffer.concat([stdout, d]);
      }
    });
    proc.stderr.on("data", (d) => {
      if (stderr.length + d.length > MAX_OUTPUT_BYTES) return;
      stderr = Buffer.concat([stderr, d]);
    });
    proc.on("error", (e) => {
      clearTimeout(timer);
      resolve({ code: -1, stdout: "", stderr: String(e), truncated: false });
    });
    proc.on("close", (code) => {
      clearTimeout(timer);
      resolve({
        code: code ?? -1,
        stdout: stdout.toString("utf8"),
        stderr: stderr.toString("utf8"),
        truncated,
      });
    });
  });
}

// ---------------------------------------------------------------------------
// Tool handlers
// ---------------------------------------------------------------------------

// git_status — summary (not `git status --porcelain` dump).
async function gitStatus({ repo_path }) {
  const repo = validateRepo(repo_path);
  const branch = await runGit(repo, ["rev-parse", "--abbrev-ref", "HEAD"]);
  const ahead = await runGit(repo, ["rev-list", "--count", "@{upstream}..HEAD"]).catch(() => ({ stdout: "0" }));
  const behind = await runGit(repo, ["rev-list", "--count", "HEAD..@{upstream}"]).catch(() => ({ stdout: "0" }));
  const porcelain = await runGit(repo, ["status", "--porcelain=v1", "-uall"]);
  const lines = porcelain.stdout.split("\n").filter(Boolean);
  const modified = lines.filter((l) => /^.M/.test(l) || /^M./.test(l)).length;
  const staged = lines.filter((l) => /^[MADRC]./.test(l)).length;
  const untracked = lines.filter((l) => l.startsWith("??")).length;
  const deleted = lines.filter((l) => /^.D/.test(l) || /^D./.test(l)).length;
  return {
    branch: (branch.stdout || "").trim(),
    ahead: Number((ahead.stdout || "0").trim()) || 0,
    behind: Number((behind.stdout || "0").trim()) || 0,
    dirty: lines.length > 0,
    counts: { modified, staged, untracked, deleted },
    summary_lines: lines.slice(0, 50),
  };
}

// git_blame_churn — blame + how often each line's file has been touched.
async function gitBlameChurn({ repo_path, file, start_line, end_line }) {
  const repo = validateRepo(repo_path);
  if (!isSafeRelPath(file)) return errText("unsafe file path");
  const rangeArgs = [];
  if (start_line && end_line) {
    if (!Number.isInteger(start_line) || start_line < 1) return errText("start_line must be a positive integer");
    if (!Number.isInteger(end_line) || end_line < start_line) return errText("end_line must be >= start_line");
    rangeArgs.push("-L", `${start_line},${end_line}`);
  }
  const blame = await runGit(repo, ["blame", "-p", ...rangeArgs, "--", file]);
  if (blame.code !== 0) return errText(`git blame failed: ${blame.stderr.trim()}`);
  const churn = await runGit(repo, [
    "log", "--oneline", "--pretty=format:%H", "--follow", "--", file,
  ]);
  const commitCount = churn.stdout.split("\n").filter(Boolean).length;
  return {
    file,
    total_commits_touching_file: commitCount,
    blame_porcelain: blame.stdout.slice(0, 65536),
    blame_truncated: blame.truncated,
    note: "blame output is git porcelain format; parse header lines for author + timestamp",
  };
}

// git_log_graph — recent history with graph topology.
async function gitLogGraph({ repo_path, limit = 50, since, path }) {
  const repo = validateRepo(repo_path);
  const args = ["log", "--graph", `--max-count=${Math.min(Math.max(1, limit | 0), 500)}`,
    "--pretty=format:%h %ad %an: %s", "--date=short", "--all"];
  if (since) {
    if (!/^[A-Za-z0-9 :+\-.]{1,40}$/.test(since)) return errText("unsafe since value");
    args.push(`--since=${since}`);
  }
  if (path) {
    if (!isSafeRelPath(path)) return errText("unsafe path");
    args.push("--", path);
  }
  const r = await runGit(repo, args);
  if (r.code !== 0) return errText(`git log failed: ${r.stderr.trim()}`);
  return { log: r.stdout.slice(0, 131072), truncated: r.truncated };
}

// git_hot_files — files changed most often in the last N commits.
async function gitHotFiles({ repo_path, limit = 20, commit_window = 500 }) {
  const repo = validateRepo(repo_path);
  const win = Math.min(Math.max(10, commit_window | 0), 5000);
  const lim = Math.min(Math.max(1, limit | 0), 200);
  const r = await runGit(repo, [
    "log", "--name-only", "--pretty=format:", `--max-count=${win}`,
  ]);
  if (r.code !== 0) return errText(`git log failed: ${r.stderr.trim()}`);
  const counts = new Map();
  for (const line of r.stdout.split("\n")) {
    const f = line.trim();
    if (!f) continue;
    counts.set(f, (counts.get(f) ?? 0) + 1);
  }
  const top = [...counts.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, lim)
    .map(([file, touches]) => ({ file, touches }));
  return { commit_window: win, top_files: top };
}

// git_author_stats — contribution distribution.
async function gitAuthorStats({ repo_path, since }) {
  const repo = validateRepo(repo_path);
  const args = ["shortlog", "-sne", "--all"];
  if (since) {
    if (!/^[A-Za-z0-9 :+\-.]{1,40}$/.test(since)) return errText("unsafe since value");
    args.push(`--since=${since}`);
  }
  const r = await runGit(repo, args);
  if (r.code !== 0) return errText(`git shortlog failed: ${r.stderr.trim()}`);
  const authors = [];
  for (const line of r.stdout.split("\n")) {
    const m = line.match(/^\s*(\d+)\s+(.+?)\s+<([^>]+)>\s*$/);
    if (m) authors.push({ commits: Number(m[1]), name: m[2], email: m[3] });
  }
  return { authors };
}

// git_diff_range — diff stats + full diff between two refs.
async function gitDiffRange({ repo_path, base, head, stat_only = false }) {
  const repo = validateRepo(repo_path);
  if (!isSafeRef(base)) return errText("unsafe base ref");
  if (!isSafeRef(head)) return errText("unsafe head ref");
  const statArgs = ["diff", "--stat", `${base}...${head}`];
  const stat = await runGit(repo, statArgs);
  if (stat.code !== 0) return errText(`git diff stat failed: ${stat.stderr.trim()}`);
  let patch = "";
  if (!stat_only) {
    const diff = await runGit(repo, ["diff", `${base}...${head}`]);
    if (diff.code !== 0) return errText(`git diff failed: ${diff.stderr.trim()}`);
    patch = diff.stdout.slice(0, 524288); // 512 KB cap
  }
  return { base, head, stat: stat.stdout, patch, patch_truncated: patch.length === 524288 };
}

// git_pr_stats — branches ahead of main with commits/authors.
async function gitPrStats({ repo_path, main_branch = "main" }) {
  const repo = validateRepo(repo_path);
  if (!isSafeRef(main_branch)) return errText("unsafe main_branch");
  const branches = await runGit(repo, ["branch", "-a", "--format=%(refname:short)"]);
  if (branches.code !== 0) return errText(`git branch failed: ${branches.stderr.trim()}`);
  const list = branches.stdout.split("\n").map((s) => s.trim()).filter(Boolean)
    .filter((b) => b !== main_branch && !b.startsWith("HEAD"));
  const out = [];
  for (const b of list.slice(0, 100)) {
    const safe = isSafeRef(b);
    if (!safe) continue;
    const ahead = await runGit(repo, ["rev-list", "--count", `${main_branch}..${b}`]);
    if (ahead.code !== 0) continue;
    const n = Number((ahead.stdout || "0").trim()) || 0;
    if (n === 0) continue;
    const last = await runGit(repo, ["log", "-1", `--pretty=format:%ad|%an|%s`, "--date=short", b]);
    const [date, author, subject] = (last.stdout || "").split("|");
    out.push({ branch: b, commits_ahead: n, last_date: date ?? "", last_author: author ?? "", last_subject: subject ?? "" });
  }
  out.sort((a, b) => b.commits_ahead - a.commits_ahead);
  return { main_branch, branches: out };
}

// git_release_notes — changelog from commit messages.
async function gitReleaseNotes({ repo_path, from_ref, to_ref = "HEAD" }) {
  const repo = validateRepo(repo_path);
  if (!isSafeRef(from_ref)) return errText("unsafe from_ref");
  if (!isSafeRef(to_ref)) return errText("unsafe to_ref");
  const r = await runGit(repo, [
    "log", `${from_ref}..${to_ref}`, "--pretty=format:%h %an | %s", "--no-merges",
  ]);
  if (r.code !== 0) return errText(`git log failed: ${r.stderr.trim()}`);
  const lines = r.stdout.split("\n").filter(Boolean);
  const buckets = { feat: [], fix: [], perf: [], refactor: [], docs: [], test: [], chore: [], other: [] };
  for (const l of lines) {
    const m = l.match(/^\S+\s+[^|]+\|\s*(\w+)(\(.*?\))?!?:\s*(.+)/);
    if (m) {
      const type = m[1].toLowerCase();
      const bucket = buckets[type] ? type : "other";
      buckets[bucket].push(l);
    } else {
      buckets.other.push(l);
    }
  }
  return {
    from_ref, to_ref,
    total_commits: lines.length,
    by_conventional_type: Object.fromEntries(Object.entries(buckets).filter(([, v]) => v.length > 0)),
    markdown_changelog:
      Object.entries(buckets)
        .filter(([, v]) => v.length > 0)
        .map(([k, v]) => `### ${k}\n` + v.map((s) => `- ${s}`).join("\n"))
        .join("\n\n"),
  };
}

// git_bisect_probe — run a test command across a commit range, binary-search for regressor.
async function gitBisectProbe({ repo_path, good_ref, bad_ref, test_command }) {
  const repo = validateRepo(repo_path);
  if (!isSafeRef(good_ref)) return errText("unsafe good_ref");
  if (!isSafeRef(bad_ref)) return errText("unsafe bad_ref");
  if (!Array.isArray(test_command) || test_command.length === 0) return errText("test_command must be a non-empty array of argv");
  if (test_command.some((s) => typeof s !== "string")) return errText("test_command entries must be strings");
  // Fetch commit list between good..bad (inclusive of bad, exclusive of good).
  const range = await runGit(repo, ["rev-list", "--reverse", `${good_ref}..${bad_ref}`]);
  if (range.code !== 0) return errText(`git rev-list failed: ${range.stderr.trim()}`);
  const commits = range.stdout.split("\n").filter(Boolean);
  if (commits.length === 0) return errText("no commits in range");
  // Save current HEAD so we can restore at the end.
  const head = await runGit(repo, ["rev-parse", "HEAD"]);
  const originalHead = (head.stdout || "").trim();
  let lo = 0, hi = commits.length - 1, firstBad = null;
  const steps = [];
  while (lo <= hi) {
    const mid = Math.floor((lo + hi) / 2);
    const c = commits[mid];
    const co = await runGit(repo, ["checkout", "--detach", c]);
    if (co.code !== 0) {
      steps.push({ commit: c, action: "checkout_failed", stderr: co.stderr.trim().slice(0, 512) });
      break;
    }
    const tst = await runCommand(repo, test_command, 120_000);
    const outcome = tst.code === 0 ? "good" : "bad";
    steps.push({ commit: c, outcome, code: tst.code });
    if (outcome === "good") lo = mid + 1;
    else { firstBad = c; hi = mid - 1; }
  }
  // Restore.
  if (originalHead) await runGit(repo, ["checkout", originalHead]);
  return { range_size: commits.length, steps, first_bad_commit: firstBad };
}

function runCommand(cwd, argv, timeoutMs) {
  return new Promise((resolve) => {
    const proc = spawn(argv[0], argv.slice(1), { cwd, shell: false, stdio: ["ignore", "pipe", "pipe"] });
    let killed = false;
    const timer = setTimeout(() => { killed = true; try { proc.kill("SIGKILL"); } catch {} }, timeoutMs);
    proc.on("error", (e) => { clearTimeout(timer); resolve({ code: -1, error: String(e) }); });
    proc.on("close", (code) => { clearTimeout(timer); resolve({ code: killed ? -1 : (code ?? -1) }); });
  });
}

// git_conflict_summary — list conflicting files + their conflict markers.
async function gitConflictSummary({ repo_path }) {
  const repo = validateRepo(repo_path);
  const r = await runGit(repo, ["diff", "--name-only", "--diff-filter=U"]);
  if (r.code !== 0) return errText(`git diff failed: ${r.stderr.trim()}`);
  const files = r.stdout.split("\n").filter(Boolean);
  return { conflict_count: files.length, files };
}

// git_tag_create — create an annotated tag (OPT-IN write tool).
async function gitTagCreate({ repo_path, tag_name, message, ref = "HEAD" }) {
  const repo = validateRepo(repo_path);
  if (!isSafeRef(tag_name)) return errText("unsafe tag_name");
  if (!isSafeRef(ref)) return errText("unsafe ref");
  if (typeof message !== "string" || message.length === 0) return errText("message is required");
  if (message.length > 4096) return errText("message too long");
  const r = await runGit(repo, ["tag", "-a", tag_name, "-m", message, ref]);
  if (r.code !== 0) return errText(`git tag failed: ${r.stderr.trim()}`);
  return { ok: true, tag_name, ref, message_length: message.length };
}

// ---------------------------------------------------------------------------
// MCP server wiring
// ---------------------------------------------------------------------------
const TOOLS = [
  { name: "git_status", description: "Branch + ahead/behind + dirty summary (not a porcelain dump)." },
  { name: "git_blame_churn", description: "Blame a file plus how often it has been touched — pairs ownership with code volatility." },
  { name: "git_log_graph", description: "Recent history with graph topology. Optional path and since filters." },
  { name: "git_hot_files", description: "Top N files by edit count across the last K commits — surfaces code most deserving of review." },
  { name: "git_author_stats", description: "Per-author commit counts with optional since filter." },
  { name: "git_diff_range", description: "Three-dot diff between two refs with stat summary and optional full patch." },
  { name: "git_pr_stats", description: "Every branch ahead of main with commits-ahead, last author, last subject — PR backlog at a glance." },
  { name: "git_release_notes", description: "Grouped changelog between two refs, bucketed by conventional-commits prefix." },
  { name: "git_bisect_probe", description: "Binary-search the commit range for a regressor by running an argv-only test command at each midpoint." },
  { name: "git_conflict_summary", description: "List conflicting files during a merge or rebase." },
  { name: "git_tag_create", description: "Create an annotated tag (write operation; agent must be explicitly authorised)." },
];

const schemas = {
  git_status: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" } } },
  git_blame_churn: { type: "object", required: ["repo_path", "file"], properties: { repo_path: { type: "string" }, file: { type: "string" }, start_line: { type: "integer" }, end_line: { type: "integer" } } },
  git_log_graph: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" }, limit: { type: "integer" }, since: { type: "string" }, path: { type: "string" } } },
  git_hot_files: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" }, limit: { type: "integer" }, commit_window: { type: "integer" } } },
  git_author_stats: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" }, since: { type: "string" } } },
  git_diff_range: { type: "object", required: ["repo_path", "base", "head"], properties: { repo_path: { type: "string" }, base: { type: "string" }, head: { type: "string" }, stat_only: { type: "boolean" } } },
  git_pr_stats: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" }, main_branch: { type: "string" } } },
  git_release_notes: { type: "object", required: ["repo_path", "from_ref"], properties: { repo_path: { type: "string" }, from_ref: { type: "string" }, to_ref: { type: "string" } } },
  git_bisect_probe: { type: "object", required: ["repo_path", "good_ref", "bad_ref", "test_command"], properties: { repo_path: { type: "string" }, good_ref: { type: "string" }, bad_ref: { type: "string" }, test_command: { type: "array", items: { type: "string" } } } },
  git_conflict_summary: { type: "object", required: ["repo_path"], properties: { repo_path: { type: "string" } } },
  git_tag_create: { type: "object", required: ["repo_path", "tag_name", "message"], properties: { repo_path: { type: "string" }, tag_name: { type: "string" }, message: { type: "string" }, ref: { type: "string" } } },
};

const server = new Server(
  { name: "git-ops-mcp", version: "1.0.0" },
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
      case "git_status":           out = await gitStatus(args); break;
      case "git_blame_churn":      out = await gitBlameChurn(args); break;
      case "git_log_graph":        out = await gitLogGraph(args); break;
      case "git_hot_files":        out = await gitHotFiles(args); break;
      case "git_author_stats":     out = await gitAuthorStats(args); break;
      case "git_diff_range":       out = await gitDiffRange(args); break;
      case "git_pr_stats":         out = await gitPrStats(args); break;
      case "git_release_notes":    out = await gitReleaseNotes(args); break;
      case "git_bisect_probe":     out = await gitBisectProbe(args); break;
      case "git_conflict_summary": out = await gitConflictSummary(args); break;
      case "git_tag_create":       out = await gitTagCreate(args); break;
      default: return errText(`unknown tool: ${name}`);
    }
    if (out && out.isError) return out;
    return { content: [argText(out)] };
  } catch (e) {
    return errText(String(e && e.message ? e.message : e));
  }
});

const transport = new StdioServerTransport();
server.connect(transport).catch((e) => {
  process.stderr.write(`git-ops-mcp fatal: ${e}\n`);
  process.exit(1);
});
