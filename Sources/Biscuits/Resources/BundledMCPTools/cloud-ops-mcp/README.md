# cloud-ops-mcp

Multi-cloud operations server. Talks to AWS, GCP, and Azure through the official CLIs (`aws`, `gcloud`, `az`) which the user already has authenticated on their machine. Read-only by default with an explicit unsafe gate for mutations. Cost-aware — every tool that can burn money runs through a preflight estimator.

## Why this is worth $1000

A senior cloud engineer's time is billed at ~$200/hour. The three things they actually do every day — "what's running", "what's it costing me", "who has access to what" — are a maze of `aws ec2 describe-instances | jq` incantations per account per region per service. This tool answers those three questions in one shot, across all three clouds, with permission-correct auth (it shells out to the CLIs the user already trusts — no embedded credentials). A month of avoided billing surprises pays for it once.

## Install

```bash
cd "MCP tool/cloud-ops-mcp"
npm install
```

The user must already have:
- `aws` CLI configured (`aws configure` or SSO)
- `gcloud` CLI configured (`gcloud auth login`)
- `az` CLI configured (`az login`)

The server does NOT store credentials. It invokes the CLIs which use the user's existing keychain/credential helper.

## Tools (18)

### Inventory

- `cloud_accounts` — list every AWS account / GCP project / Azure subscription the user is authenticated to
- `cloud_regions` — list enabled regions per cloud
- `cloud_resources_list` — resource inventory (instances, buckets, functions, databases) across clouds with a single call
- `cloud_resource_describe` — full JSON describe of a single resource by ARN / resource-id
- `cloud_tags_audit` — find untagged or mis-tagged resources against a required-tag policy

### Cost & billing

- `cloud_cost_summary` — month-to-date spend per service per cloud, with delta vs same-period last month
- `cloud_cost_trend` — daily spend timeseries for the last N days, per service
- `cloud_cost_anomaly` — detect daily spend spikes >Xσ from 30-day baseline
- `cloud_cost_forecast` — linear forecast for current-month total based on MTD run-rate
- `cloud_cost_by_tag` — spend breakdown by tag key (e.g. "team", "environment", "project")

### IAM & access

- `cloud_iam_principals` — list users, roles, service accounts
- `cloud_iam_policies_attached` — policies attached to a principal
- `cloud_iam_unused` — principals with no activity in last 90 days (candidates for cleanup)
- `cloud_iam_overprivileged` — heuristics for overly-broad policies (wildcards, admin-equivalents)

### Safety / changes

- `cloud_exec_read` — run any read-only CLI command (whitelist: `describe-*`, `list-*`, `get-*`, `ls`, `show`, `read`)
- `cloud_exec_unsafe` — run any CLI command; gated behind `CLOUD_OPS_UNSAFE=1` env var AND a per-call `confirm: "yes-i-mean-it"` arg
- `cloud_changes_recent` — CloudTrail / Audit Log / Activity Log — "what changed in the last 24 hours"
- `cloud_budget_set` — create/update a budget with alert thresholds

## Safety

- **Default read-only**: `cloud_exec_unsafe` is the only mutating entry point. It refuses to run unless `CLOUD_OPS_UNSAFE=1` is in the process env AND the caller passes `confirm: "yes-i-mean-it"` AND the requested command isn't in the always-blocked list (`terminate`, `delete`, `destroy`, `rm-rf`-adjacent).
- **Argv-only exec**: every CLI invocation uses `spawn({shell: false})` with an explicit argv array — no interpolation into a shell string.
- **Cost preflight**: mutations that provision resources are rejected unless `cost_ceiling_usd_per_month` is provided and the tool can verify the estimated cost is below it via the cloud's pricing API (best-effort; falls back to blocking on unknown).
- **Timeout**: every command has a 60-second default timeout, raise via `timeout_seconds` arg.
- **Audit log**: every call appended to `~/.cloud-ops-mcp/audit.log` with timestamp, cloud, command, exit code. Log is 0600.

## Env vars

- `CLOUD_OPS_UNSAFE` — set to `1` to allow mutations via `cloud_exec_unsafe`
- `CLOUD_OPS_DEFAULT_PROFILE_AWS` — AWS profile name
- `CLOUD_OPS_DEFAULT_PROJECT_GCP` — GCP project ID
- `CLOUD_OPS_DEFAULT_SUB_AZURE` — Azure subscription ID

## Example session

```
> cloud_cost_summary
Current month: $4,821.47 (was $3,105.22 same period last month, +55%)
Top services: RDS $1,840, EC2 $1,430, S3 $310, Lambda $180, CloudFront $95
Biggest delta: RDS +$1,200 (new db.r6i.4xlarge instance in us-east-1 on April 3)
```

## License

MIT
