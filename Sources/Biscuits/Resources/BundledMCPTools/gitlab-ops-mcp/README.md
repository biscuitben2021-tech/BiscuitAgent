# gitlab-ops-mcp

Production-grade MCP server for the **GitLab REST API v4**. Gives an AI agent end-to-end control of a GitLab tenant (gitlab.com or self-hosted): projects, merge requests, pipelines, jobs, releases, branches, tags, issues, milestones, members, and runners.

## What sets this apart

- **Whole-lifecycle MR coverage.** Open, list, get, approve, merge (with squash + delete-source-branch + when-pipeline-succeeds), close, rebase, attach a discussion, post a thread comment, mark threads resolved. The agent can run the full review loop without context-switching to the GitLab UI.
- **Pipeline forensics in one tool.** `gitlab_pipeline_jobs_failed` returns every failed job in a pipeline with the trailing 200 lines of trace plus the matched error pattern (`error:`, `panic:`, `FAILED`, `Segmentation fault`, etc.) — the single thing you actually want when a pipeline is red and you need to triage in 30 seconds.
- **Release-channel discipline.** `gitlab_release_create` requires a `tag_name`, an annotated `description`, and (optional but recommended) a `milestone` cross-reference. The audit trail in GitLab is complete by construction.
- **Project + group scoping defaults.** Set `GITLAB_DEFAULT_PROJECT` once and every per-project tool defaults to that project; pass `project_id_or_path` per-call to override. Encoded path support means you can pass `mygroup/subgroup/repo` instead of remembering numeric IDs.
- **Self-hosted aware.** `GITLAB_BASE_URL` defaults to `https://gitlab.com` but supports any self-hosted instance on the same API surface.
- **Typo-guard on destructive deletion.** `gitlab_project_delete`, `gitlab_branch_delete`, `gitlab_tag_delete` each require `confirm_target` to equal the resource name exactly. There is no path to "I accidentally deleted the wrong branch with one tool call."
- **Token + Authorization scrubbing in every error.** A failed call never leaks the PAT in returned text.

## Install

```bash
cd gitlab-ops-mcp
npm install
```

## Authentication

Generate a Personal Access Token at **User Settings → Access Tokens** with at minimum `api` scope (or `read_api` if you only need read calls). For self-hosted, request from your group/instance admin.

```bash
export GITLAB_TOKEN=glpat-xxxxxxxxxxxxxxxxxxxx
export GITLAB_BASE_URL=https://gitlab.com           # default; override for self-hosted
export GITLAB_DEFAULT_PROJECT=mygroup/myrepo        # optional
```

## Run

```bash
npm start
```

## Tools

### Read-only (auto-execute)
- `gitlab_whoami`, `gitlab_projects_list`, `gitlab_project_get`, `gitlab_branches_list`, `gitlab_tags_list`, `gitlab_commits_list`, `gitlab_commit_get`, `gitlab_commit_diff`
- MRs: `gitlab_mrs_list`, `gitlab_mr_get`, `gitlab_mr_changes`, `gitlab_mr_discussions`, `gitlab_mr_approvals`
- Issues: `gitlab_issues_list`, `gitlab_issue_get`
- Pipelines: `gitlab_pipelines_list`, `gitlab_pipeline_get`, `gitlab_pipeline_jobs`, `gitlab_pipeline_jobs_failed`, `gitlab_job_trace`
- Releases / runners / members: `gitlab_releases_list`, `gitlab_runners_list`, `gitlab_members_list`

### Mutating (`{ "confirm": true }` required)
- MRs: `gitlab_mr_create`, `gitlab_mr_update`, `gitlab_mr_approve`, `gitlab_mr_unapprove`, `gitlab_mr_merge`, `gitlab_mr_close`, `gitlab_mr_rebase`, `gitlab_mr_comment`, `gitlab_mr_resolve_thread`
- Issues: `gitlab_issue_create`, `gitlab_issue_update`, `gitlab_issue_close`, `gitlab_issue_comment`
- Branches/tags: `gitlab_branch_create`, `gitlab_branch_delete` (`confirm_target`), `gitlab_tag_create`, `gitlab_tag_delete` (`confirm_target`)
- Pipelines: `gitlab_pipeline_trigger`, `gitlab_pipeline_cancel`, `gitlab_pipeline_retry`, `gitlab_job_play`, `gitlab_job_cancel`, `gitlab_job_retry`
- Releases: `gitlab_release_create`, `gitlab_release_update`, `gitlab_release_delete` (`confirm_target`)
- Project: `gitlab_project_delete` (`confirm_target`)

## Why $1000+

GitLab Premium is $29/user/month; Ultimate is $99/user/month. A 100-engineer GitLab Ultimate seat is $120k/year. The operational labor sitting on top of it (release management, pipeline triage, MR review-routing, runner capacity, member-of-group audits) is a 0.5–1.0 FTE platform-engineer at $180–250k loaded.

A "build me an AI agent that triages our flaky CI, opens follow-up MRs for trivial fixes, and rolls forward releases on green main" engagement at a contract DevOps firm is a $15–40k SOW for 2–4 weeks. An agent with this MCP performs that work autonomously — and the value compounds with every minute the team isn't context-switching into the GitLab UI to do the same triage manually.

## Security

- All tokens, `Authorization` and `PRIVATE-TOKEN` header values are scrubbed from every returned error before leaving this server.
- 30s request timeout, 10MB response cap, 429 Retry-After honored once with a 30s ceiling.
- Mutations always require `confirm: true`. Destructive deletes additionally require `confirm_target` to equal the exact resource name. The agent cannot delete the wrong branch / tag / release / project with one tool call.
- Trace fetches are capped at 1MB and tail-trimmed to ≤200 lines on the failed-job convenience tool, so large traces can never blow the agent's context.
