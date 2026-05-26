#!/usr/bin/env node
// gitlab-ops-mcp — GitLab REST API v4 MCP server.
// Auth: GITLAB_TOKEN (Personal Access Token, scope `api` for mutations, `read_api` for reads).
// Self-hosted aware via GITLAB_BASE_URL. Default project via GITLAB_DEFAULT_PROJECT.
// Mutations require { confirm: true }. Destructive deletes additionally require confirm_target.
// Token + Authorization headers scrubbed in every error. 30s timeout, 10MB response cap.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

const TOKEN = process.env.GITLAB_TOKEN;
const BASE_URL = (process.env.GITLAB_BASE_URL || "https://gitlab.com").replace(/\/+$/, "");
const DEFAULT_PROJECT = process.env.GITLAB_DEFAULT_PROJECT || null;
const MAX_RESPONSE_BYTES = 10 * 1024 * 1024;
const REQUEST_TIMEOUT_MS = 30_000;
const TRACE_MAX_BYTES = 1 * 1024 * 1024;
const TRACE_TAIL_LINES = 200;

// -------- helpers --------

function scrubError(err) {
  let msg = err && err.message ? String(err.message) : String(err);
  msg = msg.replace(/Authorization:\s*[^\s,]+/gi, "Authorization: [redacted]");
  msg = msg.replace(/PRIVATE-TOKEN:\s*[^\s,]+/gi, "PRIVATE-TOKEN: [redacted]");
  if (TOKEN && msg.includes(TOKEN)) msg = msg.split(TOKEN).join("[redacted-token]");
  return msg.slice(0, 2000);
}

function requireGitLabToken() {
  if (!TOKEN) {
    throw new Error("GitLab is not configured: set GITLAB_TOKEN (Personal Access Token with read_api/api scope).");
  }
  if (TOKEN.length < 20) {
    throw new Error("GITLAB_TOKEN looks malformed (too short).");
  }
}

function requireConfirm(args, toolName) {
  if (!args || args.confirm !== true) {
    const e = new Error(`${toolName} is a mutating call. Re-run with { "confirm": true } to proceed.`);
    e.code = "confirm_required";
    throw e;
  }
}

function requireConfirmTarget(args, expected, toolName) {
  if (!args.confirm_target || args.confirm_target !== expected) {
    throw new Error(
      `${toolName} requires confirm_target to exactly equal '${expected}'. This is a typo-guard against destructive mistakes.`
    );
  }
}

function ensureString(v, name) {
  if (typeof v !== "string" || !v.trim()) throw new Error(`Argument '${name}' must be a non-empty string`);
  return v;
}

function resolveProject(args) {
  const p = args.project_id_or_path || DEFAULT_PROJECT;
  if (!p) throw new Error("project_id_or_path is required (or set GITLAB_DEFAULT_PROJECT)");
  return encodeURIComponent(String(p));
}

async function gl(path, { method = "GET", body, query } = {}) {
  requireGitLabToken();
  let url = `${BASE_URL}${path}`;
  if (query && Object.keys(query).length) {
    const usp = new URLSearchParams();
    for (const [k, v] of Object.entries(query)) {
      if (v === undefined || v === null) continue;
      if (Array.isArray(v)) for (const item of v) usp.append(`${k}[]`, String(item));
      else usp.append(k, String(v));
    }
    const qs = usp.toString();
    if (qs) url += (url.includes("?") ? "&" : "?") + qs;
  }
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(url, {
      method,
      headers: {
        "PRIVATE-TOKEN": TOKEN,
        Accept: "application/json",
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    if (e.name === "AbortError") {
      throw new Error(`GitLab request timed out after ${REQUEST_TIMEOUT_MS}ms (${method} ${path})`);
    }
    throw new Error(`GitLab network error (${method} ${path}): ${scrubError(e)}`);
  }
  clearTimeout(timer);

  const reader = res.body && res.body.getReader ? res.body.getReader() : null;
  let bodyText = "";
  if (reader) {
    let total = 0;
    const dec = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > MAX_RESPONSE_BYTES) {
        try { reader.cancel(); } catch (_) {}
        throw new Error(`GitLab response exceeded ${MAX_RESPONSE_BYTES} bytes — refine your query`);
      }
      bodyText += dec.decode(value, { stream: true });
    }
    bodyText += dec.decode();
  } else {
    bodyText = await res.text();
  }

  if (res.status === 429) {
    const ra = parseInt(res.headers.get("retry-after") || "1", 10);
    const wait = Math.min(Math.max(ra, 1), 30) * 1000;
    await new Promise((r) => setTimeout(r, wait));
    return gl(path, { method, body, query });
  }

  let parsed;
  const ct = res.headers.get("content-type") || "";
  if (ct.includes("application/json")) {
    try { parsed = bodyText ? JSON.parse(bodyText) : {}; }
    catch (_) { parsed = { raw: bodyText.slice(0, 4000) }; }
  } else {
    parsed = { raw: bodyText };
  }

  if (!res.ok) {
    const errMsg =
      (parsed && (parsed.message || parsed.error || parsed.error_description)) ||
      bodyText.slice(0, 500);
    throw new Error(
      `GitLab API ${res.status} ${res.statusText} (${method} ${path}): ${scrubError({ message: typeof errMsg === "string" ? errMsg : JSON.stringify(errMsg) })}`
    );
  }
  return parsed;
}

async function fetchJobTrace(projectEnc, jobId) {
  requireGitLabToken();
  const url = `${BASE_URL}/api/v4/projects/${projectEnc}/jobs/${jobId}/trace`;
  const ctl = new AbortController();
  const timer = setTimeout(() => ctl.abort(), REQUEST_TIMEOUT_MS);
  let res;
  try {
    res = await fetch(url, {
      headers: { "PRIVATE-TOKEN": TOKEN, Accept: "text/plain" },
      signal: ctl.signal,
    });
  } catch (e) {
    clearTimeout(timer);
    if (e.name === "AbortError") throw new Error(`GitLab trace fetch timed out after ${REQUEST_TIMEOUT_MS}ms`);
    throw new Error(`GitLab trace network error: ${scrubError(e)}`);
  }
  clearTimeout(timer);
  if (!res.ok) throw new Error(`GitLab trace fetch ${res.status} ${res.statusText} for job ${jobId}`);
  const reader = res.body && res.body.getReader ? res.body.getReader() : null;
  let text = "";
  let total = 0;
  if (reader) {
    const dec = new TextDecoder();
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > TRACE_MAX_BYTES) { try { reader.cancel(); } catch (_) {} break; }
      text += dec.decode(value, { stream: true });
    }
    text += dec.decode();
  } else {
    text = await res.text();
  }
  return text;
}

function tailLinesWithError(text, maxLines = TRACE_TAIL_LINES) {
  const lines = text.split(/\r?\n/);
  const tail = lines.slice(-maxLines);
  const errPatterns = [
    /error:/i, /panic:/i, /FAILED/i, /Segmentation fault/i, /Exception/i,
    /Traceback \(most recent call last\)/i, /undefined reference/i, /cannot find/i,
    /Killed/i, /OOMKilled/i, /timeout/i, /no such file/i,
  ];
  let matchedLine = null;
  for (const line of tail) {
    if (errPatterns.some((re) => re.test(line))) { matchedLine = line; break; }
  }
  return { tail: tail.join("\n"), matched_error_line: matchedLine };
}

// -------- tool definitions --------

const TOOLS = [
  // -- discovery / read-only --
  { name: "gitlab_whoami", description: "Return the user account associated with the current GITLAB_TOKEN.", inputSchema: { type: "object", properties: {} } },
  { name: "gitlab_projects_list", description: "List projects visible to the current token. Filter by membership, search query, or owned-only.", inputSchema: { type: "object", properties: {
    membership: { type: "boolean" }, owned: { type: "boolean" }, search: { type: "string" },
    archived: { type: "boolean" }, visibility: { type: "string", enum: ["private", "internal", "public"] },
    per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_project_get", description: "Get full project metadata including statistics, default branch, web URL.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" } } } },
  { name: "gitlab_branches_list", description: "List repository branches in a project. Filter by search query.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, search: { type: "string" }, per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_tags_list", description: "List repository tags in a project. Filter by search query, sort by version.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, search: { type: "string" }, order_by: { type: "string", enum: ["name", "updated", "version"] }, per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_commits_list", description: "List commits on a ref (branch/tag/sha). Optional path filter, since/until window.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, ref_name: { type: "string" }, path: { type: "string" }, since: { type: "string" }, until: { type: "string" }, per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_commit_get", description: "Get a single commit by SHA with author, message, parent SHAs, status.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, sha: { type: "string" } }, required: ["sha"] } },
  { name: "gitlab_commit_diff", description: "Get the unified diff for a commit. Returns array of file diffs.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, sha: { type: "string" } }, required: ["sha"] } },

  // -- merge requests --
  { name: "gitlab_mrs_list", description: "List merge requests filtered by state, scope, target branch, labels, milestone, author, search.", inputSchema: { type: "object", properties: {
    project_id_or_path: { type: "string" },
    state: { type: "string", enum: ["opened", "closed", "merged", "all"], default: "opened" },
    scope: { type: "string", enum: ["created_by_me", "assigned_to_me", "all"] },
    target_branch: { type: "string" }, source_branch: { type: "string" },
    labels: { type: "string", description: "Comma-separated list" },
    milestone: { type: "string" }, search: { type: "string" },
    per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_mr_get", description: "Get full MR metadata including merge_status, has_conflicts, head_pipeline, approvals_required.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" } }, required: ["merge_request_iid"] } },
  { name: "gitlab_mr_changes", description: "Get the file-level diff of an MR with renames, additions, deletions.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" } }, required: ["merge_request_iid"] } },
  { name: "gitlab_mr_discussions", description: "Get all review discussion threads on an MR with thread resolution status.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" }, per_page: { type: "number", default: 100 } }, required: ["merge_request_iid"] } },
  { name: "gitlab_mr_approvals", description: "Get current approval state for an MR (rules, approved-by, required, optional).", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" } }, required: ["merge_request_iid"] } },

  { name: "gitlab_mr_create", description: "Open a new merge request. Requires confirm.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" },
    source_branch: { type: "string" }, target_branch: { type: "string" },
    title: { type: "string" }, description: { type: "string" },
    assignee_ids: { type: "array", items: { type: "number" } },
    reviewer_ids: { type: "array", items: { type: "number" } },
    labels: { type: "string" }, milestone_id: { type: "number" },
    remove_source_branch: { type: "boolean", default: true },
    squash: { type: "boolean", default: false },
    target_project_id: { type: "number" } },
    required: ["confirm", "source_branch", "target_branch", "title"] } },
  { name: "gitlab_mr_update", description: "Update MR title, description, labels, assignees, reviewers, milestone, target_branch. Requires confirm.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" },
    title: { type: "string" }, description: { type: "string" },
    add_labels: { type: "string" }, remove_labels: { type: "string" },
    assignee_ids: { type: "array", items: { type: "number" } },
    reviewer_ids: { type: "array", items: { type: "number" } },
    milestone_id: { type: "number" }, target_branch: { type: "string" },
    state_event: { type: "string", enum: ["close", "reopen"] } },
    required: ["confirm", "merge_request_iid"] } },
  { name: "gitlab_mr_approve", description: "Approve an MR as the current token user. Optional sha pin guards against last-second force-pushes.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" }, sha: { type: "string" } },
    required: ["confirm", "merge_request_iid"] } },
  { name: "gitlab_mr_unapprove", description: "Remove approval from an MR.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" } },
    required: ["confirm", "merge_request_iid"] } },
  { name: "gitlab_mr_merge", description: "Merge an MR. Supports squash, when-pipeline-succeeds, custom commit message, sha pin, delete-source-branch. Requires confirm.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" },
    merge_commit_message: { type: "string" }, squash_commit_message: { type: "string" }, squash: { type: "boolean" },
    should_remove_source_branch: { type: "boolean", default: true },
    merge_when_pipeline_succeeds: { type: "boolean" }, sha: { type: "string", description: "Pin to head SHA — fails the merge if the head moved." } },
    required: ["confirm", "merge_request_iid"] } },
  { name: "gitlab_mr_close", description: "Close an MR without merging.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" } },
    required: ["confirm", "merge_request_iid"] } },
  { name: "gitlab_mr_rebase", description: "Rebase the source branch of an MR onto its target.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" },
    skip_ci: { type: "boolean" } },
    required: ["confirm", "merge_request_iid"] } },
  { name: "gitlab_mr_comment", description: "Post a top-level note (or threaded discussion) on an MR. If position is provided, opens an inline discussion at that diff line.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" },
    body: { type: "string" }, position: { type: "object", description: "Inline-comment position object: base_sha, start_sha, head_sha, position_type='text', new_path, new_line." } },
    required: ["confirm", "merge_request_iid", "body"] } },
  { name: "gitlab_mr_resolve_thread", description: "Mark a discussion thread on an MR as resolved.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, merge_request_iid: { type: "number" }, discussion_id: { type: "string" } },
    required: ["confirm", "merge_request_iid", "discussion_id"] } },

  // -- issues --
  { name: "gitlab_issues_list", description: "List issues filtered by state/labels/milestone/assignee/search.", inputSchema: { type: "object", properties: {
    project_id_or_path: { type: "string" },
    state: { type: "string", enum: ["opened", "closed", "all"], default: "opened" },
    labels: { type: "string" }, milestone: { type: "string" }, assignee_username: { type: "string" },
    search: { type: "string" }, per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_issue_get", description: "Get a single issue by IID.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, issue_iid: { type: "number" } }, required: ["issue_iid"] } },
  { name: "gitlab_issue_create", description: "Create an issue.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" },
    title: { type: "string" }, description: { type: "string" },
    labels: { type: "string" }, assignee_ids: { type: "array", items: { type: "number" } },
    milestone_id: { type: "number" }, due_date: { type: "string" } },
    required: ["confirm", "title"] } },
  { name: "gitlab_issue_update", description: "Update an issue's title/description/labels/assignees/state.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, issue_iid: { type: "number" },
    title: { type: "string" }, description: { type: "string" },
    add_labels: { type: "string" }, remove_labels: { type: "string" },
    assignee_ids: { type: "array", items: { type: "number" } },
    milestone_id: { type: "number" }, state_event: { type: "string", enum: ["close", "reopen"] } },
    required: ["confirm", "issue_iid"] } },
  { name: "gitlab_issue_close", description: "Close an issue.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, issue_iid: { type: "number" } },
    required: ["confirm", "issue_iid"] } },
  { name: "gitlab_issue_comment", description: "Post a note on an issue.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, issue_iid: { type: "number" }, body: { type: "string" } },
    required: ["confirm", "issue_iid", "body"] } },

  // -- branches / tags --
  { name: "gitlab_branch_create", description: "Create a branch from a ref (sha or branch).", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, branch: { type: "string" }, ref: { type: "string" } },
    required: ["confirm", "branch", "ref"] } },
  { name: "gitlab_branch_delete", description: "Delete a branch. Requires confirm AND confirm_target=branch.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" },
    project_id_or_path: { type: "string" }, branch: { type: "string" } },
    required: ["confirm", "confirm_target", "branch"] } },
  { name: "gitlab_tag_create", description: "Create a tag with optional annotated message and release notes.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" },
    tag_name: { type: "string" }, ref: { type: "string" },
    message: { type: "string" }, release_description: { type: "string" } },
    required: ["confirm", "tag_name", "ref"] } },
  { name: "gitlab_tag_delete", description: "Delete a tag. Requires confirm AND confirm_target=tag_name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" },
    project_id_or_path: { type: "string" }, tag_name: { type: "string" } },
    required: ["confirm", "confirm_target", "tag_name"] } },

  // -- pipelines / jobs --
  { name: "gitlab_pipelines_list", description: "List pipelines filtered by status / ref / sha / username / source / updated date.", inputSchema: { type: "object", properties: {
    project_id_or_path: { type: "string" },
    status: { type: "string", enum: ["created", "waiting_for_resource", "preparing", "pending", "running", "success", "failed", "canceled", "skipped", "manual", "scheduled"] },
    ref: { type: "string" }, sha: { type: "string" }, username: { type: "string" },
    source: { type: "string" }, updated_after: { type: "string" }, updated_before: { type: "string" },
    per_page: { type: "number", default: 50 } } } },
  { name: "gitlab_pipeline_get", description: "Get a single pipeline by id.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, pipeline_id: { type: "number" } }, required: ["pipeline_id"] } },
  { name: "gitlab_pipeline_jobs", description: "List jobs within a pipeline.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, pipeline_id: { type: "number" }, scope: { type: "array", items: { type: "string" } }, per_page: { type: "number", default: 100 } }, required: ["pipeline_id"] } },
  { name: "gitlab_pipeline_jobs_failed", description: "List ALL failed jobs in a pipeline with the trailing 200 lines of trace and the first matching error pattern. The single fastest triage tool when CI is red.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, pipeline_id: { type: "number" }, max_jobs: { type: "number", default: 10 } }, required: ["pipeline_id"] } },
  { name: "gitlab_job_trace", description: "Fetch a job's full trace (capped at 1MB). Use gitlab_pipeline_jobs_failed first when triaging.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, job_id: { type: "number" }, tail_lines: { type: "number", description: "If set, only return the last N lines (default: full)." } }, required: ["job_id"] } },
  { name: "gitlab_pipeline_trigger", description: "Trigger a new pipeline on a ref with optional CI variables.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, ref: { type: "string" },
    variables: { type: "object", description: "Map of CI variable names to string values." } },
    required: ["confirm", "ref"] } },
  { name: "gitlab_pipeline_cancel", description: "Cancel a running pipeline.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, pipeline_id: { type: "number" } },
    required: ["confirm", "pipeline_id"] } },
  { name: "gitlab_pipeline_retry", description: "Retry only the failed jobs in a pipeline.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, pipeline_id: { type: "number" } },
    required: ["confirm", "pipeline_id"] } },
  { name: "gitlab_job_play", description: "Play a manual job that's waiting for action.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, job_id: { type: "number" },
    job_variables: { type: "object" } },
    required: ["confirm", "job_id"] } },
  { name: "gitlab_job_cancel", description: "Cancel a single job.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, job_id: { type: "number" } },
    required: ["confirm", "job_id"] } },
  { name: "gitlab_job_retry", description: "Retry a single failed job.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, job_id: { type: "number" } },
    required: ["confirm", "job_id"] } },

  // -- releases --
  { name: "gitlab_releases_list", description: "List releases for a project.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, per_page: { type: "number", default: 20 } } } },
  { name: "gitlab_release_create", description: "Create a release for a tag. Requires tag_name and a non-empty description.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" },
    tag_name: { type: "string" }, name: { type: "string" }, description: { type: "string" },
    ref: { type: "string", description: "Optional — create the tag at this ref if it doesn't exist." },
    milestones: { type: "array", items: { type: "string" } },
    assets: { type: "object", description: "Optional asset links (e.g. links: [{ name, url, link_type }]) " } },
    required: ["confirm", "tag_name", "description"] } },
  { name: "gitlab_release_update", description: "Update a release's name, description, or milestones.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, project_id_or_path: { type: "string" }, tag_name: { type: "string" },
    name: { type: "string" }, description: { type: "string" }, milestones: { type: "array", items: { type: "string" } } },
    required: ["confirm", "tag_name"] } },
  { name: "gitlab_release_delete", description: "Delete a release. Requires confirm AND confirm_target=tag_name.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" },
    project_id_or_path: { type: "string" }, tag_name: { type: "string" } },
    required: ["confirm", "confirm_target", "tag_name"] } },

  // -- runners / members --
  { name: "gitlab_runners_list", description: "List runners available to a project (project + group + instance shared).", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, scope: { type: "string", enum: ["specific", "shared", "active", "paused", "online", "offline"] }, type: { type: "string", enum: ["instance_type", "group_type", "project_type"] } } } },
  { name: "gitlab_members_list", description: "List members of a project with their access levels.", inputSchema: { type: "object", properties: { project_id_or_path: { type: "string" }, query: { type: "string" }, all: { type: "boolean", description: "If true, include inherited group members." }, per_page: { type: "number", default: 100 } } } },

  // -- destructive project --
  { name: "gitlab_project_delete", description: "DELETE A PROJECT. Requires confirm AND confirm_target = the project's full path. Permanent after delayed-deletion grace window on GitLab Premium+.", inputSchema: { type: "object", properties: {
    confirm: { type: "boolean" }, confirm_target: { type: "string" }, project_id_or_path: { type: "string" } },
    required: ["confirm", "confirm_target"] } },
];

// -------- handlers --------

const server = new Server(
  { name: "gitlab-ops-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    let result;
    switch (name) {
      case "gitlab_whoami":
        result = await gl("/api/v4/user");
        break;
      case "gitlab_projects_list":
        result = await gl("/api/v4/projects", { query: { membership: args.membership, owned: args.owned, search: args.search, archived: args.archived, visibility: args.visibility, per_page: args.per_page || 50, simple: true } });
        break;
      case "gitlab_project_get":
        result = await gl(`/api/v4/projects/${resolveProject(args)}`);
        break;
      case "gitlab_branches_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/branches`, { query: { search: args.search, per_page: args.per_page || 50 } });
        break;
      case "gitlab_tags_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/tags`, { query: { search: args.search, order_by: args.order_by, per_page: args.per_page || 50 } });
        break;
      case "gitlab_commits_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/commits`, { query: { ref_name: args.ref_name, path: args.path, since: args.since, until: args.until, per_page: args.per_page || 50 } });
        break;
      case "gitlab_commit_get":
        ensureString(args.sha, "sha");
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/commits/${encodeURIComponent(args.sha)}`);
        break;
      case "gitlab_commit_diff":
        ensureString(args.sha, "sha");
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/commits/${encodeURIComponent(args.sha)}/diff`);
        break;

      // MRs
      case "gitlab_mrs_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests`, { query: { state: args.state || "opened", scope: args.scope, target_branch: args.target_branch, source_branch: args.source_branch, labels: args.labels, milestone: args.milestone, search: args.search, per_page: args.per_page || 50 } });
        break;
      case "gitlab_mr_get":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}`);
        break;
      case "gitlab_mr_changes":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/changes`);
        break;
      case "gitlab_mr_discussions":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/discussions`, { query: { per_page: args.per_page || 100 } });
        break;
      case "gitlab_mr_approvals":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/approvals`);
        break;
      case "gitlab_mr_create": {
        requireConfirm(args, name);
        ensureString(args.source_branch, "source_branch");
        ensureString(args.target_branch, "target_branch");
        ensureString(args.title, "title");
        const body = {
          source_branch: args.source_branch, target_branch: args.target_branch, title: args.title,
          ...(args.description ? { description: args.description } : {}),
          ...(args.assignee_ids ? { assignee_ids: args.assignee_ids } : {}),
          ...(args.reviewer_ids ? { reviewer_ids: args.reviewer_ids } : {}),
          ...(args.labels ? { labels: args.labels } : {}),
          ...(args.milestone_id !== undefined ? { milestone_id: args.milestone_id } : {}),
          remove_source_branch: args.remove_source_branch !== false,
          squash: args.squash === true,
          ...(args.target_project_id ? { target_project_id: args.target_project_id } : {}),
        };
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests`, { method: "POST", body });
        break;
      }
      case "gitlab_mr_update": {
        requireConfirm(args, name);
        const body = {};
        for (const k of ["title", "description", "add_labels", "remove_labels", "assignee_ids", "reviewer_ids", "milestone_id", "target_branch", "state_event"]) {
          if (args[k] !== undefined) body[k] = args[k];
        }
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}`, { method: "PUT", body });
        break;
      }
      case "gitlab_mr_approve": {
        requireConfirm(args, name);
        const body = args.sha ? { sha: args.sha } : {};
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/approve`, { method: "POST", body });
        break;
      }
      case "gitlab_mr_unapprove":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/unapprove`, { method: "POST" });
        break;
      case "gitlab_mr_merge": {
        requireConfirm(args, name);
        const body = {
          ...(args.merge_commit_message ? { merge_commit_message: args.merge_commit_message } : {}),
          ...(args.squash_commit_message ? { squash_commit_message: args.squash_commit_message } : {}),
          ...(args.squash !== undefined ? { squash: args.squash } : {}),
          should_remove_source_branch: args.should_remove_source_branch !== false,
          ...(args.merge_when_pipeline_succeeds !== undefined ? { merge_when_pipeline_succeeds: args.merge_when_pipeline_succeeds } : {}),
          ...(args.sha ? { sha: args.sha } : {}),
        };
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/merge`, { method: "PUT", body });
        break;
      }
      case "gitlab_mr_close":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}`, { method: "PUT", body: { state_event: "close" } });
        break;
      case "gitlab_mr_rebase":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/rebase`, { method: "PUT", body: args.skip_ci ? { skip_ci: true } : {} });
        break;
      case "gitlab_mr_comment": {
        requireConfirm(args, name);
        ensureString(args.body, "body");
        if (args.position) {
          result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/discussions`, { method: "POST", body: { body: args.body, position: args.position } });
        } else {
          result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/notes`, { method: "POST", body: { body: args.body } });
        }
        break;
      }
      case "gitlab_mr_resolve_thread":
        requireConfirm(args, name);
        ensureString(args.discussion_id, "discussion_id");
        result = await gl(`/api/v4/projects/${resolveProject(args)}/merge_requests/${args.merge_request_iid}/discussions/${encodeURIComponent(args.discussion_id)}`, { method: "PUT", body: { resolved: true } });
        break;

      // Issues
      case "gitlab_issues_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/issues`, { query: { state: args.state || "opened", labels: args.labels, milestone: args.milestone, assignee_username: args.assignee_username, search: args.search, per_page: args.per_page || 50 } });
        break;
      case "gitlab_issue_get":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/issues/${args.issue_iid}`);
        break;
      case "gitlab_issue_create": {
        requireConfirm(args, name);
        ensureString(args.title, "title");
        const body = { title: args.title };
        for (const k of ["description", "labels", "assignee_ids", "milestone_id", "due_date"]) if (args[k] !== undefined) body[k] = args[k];
        result = await gl(`/api/v4/projects/${resolveProject(args)}/issues`, { method: "POST", body });
        break;
      }
      case "gitlab_issue_update": {
        requireConfirm(args, name);
        const body = {};
        for (const k of ["title", "description", "add_labels", "remove_labels", "assignee_ids", "milestone_id", "state_event"]) if (args[k] !== undefined) body[k] = args[k];
        result = await gl(`/api/v4/projects/${resolveProject(args)}/issues/${args.issue_iid}`, { method: "PUT", body });
        break;
      }
      case "gitlab_issue_close":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/issues/${args.issue_iid}`, { method: "PUT", body: { state_event: "close" } });
        break;
      case "gitlab_issue_comment":
        requireConfirm(args, name);
        ensureString(args.body, "body");
        result = await gl(`/api/v4/projects/${resolveProject(args)}/issues/${args.issue_iid}/notes`, { method: "POST", body: { body: args.body } });
        break;

      // Branches / tags
      case "gitlab_branch_create":
        requireConfirm(args, name);
        ensureString(args.branch, "branch");
        ensureString(args.ref, "ref");
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/branches`, { method: "POST", body: { branch: args.branch, ref: args.ref } });
        break;
      case "gitlab_branch_delete":
        requireConfirm(args, name);
        ensureString(args.branch, "branch");
        requireConfirmTarget(args, args.branch, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/branches/${encodeURIComponent(args.branch)}`, { method: "DELETE" });
        break;
      case "gitlab_tag_create": {
        requireConfirm(args, name);
        ensureString(args.tag_name, "tag_name");
        ensureString(args.ref, "ref");
        const body = { tag_name: args.tag_name, ref: args.ref };
        if (args.message) body.message = args.message;
        if (args.release_description) body.release_description = args.release_description;
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/tags`, { method: "POST", body });
        break;
      }
      case "gitlab_tag_delete":
        requireConfirm(args, name);
        ensureString(args.tag_name, "tag_name");
        requireConfirmTarget(args, args.tag_name, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/repository/tags/${encodeURIComponent(args.tag_name)}`, { method: "DELETE" });
        break;

      // Pipelines / jobs
      case "gitlab_pipelines_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/pipelines`, { query: { status: args.status, ref: args.ref, sha: args.sha, username: args.username, source: args.source, updated_after: args.updated_after, updated_before: args.updated_before, per_page: args.per_page || 50 } });
        break;
      case "gitlab_pipeline_get":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/pipelines/${args.pipeline_id}`);
        break;
      case "gitlab_pipeline_jobs":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/pipelines/${args.pipeline_id}/jobs`, { query: { scope: args.scope, per_page: args.per_page || 100 } });
        break;
      case "gitlab_pipeline_jobs_failed": {
        const projEnc = resolveProject(args);
        const pipelineId = args.pipeline_id;
        if (!pipelineId) throw new Error("pipeline_id is required");
        const maxJobs = args.max_jobs || 10;
        const jobs = await gl(`/api/v4/projects/${projEnc}/pipelines/${pipelineId}/jobs`, { query: { scope: ["failed"], per_page: 100 } });
        const failed = Array.isArray(jobs) ? jobs.slice(0, maxJobs) : [];
        const enriched = [];
        for (const job of failed) {
          let trace = "";
          let matched = null;
          try {
            trace = await fetchJobTrace(projEnc, job.id);
            const r = tailLinesWithError(trace);
            trace = r.tail;
            matched = r.matched_error_line;
          } catch (e) {
            trace = `[trace fetch failed: ${scrubError(e)}]`;
          }
          enriched.push({
            id: job.id, name: job.name, stage: job.stage, status: job.status,
            failure_reason: job.failure_reason, started_at: job.started_at, finished_at: job.finished_at,
            web_url: job.web_url,
            matched_error_line: matched,
            trace_tail: trace,
          });
        }
        result = { count: enriched.length, jobs: enriched };
        break;
      }
      case "gitlab_job_trace": {
        if (!args.job_id) throw new Error("job_id is required");
        const projEnc = resolveProject(args);
        const text = await fetchJobTrace(projEnc, args.job_id);
        if (args.tail_lines) {
          const lines = text.split(/\r?\n/);
          result = { tail: lines.slice(-args.tail_lines).join("\n") };
        } else {
          result = { trace: text.slice(0, TRACE_MAX_BYTES) };
        }
        break;
      }
      case "gitlab_pipeline_trigger": {
        requireConfirm(args, name);
        ensureString(args.ref, "ref");
        const body = { ref: args.ref };
        if (args.variables) {
          body.variables = Object.entries(args.variables).map(([key, value]) => ({ key, value: String(value) }));
        }
        result = await gl(`/api/v4/projects/${resolveProject(args)}/pipeline`, { method: "POST", body });
        break;
      }
      case "gitlab_pipeline_cancel":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/pipelines/${args.pipeline_id}/cancel`, { method: "POST" });
        break;
      case "gitlab_pipeline_retry":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/pipelines/${args.pipeline_id}/retry`, { method: "POST" });
        break;
      case "gitlab_job_play": {
        requireConfirm(args, name);
        const body = {};
        if (args.job_variables) {
          body.job_variables_attributes = Object.entries(args.job_variables).map(([key, value]) => ({ key, value: String(value) }));
        }
        result = await gl(`/api/v4/projects/${resolveProject(args)}/jobs/${args.job_id}/play`, { method: "POST", body });
        break;
      }
      case "gitlab_job_cancel":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/jobs/${args.job_id}/cancel`, { method: "POST" });
        break;
      case "gitlab_job_retry":
        requireConfirm(args, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/jobs/${args.job_id}/retry`, { method: "POST" });
        break;

      // Releases
      case "gitlab_releases_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/releases`, { query: { per_page: args.per_page || 20 } });
        break;
      case "gitlab_release_create": {
        requireConfirm(args, name);
        ensureString(args.tag_name, "tag_name");
        ensureString(args.description, "description");
        const body = { tag_name: args.tag_name, description: args.description };
        for (const k of ["name", "ref", "milestones", "assets"]) if (args[k] !== undefined) body[k] = args[k];
        result = await gl(`/api/v4/projects/${resolveProject(args)}/releases`, { method: "POST", body });
        break;
      }
      case "gitlab_release_update": {
        requireConfirm(args, name);
        ensureString(args.tag_name, "tag_name");
        const body = {};
        for (const k of ["name", "description", "milestones"]) if (args[k] !== undefined) body[k] = args[k];
        result = await gl(`/api/v4/projects/${resolveProject(args)}/releases/${encodeURIComponent(args.tag_name)}`, { method: "PUT", body });
        break;
      }
      case "gitlab_release_delete":
        requireConfirm(args, name);
        ensureString(args.tag_name, "tag_name");
        requireConfirmTarget(args, args.tag_name, name);
        result = await gl(`/api/v4/projects/${resolveProject(args)}/releases/${encodeURIComponent(args.tag_name)}`, { method: "DELETE" });
        break;

      // Runners / members
      case "gitlab_runners_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/runners`, { query: { scope: args.scope, type: args.type } });
        break;
      case "gitlab_members_list":
        result = await gl(`/api/v4/projects/${resolveProject(args)}/members${args.all ? "/all" : ""}`, { query: { query: args.query, per_page: args.per_page || 100 } });
        break;

      // Project delete
      case "gitlab_project_delete": {
        requireConfirm(args, name);
        const project = args.project_id_or_path || DEFAULT_PROJECT;
        if (!project) throw new Error("project_id_or_path is required");
        requireConfirmTarget(args, String(project), name);
        result = await gl(`/api/v4/projects/${encodeURIComponent(project)}`, { method: "DELETE" });
        break;
      }

      default:
        throw new Error(`Unknown tool: ${name}`);
    }
    return { content: [{ type: "text", text: JSON.stringify(result, null, 2) }] };
  } catch (e) {
    return { isError: true, content: [{ type: "text", text: `ERROR: ${scrubError(e)}` }] };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
process.stderr.write("gitlab-ops-mcp ready\n");
