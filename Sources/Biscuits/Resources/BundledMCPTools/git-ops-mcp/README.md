# git-ops-mcp

Git intelligence MCP server. Wraps the system `git` CLI with argv-only spawn, ref-injection hardening, output-size caps, and per-command timeouts.

## Why this exists

Generic "run git" tools expose every flag git has — including `--upload-pack=`, `--receive-pack=`, and other option-smuggling vectors (see CVE-2018-17456). This server exposes a curated set of high-value workflows (blame-with-churn, PR backlog, bisect automation, release notes) with every input validated before it reaches git.

## Tools

| Tool | Purpose |
|------|---------|
| `git_status` | Branch + ahead/behind + dirty summary (counts, not a porcelain dump). |
| `git_blame_churn` | Blame a file AND its total-edits count — shows which blamed lines sit in volatile code. |
| `git_log_graph` | Recent history with graph topology. Optional `path` / `since` filters. |
| `git_hot_files` | Top N most-edited files across the last K commits. Surfaces review-worthy code. |
| `git_author_stats` | Per-author commit counts. Optional `since`. |
| `git_diff_range` | Three-dot diff between two refs. Stat summary + optional full patch (capped at 512 KB). |
| `git_pr_stats` | Every branch ahead of `main` with commits-ahead, last author, last subject. PR backlog at a glance. |
| `git_release_notes` | Grouped changelog between two refs, bucketed by conventional-commits prefix (feat/fix/perf/...). |
| `git_bisect_probe` | Binary-search a commit range for a regressor by running an argv-only test command at each midpoint. |
| `git_conflict_summary` | List conflicting files during a merge or rebase. |
| `git_tag_create` | Create an annotated tag (write; opt-in). |

## Safety

- **No shell interpretation.** Every git invocation uses `spawn("git", ["-C", repo, ...args], { shell: false })`. There is no string concatenation and no `/bin/sh`.
- **Ref validation.** Every ref input passes through `isSafeRef` — rejects leading dash (blocks `--upload-pack=` and friends), restricts to `[A-Za-z0-9/._\-@+~^]`, bans `..`, bans `.lock` suffix.
- **Path validation.** File paths are repo-relative, no `..`, no control characters.
- **Repo validation.** `repo_path` must exist, be a directory, resolve to a real path (symlink-escape check), and contain `.git/`.
- **No credentials.** `GIT_TERMINAL_PROMPT=0` and `GIT_OPTIONAL_LOCKS=0` prevent interactive prompts and extra locks.
- **Output cap.** 2 MB cap on stdout; diff-patch output capped at 512 KB.
- **Default read-only.** Only `git_tag_create` mutates state; every other tool is read-only. The bisect tool does `checkout --detach` but restores original `HEAD` at the end.

## Install

```bash
cd "MCP tool/git-ops-mcp"
npm install
```

## Run

```bash
node src/index.js
```

Wires up to any MCP-speaking client over stdio.
