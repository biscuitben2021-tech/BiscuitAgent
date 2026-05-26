#!/usr/bin/env node
// github-ops-mcp — GitHub REST + GraphQL wrapper. Token from GITHUB_TOKEN env var only.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";

const API_BASE = "https://api.github.com";
const GRAPHQL_URL = "https://api.github.com/graphql";
const USER_AGENT = "github-ops-mcp/1.0";
const MAX_BODY = 4 * 1024 * 1024; // 4 MB cap
const DEFAULT_TIMEOUT_MS = 30_000;

function ok(obj) { return { content: [{ type: "text", text: JSON.stringify(obj, null, 2) }] }; }
function err(message, extra = {}) {
  return { isError: true, content: [{ type: "text", text: JSON.stringify({ error: message, ...extra }, null, 2) }] };
}

// ---- validators ----
// GitHub owner + repo: 1-39 chars, [A-Za-z0-9-_.], no leading dash, no option smuggle.
const OWNER_RE = /^(?=.{1,39}$)(?!-)[A-Za-z0-9\-]+$/;
const REPO_RE  = /^(?=.{1,100}$)(?!-)[A-Za-z0-9._\-]+$/;
// Ref: git-safe; reject leading dash (blocks option smuggling into ref-taking endpoints).
const REF_RE   = /^(?!-)[A-Za-z0-9/_.\-@+~^]{1,255}$/;

function validOwner(s) { return typeof s === "string" && OWNER_RE.test(s); }
function validRepo(s)  { return typeof s === "string" && REPO_RE.test(s);  }
function validRef(s)   { return typeof s === "string" && REF_RE.test(s) && !s.includes(".."); }
function validNumber(n, { min = 1, max = 2**31 - 1 } = {}) { return typeof n === "number" && Number.isInteger(n) && n >= min && n <= max; }

function requireToken() {
  const t = process.env.GITHUB_TOKEN;
  if (!t || typeof t !== "string" || t.length < 8) {
    throw new Error("GITHUB_TOKEN env var not set — export a personal access token or fine-grained token before starting the server");
  }
  return t;
}

async function ghRequest({ method = "GET", path, query, body, token, accept = "application/vnd.github+json", timeout_ms = DEFAULT_TIMEOUT_MS }) {
  if (typeof path !== "string" || !path.startsWith("/")) throw new Error("path must start with /");
  const url = new URL(API_BASE + path);
  if (query && typeof query === "object") {
    for (const [k, v] of Object.entries(query)) {
      if (v === undefined || v === null) continue;
      url.searchParams.set(k, String(v));
    }
  }
  const controller = new AbortController();
  const t = setTimeout(() => controller.abort(), Math.min(timeout_ms, 120_000));
  const headers = {
    "accept": accept,
    "user-agent": USER_AGENT,
    "authorization": `Bearer ${token}`,
    "x-github-api-version": "2022-11-28",
  };
  const init = { method, headers, signal: controller.signal };
  if (body !== undefined) {
    headers["content-type"] = "application/json";
    init.body = JSON.stringify(body);
  }
  let resp;
  try { resp = await fetch(url.toString(), init); }
  finally { clearTimeout(t); }

  const rateHeaders = {};
  for (const h of ["x-ratelimit-limit","x-ratelimit-remaining","x-ratelimit-reset","x-ratelimit-used","x-ratelimit-resource","retry-after"]) {
    const v = resp.headers.get(h);
    if (v) rateHeaders[h] = v;
  }

  const reader = resp.body ? resp.body.getReader() : null;
  let received = 0;
  const chunks = [];
  let truncated = false;
  if (reader) {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      received += value.byteLength;
      if (received > MAX_BODY) { truncated = true; break; }
      chunks.push(value);
    }
  }
  const raw = Buffer.concat(chunks.map(c => Buffer.from(c))).toString("utf8");
  let parsed;
  try { parsed = raw ? JSON.parse(raw) : null; } catch { parsed = raw; }

  if (!resp.ok) {
    const messageTrim = typeof parsed === "object" && parsed?.message ? parsed.message : (typeof parsed === "string" ? parsed.slice(0, 500) : "http error");
    return { ok: false, status: resp.status, error: messageTrim, rate: rateHeaders, body: parsed };
  }
  return { ok: true, status: resp.status, rate: rateHeaders, truncated, body: parsed };
}

async function ghGraphQL({ query, variables, token, timeout_ms = DEFAULT_TIMEOUT_MS }) {
  if (typeof query !== "string" || !query.trim()) throw new Error("query required");
  const controller = new AbortController();
  const t = setTimeout(() => controller.abort(), Math.min(timeout_ms, 120_000));
  let resp;
  try {
    resp = await fetch(GRAPHQL_URL, {
      method: "POST",
      headers: {
        "accept": "application/vnd.github+json",
        "user-agent": USER_AGENT,
        "authorization": `Bearer ${token}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({ query, variables: variables || {} }),
      signal: controller.signal,
    });
  } finally { clearTimeout(t); }
  const raw = await resp.text();
  let parsed;
  try { parsed = JSON.parse(raw); } catch { parsed = raw; }
  return { status: resp.status, body: parsed };
}

// ---- pagination helper for list endpoints ----
async function ghPaginate({ path, query = {}, token, maxPages = 5, perPage = 30 }) {
  const out = [];
  for (let page = 1; page <= maxPages; page++) {
    const r = await ghRequest({ path, query: { ...query, page, per_page: perPage }, token });
    if (!r.ok) return { ok: false, error: r.error, partial: out, rate: r.rate };
    if (!Array.isArray(r.body)) return { ok: true, body: r.body, rate: r.rate };
    out.push(...r.body);
    if (r.body.length < perPage) break;
  }
  return { ok: true, body: out, page_cap_hit: out.length >= maxPages * perPage };
}

// ---------- tool implementations ----------

async function toolRepoInfo({ owner, repo }) {
  if (!validOwner(owner)) throw new Error("invalid owner");
  if (!validRepo(repo))  throw new Error("invalid repo");
  const token = requireToken();
  const r = await ghRequest({ path: `/repos/${owner}/${repo}`, token });
  if (!r.ok) return { error: r.error, status: r.status };
  const b = r.body;
  return {
    full_name: b.full_name,
    description: b.description,
    default_branch: b.default_branch,
    stargazers: b.stargazers_count,
    open_issues: b.open_issues_count,
    forks: b.forks_count,
    primary_language: b.language,
    license: b.license?.spdx_id,
    size_kb: b.size,
    visibility: b.visibility,
    is_archived: b.archived,
    is_disabled: b.disabled,
    pushed_at: b.pushed_at,
    rate: r.rate,
  };
}

async function toolPRsList({ owner, repo, state = "open", sort = "created", direction = "desc", max_results = 50 }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!["open","closed","all"].includes(state)) throw new Error("state must be open|closed|all");
  if (!["created","updated","popularity","long-running"].includes(sort)) throw new Error("sort invalid");
  if (!["asc","desc"].includes(direction)) throw new Error("direction must be asc|desc");
  const perPage = Math.min(100, Math.max(1, max_results));
  const token = requireToken();
  const r = await ghPaginate({ path: `/repos/${owner}/${repo}/pulls`, query: { state, sort, direction }, token, perPage, maxPages: Math.ceil(max_results / perPage) });
  if (!r.ok) return { error: r.error };
  return {
    count: r.body.length,
    page_cap_hit: r.page_cap_hit || false,
    prs: r.body.slice(0, max_results).map(p => ({
      number: p.number,
      title: p.title,
      state: p.state,
      draft: p.draft,
      author: p.user?.login,
      created_at: p.created_at,
      updated_at: p.updated_at,
      head: p.head?.ref,
      base: p.base?.ref,
      labels: p.labels?.map(l => l.name) || [],
      url: p.html_url,
    })),
  };
}

async function toolPRView({ owner, repo, number }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!validNumber(number)) throw new Error("number must be positive integer");
  const token = requireToken();
  const [pr, files, reviews, comments] = await Promise.all([
    ghRequest({ path: `/repos/${owner}/${repo}/pulls/${number}`, token }),
    ghRequest({ path: `/repos/${owner}/${repo}/pulls/${number}/files`, query: { per_page: 100 }, token }),
    ghRequest({ path: `/repos/${owner}/${repo}/pulls/${number}/reviews`, query: { per_page: 100 }, token }),
    ghRequest({ path: `/repos/${owner}/${repo}/issues/${number}/comments`, query: { per_page: 100 }, token }),
  ]);
  if (!pr.ok) return { error: pr.error, status: pr.status };
  const p = pr.body;
  return {
    number: p.number,
    title: p.title,
    state: p.state,
    draft: p.draft,
    merged: p.merged,
    mergeable: p.mergeable,
    mergeable_state: p.mergeable_state,
    author: p.user?.login,
    body: (p.body || "").slice(0, 8000),
    created_at: p.created_at,
    head: p.head?.ref,
    base: p.base?.ref,
    additions: p.additions,
    deletions: p.deletions,
    changed_files: p.changed_files,
    commits: p.commits,
    labels: p.labels?.map(l => l.name) || [],
    reviewers: p.requested_reviewers?.map(r => r.login) || [],
    files: (files.ok ? files.body : []).map(f => ({ path: f.filename, status: f.status, additions: f.additions, deletions: f.deletions })),
    reviews: (reviews.ok ? reviews.body : []).map(r => ({ user: r.user?.login, state: r.state, submitted_at: r.submitted_at })),
    comment_count: (comments.ok ? comments.body.length : 0),
    url: p.html_url,
  };
}

async function toolPRCreate({ owner, repo, head, base, title, body, draft = false }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!validRef(head) || !validRef(base)) throw new Error("invalid head/base ref");
  if (typeof title !== "string" || !title.trim()) throw new Error("title required");
  const token = requireToken();
  const r = await ghRequest({
    method: "POST",
    path: `/repos/${owner}/${repo}/pulls`,
    body: { head, base, title, body: body || "", draft: !!draft },
    token,
  });
  if (!r.ok) return { error: r.error, status: r.status };
  return { created: true, number: r.body.number, url: r.body.html_url };
}

async function toolPRComment({ owner, repo, number, body }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!validNumber(number)) throw new Error("invalid number");
  if (typeof body !== "string" || !body.trim()) throw new Error("body required");
  const token = requireToken();
  const r = await ghRequest({
    method: "POST",
    path: `/repos/${owner}/${repo}/issues/${number}/comments`,
    body: { body },
    token,
  });
  if (!r.ok) return { error: r.error, status: r.status };
  return { posted: true, id: r.body.id, url: r.body.html_url };
}

async function toolIssuesList({ owner, repo, state = "open", labels, assignee, max_results = 50 }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!["open","closed","all"].includes(state)) throw new Error("state invalid");
  const token = requireToken();
  const perPage = Math.min(100, Math.max(1, max_results));
  const query = { state };
  if (labels) query.labels = Array.isArray(labels) ? labels.join(",") : String(labels);
  if (assignee) query.assignee = String(assignee);
  const r = await ghPaginate({ path: `/repos/${owner}/${repo}/issues`, query, token, perPage, maxPages: Math.ceil(max_results / perPage) });
  if (!r.ok) return { error: r.error };
  return {
    count: r.body.length,
    issues: r.body.filter(i => !i.pull_request).slice(0, max_results).map(i => ({
      number: i.number,
      title: i.title,
      state: i.state,
      author: i.user?.login,
      labels: i.labels?.map(l => l.name) || [],
      assignees: i.assignees?.map(a => a.login) || [],
      comments: i.comments,
      created_at: i.created_at,
      url: i.html_url,
    })),
  };
}

async function toolIssueCreate({ owner, repo, title, body, labels, assignees }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (typeof title !== "string" || !title.trim()) throw new Error("title required");
  const token = requireToken();
  const payload = { title, body: body || "" };
  if (Array.isArray(labels)) payload.labels = labels.map(String);
  if (Array.isArray(assignees)) payload.assignees = assignees.map(String);
  const r = await ghRequest({ method: "POST", path: `/repos/${owner}/${repo}/issues`, body: payload, token });
  if (!r.ok) return { error: r.error, status: r.status };
  return { created: true, number: r.body.number, url: r.body.html_url };
}

async function toolCodeSearch({ query, max_results = 30 }) {
  if (typeof query !== "string" || !query.trim()) throw new Error("query required");
  if (query.length > 256) throw new Error("query too long (max 256 chars)");
  const token = requireToken();
  const r = await ghRequest({ path: "/search/code", query: { q: query, per_page: Math.min(100, max_results) }, token });
  if (!r.ok) return { error: r.error, status: r.status };
  const items = r.body.items || [];
  return {
    total: r.body.total_count,
    incomplete: r.body.incomplete_results,
    results: items.slice(0, max_results).map(i => ({
      repo: i.repository?.full_name,
      path: i.path,
      name: i.name,
      url: i.html_url,
    })),
    rate: r.rate,
  };
}

async function toolReleasesList({ owner, repo, max_results = 20 }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  const token = requireToken();
  const perPage = Math.min(100, Math.max(1, max_results));
  const r = await ghRequest({ path: `/repos/${owner}/${repo}/releases`, query: { per_page: perPage }, token });
  if (!r.ok) return { error: r.error };
  return {
    count: r.body.length,
    releases: r.body.slice(0, max_results).map(rel => ({
      tag_name: rel.tag_name,
      name: rel.name,
      draft: rel.draft,
      prerelease: rel.prerelease,
      published_at: rel.published_at,
      author: rel.author?.login,
      asset_count: rel.assets?.length || 0,
      body: (rel.body || "").slice(0, 2000),
      url: rel.html_url,
    })),
  };
}

async function toolReleaseCreate({ owner, repo, tag_name, name, body, draft = true, prerelease = false, target_commitish }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!validRef(tag_name)) throw new Error("invalid tag_name");
  if (target_commitish && !validRef(target_commitish)) throw new Error("invalid target_commitish");
  const token = requireToken();
  const payload = { tag_name, name: name || tag_name, body: body || "", draft: !!draft, prerelease: !!prerelease };
  if (target_commitish) payload.target_commitish = target_commitish;
  const r = await ghRequest({ method: "POST", path: `/repos/${owner}/${repo}/releases`, body: payload, token });
  if (!r.ok) return { error: r.error, status: r.status };
  return { created: true, id: r.body.id, url: r.body.html_url, draft: r.body.draft };
}

async function toolActionsRuns({ owner, repo, workflow_id, status, max_results = 20 }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  const token = requireToken();
  const perPage = Math.min(100, Math.max(1, max_results));
  const base = workflow_id
    ? `/repos/${owner}/${repo}/actions/workflows/${encodeURIComponent(String(workflow_id))}/runs`
    : `/repos/${owner}/${repo}/actions/runs`;
  const query = { per_page: perPage };
  if (status) query.status = status;
  const r = await ghRequest({ path: base, query, token });
  if (!r.ok) return { error: r.error, status: r.status };
  const runs = r.body.workflow_runs || [];
  return {
    count: r.body.total_count,
    runs: runs.slice(0, max_results).map(run => ({
      id: run.id,
      name: run.name,
      run_number: run.run_number,
      event: run.event,
      status: run.status,
      conclusion: run.conclusion,
      branch: run.head_branch,
      sha: run.head_sha?.slice(0, 12),
      actor: run.actor?.login,
      created_at: run.created_at,
      updated_at: run.updated_at,
      url: run.html_url,
    })),
  };
}

async function toolCompareRefs({ owner, repo, base, head }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!validRef(base) || !validRef(head)) throw new Error("invalid ref");
  const token = requireToken();
  const r = await ghRequest({ path: `/repos/${owner}/${repo}/compare/${encodeURIComponent(base)}...${encodeURIComponent(head)}`, token });
  if (!r.ok) return { error: r.error, status: r.status };
  const b = r.body;
  return {
    status: b.status,
    ahead_by: b.ahead_by,
    behind_by: b.behind_by,
    total_commits: b.total_commits,
    commits: (b.commits || []).slice(0, 50).map(c => ({
      sha: c.sha.slice(0, 12),
      author: c.commit?.author?.name,
      message: c.commit?.message?.split("\n")[0],
      date: c.commit?.author?.date,
    })),
    files_changed: (b.files || []).length,
    top_files: (b.files || []).slice(0, 20).map(f => ({ path: f.filename, status: f.status, additions: f.additions, deletions: f.deletions })),
  };
}

async function toolReactionAdd({ owner, repo, number, content, kind = "issue" }) {
  if (!validOwner(owner) || !validRepo(repo)) throw new Error("invalid owner/repo");
  if (!validNumber(number)) throw new Error("invalid number");
  if (!["+1","-1","laugh","confused","heart","hooray","rocket","eyes"].includes(content)) throw new Error("invalid reaction content");
  if (!["issue","pr_review_comment"].includes(kind)) throw new Error("kind must be issue|pr_review_comment");
  const token = requireToken();
  const path = kind === "issue"
    ? `/repos/${owner}/${repo}/issues/${number}/reactions`
    : `/repos/${owner}/${repo}/pulls/comments/${number}/reactions`;
  const r = await ghRequest({ method: "POST", path, body: { content }, token, accept: "application/vnd.github.squirrel-girl-preview+json" });
  if (!r.ok) return { error: r.error, status: r.status };
  return { added: true, id: r.body.id, content: r.body.content };
}

async function toolGraphQL({ query, variables }) {
  const token = requireToken();
  if (typeof query !== "string" || !query.trim()) throw new Error("query required");
  // Block mutations unless explicitly allowed via env.
  const trimmed = query.trimStart();
  if (/^mutation\b/i.test(trimmed) && process.env.GITHUB_OPS_ALLOW_MUTATIONS !== "1") {
    throw new Error("GraphQL mutations disabled — set GITHUB_OPS_ALLOW_MUTATIONS=1 to enable");
  }
  const r = await ghGraphQL({ query, variables, token });
  return r.body;
}

// ---------- MCP wiring ----------

const server = new Server({ name: "github-ops-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });

const TOOLS = [
  { name: "gh_repo_info", description: "Summarize a GitHub repo — default branch, stars, open issues, language, license, visibility, last push.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" } }, required: ["owner","repo"] } },
  { name: "gh_prs_list", description: "List pull requests for a repo. Filters: state (open/closed/all), sort, direction, max_results (paginated).",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, state: { type: "string" }, sort: { type: "string" }, direction: { type: "string" }, max_results: { type: "number" } }, required: ["owner","repo"] } },
  { name: "gh_pr_view", description: "Full PR view — metadata, files changed, reviews, comment count. Body capped at 8000 chars.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, number: { type: "number" } }, required: ["owner","repo","number"] } },
  { name: "gh_pr_create", description: "Open a new PR. head + base must be valid refs. Defaults to draft: false.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, head: { type: "string" }, base: { type: "string" }, title: { type: "string" }, body: { type: "string" }, draft: { type: "boolean" } }, required: ["owner","repo","head","base","title"] } },
  { name: "gh_pr_comment", description: "Post an issue-level comment on a PR. For review comments, use the GraphQL tool.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, number: { type: "number" }, body: { type: "string" } }, required: ["owner","repo","number","body"] } },
  { name: "gh_issues_list", description: "List issues (pull requests filtered out). Filters: state, labels (comma list or array), assignee.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, state: { type: "string" }, labels: {}, assignee: { type: "string" }, max_results: { type: "number" } }, required: ["owner","repo"] } },
  { name: "gh_issue_create", description: "Open a new issue. Optional labels[] and assignees[].",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, title: { type: "string" }, body: { type: "string" }, labels: { type: "array", items: { type: "string" } }, assignees: { type: "array", items: { type: "string" } } }, required: ["owner","repo","title"] } },
  { name: "gh_code_search", description: "GitHub code-search. Uses their `q` syntax (repo:owner/repo, path:, language:, etc.). Max 256 chars.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, max_results: { type: "number" } }, required: ["query"] } },
  { name: "gh_releases_list", description: "List releases. Body truncated at 2000 chars per release. Up to max_results.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, max_results: { type: "number" } }, required: ["owner","repo"] } },
  { name: "gh_release_create", description: "Create a release. Defaults to draft: true so you can review before publishing.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, tag_name: { type: "string" }, name: { type: "string" }, body: { type: "string" }, draft: { type: "boolean" }, prerelease: { type: "boolean" }, target_commitish: { type: "string" } }, required: ["owner","repo","tag_name"] } },
  { name: "gh_actions_runs", description: "List GitHub Actions workflow runs. Optional workflow_id scopes to one workflow; optional status filters.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, workflow_id: { type: "string" }, status: { type: "string" }, max_results: { type: "number" } }, required: ["owner","repo"] } },
  { name: "gh_compare_refs", description: "Compare two refs — ahead_by, behind_by, commits, files changed.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, base: { type: "string" }, head: { type: "string" } }, required: ["owner","repo","base","head"] } },
  { name: "gh_reaction_add", description: "Add a reaction (+1, -1, laugh, confused, heart, hooray, rocket, eyes) to an issue or PR review comment.",
    inputSchema: { type: "object", properties: { owner: { type: "string" }, repo: { type: "string" }, number: { type: "number" }, content: { type: "string" }, kind: { type: "string" } }, required: ["owner","repo","number","content"] } },
  { name: "gh_graphql", description: "Run an arbitrary GraphQL query against api.github.com/graphql. Mutations blocked unless GITHUB_OPS_ALLOW_MUTATIONS=1.",
    inputSchema: { type: "object", properties: { query: { type: "string" }, variables: { type: "object" } }, required: ["query"] } },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "gh_repo_info":      return ok(await toolRepoInfo(args));
      case "gh_prs_list":       return ok(await toolPRsList(args));
      case "gh_pr_view":        return ok(await toolPRView(args));
      case "gh_pr_create":      return ok(await toolPRCreate(args));
      case "gh_pr_comment":     return ok(await toolPRComment(args));
      case "gh_issues_list":    return ok(await toolIssuesList(args));
      case "gh_issue_create":   return ok(await toolIssueCreate(args));
      case "gh_code_search":    return ok(await toolCodeSearch(args));
      case "gh_releases_list":  return ok(await toolReleasesList(args));
      case "gh_release_create": return ok(await toolReleaseCreate(args));
      case "gh_actions_runs":   return ok(await toolActionsRuns(args));
      case "gh_compare_refs":   return ok(await toolCompareRefs(args));
      case "gh_reaction_add":   return ok(await toolReactionAdd(args));
      case "gh_graphql":        return ok(await toolGraphQL(args));
      default: return err(`unknown tool: ${name}`);
    }
  } catch (e) {
    return err(e.message || String(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
