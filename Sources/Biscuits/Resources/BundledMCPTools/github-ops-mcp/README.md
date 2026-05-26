# github-ops-mcp

GitHub operations MCP server — PRs, issues, releases, Actions runs, code search, reactions, raw GraphQL. REST + GraphQL via Node's built-in fetch.

## Why this exists

`gh` (the GitHub CLI) is great for humans and unsafe for agents — it accepts positional flags, auth lives in its own config, and there's no input validation on refs or identifiers. This server takes the same surface area, wraps every input through strict validators (owner/repo/ref regex, option-smuggle rejection), and reads the token from `GITHUB_TOKEN` — the standard env var — with no fallback to local config files.

## Auth

Set `GITHUB_TOKEN` to a personal access token or a fine-grained token with the scopes you need. The server refuses to start a request without it.

Optional: `GITHUB_OPS_ALLOW_MUTATIONS=1` to enable GraphQL mutations. Off by default.

## Tools

| Tool | Purpose |
|------|---------|
| `gh_repo_info` | Repo summary (stars, default branch, language, license, visibility, last push). |
| `gh_prs_list` | List PRs with filters (state, sort, direction, max_results) — paginated. |
| `gh_pr_view` | Full PR view — metadata + files + reviews + comment count in a single round. Body capped at 8 KB. |
| `gh_pr_create` | Open a PR. Validates head + base refs. |
| `gh_pr_comment` | Post an issue-level comment on a PR. |
| `gh_issues_list` | List issues (PRs filtered out). Labels, assignee, state. |
| `gh_issue_create` | Open an issue with labels + assignees. |
| `gh_code_search` | Code search over any repo you have access to. Uses GitHub's `q` syntax. |
| `gh_releases_list` | List releases. Per-release body capped at 2 KB. |
| `gh_release_create` | Create a release (draft by default). |
| `gh_actions_runs` | List Actions workflow runs, optional workflow_id scope, optional status filter. |
| `gh_compare_refs` | Compare two refs — ahead_by / behind_by / commits / files changed. |
| `gh_reaction_add` | Add a reaction (thumbs/heart/rocket/etc.) to an issue or PR review comment. |
| `gh_graphql` | Arbitrary GraphQL query. Mutations gated behind `GITHUB_OPS_ALLOW_MUTATIONS=1`. |

## Safety

- **No shell.** Every call is an HTTPS request through built-in `fetch`. There is no `gh`-CLI fork, no `git` fork, no shell at all.
- **Owner/repo validators.** `owner` must match `(?!-)[A-Za-z0-9\-]{1,39}`, `repo` must match `(?!-)[A-Za-z0-9._\-]{1,100}`.
- **Ref validators.** Every ref input (head, base, tag_name, target_commitish) passes `(?!-)[A-Za-z0-9/_.\-@+~^]{1,255}` AND `!includes("..")`. Leading-dash refs rejected — blocks the ref-as-option smuggling class.
- **Token via env only.** `GITHUB_TOKEN` is never written to disk, never logged, never returned in responses. The server throws if it's missing.
- **Response cap.** 4 MB hard cap on response bodies; oversized responses return `truncated: true` with a partial payload.
- **Timeout cap.** Per-request timeout capped at 120 seconds.
- **Pagination cap.** Paginated list endpoints stop at `max_results` OR at 5 pages × 100 per page, whichever is smaller — prevents runaway listings on monster repos.
- **Mutations off by default** for GraphQL. REST mutation endpoints are individually scoped (create PR / comment / release / issue / reaction only).
- **Rate-limit headers returned.** Every response carries `x-ratelimit-*` so the agent can back off on its own.

## Install

```bash
cd "MCP tool/github-ops-mcp"
npm install
```

## Run

```bash
export GITHUB_TOKEN=ghp_...
node src/index.js
```

## Typical flows

- **Triage:** `gh_prs_list state=open` → `gh_pr_view` each → `gh_pr_comment` on the ones that need questions.
- **Release cut:** `gh_compare_refs base=v1.0.0 head=main` → collect commits → `gh_release_create draft=true body=<notes>` → review in UI → publish.
- **CI watch:** `gh_actions_runs status=in_progress` → on failure, `gh_graphql` for the annotations.
- **Code archaeology:** `gh_code_search q="org:acme path:src/auth getUser"` → follow URLs.
