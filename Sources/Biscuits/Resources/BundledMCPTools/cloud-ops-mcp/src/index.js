#!/usr/bin/env node
/**
 * cloud-ops-mcp — Multi-cloud operations server.
 *
 * Shells out to the user's pre-authenticated `aws`, `gcloud`, `az` CLIs.
 * Read-only by default; mutations require CLOUD_OPS_UNSAFE=1 + explicit confirm.
 */

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from '@modelcontextprotocol/sdk/types.js';
import { spawn } from 'node:child_process';
import { promises as fs } from 'node:fs';
import path from 'node:path';
import os from 'node:os';

// ---------------------------------------------------------------------------
// Config + audit log
// ---------------------------------------------------------------------------

const STATE_DIR = path.join(os.homedir(), '.cloud-ops-mcp');
const AUDIT_LOG = path.join(STATE_DIR, 'audit.log');

async function ensureStateDir() {
  await fs.mkdir(STATE_DIR, { recursive: true, mode: 0o700 });
  try {
    await fs.chmod(STATE_DIR, 0o700);
  } catch {}
}

async function audit(entry) {
  await ensureStateDir();
  const line = JSON.stringify({ ts: new Date().toISOString(), ...entry }) + '\n';
  const prev = process.umask(0o077);
  try {
    await fs.appendFile(AUDIT_LOG, line, { mode: 0o600 });
    try { await fs.chmod(AUDIT_LOG, 0o600); } catch {}
  } finally {
    process.umask(prev);
  }
}

// ---------------------------------------------------------------------------
// Shell exec — argv-only
// ---------------------------------------------------------------------------

function runCmd(cmd, args, { timeoutMs = 60_000, env = {} } = {}) {
  return new Promise((resolve) => {
    const child = spawn(cmd, args, {
      shell: false,
      env: { ...process.env, ...env },
    });
    let out = '';
    let err = '';
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      try { child.kill('SIGKILL'); } catch {}
    }, timeoutMs);
    child.stdout.on('data', (d) => { out += d.toString(); if (out.length > 8_000_000) { try { child.kill(); } catch {} } });
    child.stderr.on('data', (d) => { err += d.toString(); if (err.length > 1_000_000) { try { child.kill(); } catch {} } });
    child.on('error', (e) => {
      clearTimeout(timer);
      resolve({ ok: false, code: -1, stdout: out, stderr: err + '\n[spawn error] ' + e.message, timedOut });
    });
    child.on('close', (code) => {
      clearTimeout(timer);
      resolve({ ok: code === 0 && !timedOut, code, stdout: out, stderr: err, timedOut });
    });
  });
}

// ---------------------------------------------------------------------------
// CLI availability checks
// ---------------------------------------------------------------------------

const CLI_CACHE = {};
async function hasCli(name) {
  if (CLI_CACHE[name] !== undefined) return CLI_CACHE[name];
  const r = await runCmd(name, ['--version'], { timeoutMs: 5000 });
  CLI_CACHE[name] = r.ok;
  return r.ok;
}

// ---------------------------------------------------------------------------
// Read-only / unsafe gating
// ---------------------------------------------------------------------------

const READ_ONLY_VERBS = /^(describe|list|get|show|ls|read|lookup|head|status|health|info|search)/i;
const ALWAYS_BLOCKED = [
  /\bterminate\b/i, /\bdelete-(?!-help\b)/i, /\bdestroy\b/i, /\bpurge\b/i,
  /\brm\b\s+-rf/i, /\bshutdown\b/i, /\bforce-(delete|terminate)\b/i,
];

function isReadOnlyInvocation(cli, args) {
  const first = (args[0] || '').toLowerCase();
  // AWS: `aws ec2 describe-instances` → args[0]="ec2", args[1]="describe-..."
  // gcloud: `gcloud compute instances list` → subcommands
  // az: `az vm list` → subcommands
  const joined = args.join(' ');
  if (ALWAYS_BLOCKED.some((p) => p.test(joined))) return false;
  const flat = args.join(' ').toLowerCase();
  return READ_ONLY_VERBS.test(args[0]) || READ_ONLY_VERBS.test(args[1] || '') ||
         / describe-/.test(' ' + flat) || / list\b/.test(' ' + flat) ||
         / get-/.test(' ' + flat) || / show\b/.test(' ' + flat);
}

// ---------------------------------------------------------------------------
// Per-cloud wrappers
// ---------------------------------------------------------------------------

async function awsJson(args) {
  const fullArgs = [...args, '--output', 'json'];
  const r = await runCmd('aws', fullArgs);
  if (!r.ok) return { ok: false, error: r.stderr || `exit ${r.code}`, raw: r };
  try { return { ok: true, data: JSON.parse(r.stdout) }; }
  catch { return { ok: true, data: r.stdout.trim() }; }
}

async function gcloudJson(args) {
  const fullArgs = [...args, '--format', 'json'];
  const r = await runCmd('gcloud', fullArgs);
  if (!r.ok) return { ok: false, error: r.stderr || `exit ${r.code}`, raw: r };
  try { return { ok: true, data: JSON.parse(r.stdout) }; }
  catch { return { ok: true, data: r.stdout.trim() }; }
}

async function azJson(args) {
  const r = await runCmd('az', [...args, '--output', 'json']);
  if (!r.ok) return { ok: false, error: r.stderr || `exit ${r.code}`, raw: r };
  try { return { ok: true, data: JSON.parse(r.stdout) }; }
  catch { return { ok: true, data: r.stdout.trim() }; }
}

// ---------------------------------------------------------------------------
// Tool: list accounts
// ---------------------------------------------------------------------------

async function cloudAccounts() {
  const result = { aws: [], gcp: [], azure: [] };
  if (await hasCli('aws')) {
    const r = await awsJson(['sts', 'get-caller-identity']);
    if (r.ok) result.aws.push(r.data);
    const orgs = await awsJson(['organizations', 'list-accounts']);
    if (orgs.ok && orgs.data?.Accounts) result.aws.push(...orgs.data.Accounts);
  }
  if (await hasCli('gcloud')) {
    const r = await gcloudJson(['projects', 'list']);
    if (r.ok && Array.isArray(r.data)) result.gcp = r.data;
  }
  if (await hasCli('az')) {
    const r = await azJson(['account', 'list']);
    if (r.ok && Array.isArray(r.data)) result.azure = r.data;
  }
  return result;
}

async function cloudRegions(cloud) {
  if (cloud === 'aws' && await hasCli('aws')) {
    const r = await awsJson(['ec2', 'describe-regions']);
    return r.ok ? r.data.Regions?.map((x) => x.RegionName) : { error: r.error };
  }
  if (cloud === 'gcp' && await hasCli('gcloud')) {
    const r = await gcloudJson(['compute', 'regions', 'list']);
    return r.ok ? r.data.map((x) => x.name) : { error: r.error };
  }
  if (cloud === 'azure' && await hasCli('az')) {
    const r = await azJson(['account', 'list-locations']);
    return r.ok ? r.data.map((x) => x.name) : { error: r.error };
  }
  return { error: `${cloud} CLI not available` };
}

// ---------------------------------------------------------------------------
// Tool: resources
// ---------------------------------------------------------------------------

async function cloudResourcesList({ cloud = 'all', region, kinds } = {}) {
  const all = {};
  const want = (k) => !kinds || kinds.includes(k);

  if ((cloud === 'all' || cloud === 'aws') && await hasCli('aws')) {
    all.aws = {};
    if (want('ec2')) {
      const r = await awsJson(['ec2', 'describe-instances', ...(region ? ['--region', region] : [])]);
      all.aws.ec2 = r.ok ? r.data.Reservations?.flatMap((x) => x.Instances || []) : { error: r.error };
    }
    if (want('s3')) {
      const r = await awsJson(['s3api', 'list-buckets']);
      all.aws.s3 = r.ok ? r.data.Buckets : { error: r.error };
    }
    if (want('lambda')) {
      const r = await awsJson(['lambda', 'list-functions', ...(region ? ['--region', region] : [])]);
      all.aws.lambda = r.ok ? r.data.Functions : { error: r.error };
    }
    if (want('rds')) {
      const r = await awsJson(['rds', 'describe-db-instances', ...(region ? ['--region', region] : [])]);
      all.aws.rds = r.ok ? r.data.DBInstances : { error: r.error };
    }
  }
  if ((cloud === 'all' || cloud === 'gcp') && await hasCli('gcloud')) {
    all.gcp = {};
    if (want('compute')) {
      const r = await gcloudJson(['compute', 'instances', 'list']);
      all.gcp.compute = r.ok ? r.data : { error: r.error };
    }
    if (want('storage')) {
      const r = await gcloudJson(['storage', 'buckets', 'list']);
      all.gcp.storage = r.ok ? r.data : { error: r.error };
    }
    if (want('functions')) {
      const r = await gcloudJson(['functions', 'list']);
      all.gcp.functions = r.ok ? r.data : { error: r.error };
    }
  }
  if ((cloud === 'all' || cloud === 'azure') && await hasCli('az')) {
    all.azure = {};
    if (want('vm')) {
      const r = await azJson(['vm', 'list']);
      all.azure.vm = r.ok ? r.data : { error: r.error };
    }
    if (want('storage')) {
      const r = await azJson(['storage', 'account', 'list']);
      all.azure.storage = r.ok ? r.data : { error: r.error };
    }
    if (want('functions')) {
      const r = await azJson(['functionapp', 'list']);
      all.azure.functions = r.ok ? r.data : { error: r.error };
    }
  }
  return all;
}

async function cloudResourceDescribe({ arn }) {
  if (!arn) return { error: 'arn required' };
  if (arn.startsWith('arn:aws:')) {
    const parts = arn.split(':');
    const service = parts[2];
    // Best-effort: for well-known services map to describe commands
    if (service === 'ec2' && arn.includes(':instance/')) {
      const id = arn.split('/').pop();
      return awsJson(['ec2', 'describe-instances', '--instance-ids', id]);
    }
    if (service === 'lambda') {
      const name = arn.split(':function:')[1]?.split(':')[0];
      if (name) return awsJson(['lambda', 'get-function', '--function-name', name]);
    }
    if (service === 's3') {
      const bucket = arn.split(':::')[1];
      if (bucket) return awsJson(['s3api', 'get-bucket-location', '--bucket', bucket]);
    }
    return { error: `no describe handler for ${service}; use cloud_exec_read` };
  }
  if (arn.startsWith('//')) {
    // GCP resource URI
    return gcloudJson(['asset', 'get-resource-history', '--asset-names', arn]);
  }
  if (arn.startsWith('/subscriptions/')) {
    // Azure resource id
    return azJson(['resource', 'show', '--ids', arn]);
  }
  return { error: 'unrecognised resource id format' };
}

// ---------------------------------------------------------------------------
// Tool: cost
// ---------------------------------------------------------------------------

function monthRange(monthsAgo = 0) {
  const now = new Date();
  const start = new Date(now.getFullYear(), now.getMonth() - monthsAgo, 1);
  const end = new Date(now.getFullYear(), now.getMonth() - monthsAgo + 1, 1);
  const fmt = (d) => d.toISOString().slice(0, 10);
  return { start: fmt(start), end: fmt(end) };
}

function daysAgoRange(days) {
  const now = new Date();
  const start = new Date(now.getTime() - days * 86_400_000);
  const fmt = (d) => d.toISOString().slice(0, 10);
  return { start: fmt(start), end: fmt(now) };
}

async function cloudCostSummary() {
  const out = {};
  if (await hasCli('aws')) {
    const cur = monthRange(0);
    const prev = monthRange(1);
    const now = new Date();
    const prevEnd = new Date(prev.end);
    // Take same-days-elapsed slice of prior month for fair comparison
    const daysIntoMonth = now.getDate();
    const prevSliceEnd = new Date(new Date(prev.start).getTime() + daysIntoMonth * 86_400_000);
    const prevSlice = { start: prev.start, end: prevSliceEnd.toISOString().slice(0, 10) };

    const curCost = await awsJson([
      'ce', 'get-cost-and-usage',
      '--time-period', `Start=${cur.start},End=${cur.end}`,
      '--granularity', 'MONTHLY',
      '--metrics', 'UnblendedCost',
      '--group-by', 'Type=DIMENSION,Key=SERVICE',
    ]);
    const prevCost = await awsJson([
      'ce', 'get-cost-and-usage',
      '--time-period', `Start=${prevSlice.start},End=${prevSlice.end}`,
      '--granularity', 'MONTHLY',
      '--metrics', 'UnblendedCost',
      '--group-by', 'Type=DIMENSION,Key=SERVICE',
    ]);
    out.aws = { current: curCost.data, prior_same_period: prevCost.data };
  }
  if (await hasCli('gcloud')) {
    const billingAccount = await gcloudJson(['beta', 'billing', 'accounts', 'list']);
    out.gcp = {
      note: 'GCP cost requires BigQuery billing export or Billing API; CLI does not expose it directly. Use cloud_cost_by_tag with the BQ dataset if configured.',
      billing_accounts: billingAccount.data,
    };
  }
  if (await hasCli('az')) {
    const r = await azJson([
      'consumption', 'usage', 'list',
      '--start-date', monthRange(0).start,
      '--end-date', monthRange(0).end,
    ]);
    out.azure = r.ok ? { usage: r.data } : { error: r.error };
  }
  return out;
}

async function cloudCostTrend({ days = 30 }) {
  const out = {};
  if (await hasCli('aws')) {
    const { start, end } = daysAgoRange(days);
    const r = await awsJson([
      'ce', 'get-cost-and-usage',
      '--time-period', `Start=${start},End=${end}`,
      '--granularity', 'DAILY',
      '--metrics', 'UnblendedCost',
      '--group-by', 'Type=DIMENSION,Key=SERVICE',
    ]);
    out.aws = r.data;
  }
  return out;
}

async function cloudCostAnomaly({ sigma = 2.0, days = 30 }) {
  // Naïve detection: pull daily costs, compute mean+stdev, flag days above mean+sigma*stdev.
  const trend = await cloudCostTrend({ days });
  const flagged = [];
  const aws = trend.aws?.ResultsByTime;
  if (Array.isArray(aws) && aws.length > 5) {
    const daily = aws.map((d) => {
      const total = (d.Groups || []).reduce(
        (s, g) => s + parseFloat(g.Metrics?.UnblendedCost?.Amount ?? '0'), 0,
      );
      return { date: d.TimePeriod.Start, cost: total };
    });
    const mean = daily.reduce((s, d) => s + d.cost, 0) / daily.length;
    const variance = daily.reduce((s, d) => s + (d.cost - mean) ** 2, 0) / daily.length;
    const stdev = Math.sqrt(variance);
    const threshold = mean + sigma * stdev;
    flagged.push(...daily.filter((d) => d.cost > threshold).map((d) => ({ ...d, mean, stdev, threshold })));
  }
  return { flagged, mean_daily: flagged[0]?.mean, stdev: flagged[0]?.stdev };
}

async function cloudCostForecast() {
  if (!(await hasCli('aws'))) return { error: 'aws CLI not available' };
  const now = new Date();
  const mtd = monthRange(0);
  const today = now.toISOString().slice(0, 10);
  const r = await awsJson([
    'ce', 'get-cost-and-usage',
    '--time-period', `Start=${mtd.start},End=${today}`,
    '--granularity', 'MONTHLY',
    '--metrics', 'UnblendedCost',
  ]);
  if (!r.ok) return { error: r.error };
  const total = parseFloat(r.data.ResultsByTime?.[0]?.Total?.UnblendedCost?.Amount ?? '0');
  const daysElapsed = now.getDate();
  const daysInMonth = new Date(now.getFullYear(), now.getMonth() + 1, 0).getDate();
  const forecast = (total / daysElapsed) * daysInMonth;
  return { mtd_spend: total, forecast_month_total: forecast, days_elapsed: daysElapsed, days_in_month: daysInMonth };
}

async function cloudCostByTag({ tag_key }) {
  if (!(await hasCli('aws'))) return { error: 'aws CLI not available' };
  if (!tag_key) return { error: 'tag_key required' };
  const { start, end } = monthRange(0);
  const r = await awsJson([
    'ce', 'get-cost-and-usage',
    '--time-period', `Start=${start},End=${end}`,
    '--granularity', 'MONTHLY',
    '--metrics', 'UnblendedCost',
    '--group-by', `Type=TAG,Key=${tag_key}`,
  ]);
  return r;
}

// ---------------------------------------------------------------------------
// Tool: tags audit
// ---------------------------------------------------------------------------

async function cloudTagsAudit({ required_tags = ['team', 'env'] } = {}) {
  const out = { missing: [], total_scanned: 0 };
  if (await hasCli('aws')) {
    const r = await awsJson(['ec2', 'describe-instances']);
    if (r.ok) {
      const inst = r.data.Reservations?.flatMap((x) => x.Instances || []) || [];
      out.total_scanned += inst.length;
      for (const i of inst) {
        const tags = (i.Tags || []).reduce((acc, t) => ({ ...acc, [t.Key.toLowerCase()]: t.Value }), {});
        const missing = required_tags.filter((t) => !tags[t.toLowerCase()]);
        if (missing.length) {
          out.missing.push({ cloud: 'aws', kind: 'ec2', id: i.InstanceId, missing });
        }
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// Tool: IAM
// ---------------------------------------------------------------------------

async function cloudIamPrincipals({ cloud = 'aws' } = {}) {
  if (cloud === 'aws') {
    const users = await awsJson(['iam', 'list-users']);
    const roles = await awsJson(['iam', 'list-roles']);
    return { users: users.data?.Users, roles: roles.data?.Roles };
  }
  if (cloud === 'gcp') {
    const r = await gcloudJson(['iam', 'service-accounts', 'list']);
    return { service_accounts: r.data };
  }
  if (cloud === 'azure') {
    const u = await azJson(['ad', 'user', 'list']);
    const sp = await azJson(['ad', 'sp', 'list']);
    return { users: u.data, service_principals: sp.data };
  }
  return { error: 'unknown cloud' };
}

async function cloudIamPoliciesAttached({ cloud = 'aws', principal }) {
  if (!principal) return { error: 'principal required' };
  if (cloud === 'aws') {
    // Try user, then role
    const u = await awsJson(['iam', 'list-attached-user-policies', '--user-name', principal]);
    if (u.ok) return { user_policies: u.data.AttachedPolicies };
    const r = await awsJson(['iam', 'list-attached-role-policies', '--role-name', principal]);
    if (r.ok) return { role_policies: r.data.AttachedPolicies };
    return { error: 'principal not found as user or role' };
  }
  if (cloud === 'gcp') {
    const r = await gcloudJson(['projects', 'get-iam-policy', process.env.CLOUD_OPS_DEFAULT_PROJECT_GCP || '-']);
    return r;
  }
  return { error: 'not implemented for this cloud' };
}

async function cloudIamUnused({ cloud = 'aws', days = 90 } = {}) {
  if (cloud !== 'aws') return { error: 'only AWS supported for now' };
  const users = await awsJson(['iam', 'list-users']);
  if (!users.ok) return users;
  const unused = [];
  const cutoff = Date.now() - days * 86_400_000;
  for (const u of users.data.Users || []) {
    const last = u.PasswordLastUsed ? new Date(u.PasswordLastUsed).getTime() : 0;
    if (!last || last < cutoff) unused.push({ username: u.UserName, last_used: u.PasswordLastUsed || null });
  }
  return { unused, threshold_days: days };
}

async function cloudIamOverprivileged({ cloud = 'aws' } = {}) {
  if (cloud !== 'aws') return { error: 'only AWS supported' };
  const policies = await awsJson(['iam', 'list-policies', '--scope', 'Local']);
  if (!policies.ok) return policies;
  const flagged = [];
  for (const p of policies.data.Policies || []) {
    // Fetch the default version and look for wildcards
    const v = await awsJson(['iam', 'get-policy-version', '--policy-arn', p.Arn, '--version-id', p.DefaultVersionId]);
    if (!v.ok) continue;
    const doc = v.data.PolicyVersion?.Document;
    const statements = Array.isArray(doc?.Statement) ? doc.Statement : [doc?.Statement].filter(Boolean);
    for (const st of statements) {
      const actions = Array.isArray(st.Action) ? st.Action : [st.Action];
      const resources = Array.isArray(st.Resource) ? st.Resource : [st.Resource];
      if (st.Effect === 'Allow' && (actions.some((a) => a === '*' || /^.+:\*$/.test(a)) && resources.some((r) => r === '*'))) {
        flagged.push({ policy: p.PolicyName, arn: p.Arn, reason: 'Allow on wildcard action + wildcard resource' });
        break;
      }
    }
  }
  return { flagged };
}

// ---------------------------------------------------------------------------
// Tool: exec (read / unsafe)
// ---------------------------------------------------------------------------

async function cloudExecRead({ cloud, args, timeout_seconds = 60 }) {
  if (!cloud || !Array.isArray(args) || args.length === 0) {
    return { error: 'cloud and args[] required' };
  }
  const cli = cloud === 'aws' ? 'aws' : cloud === 'gcp' ? 'gcloud' : cloud === 'azure' ? 'az' : null;
  if (!cli) return { error: 'cloud must be aws / gcp / azure' };
  if (!isReadOnlyInvocation(cli, args)) {
    return { error: 'command not recognised as read-only. Use cloud_exec_unsafe with confirm if intentional.' };
  }
  const r = await runCmd(cli, args, { timeoutMs: timeout_seconds * 1000 });
  await audit({ tool: 'cloud_exec_read', cloud, args, code: r.code });
  return r;
}

async function cloudExecUnsafe({ cloud, args, confirm, timeout_seconds = 60 }) {
  if (process.env.CLOUD_OPS_UNSAFE !== '1') {
    return { error: 'CLOUD_OPS_UNSAFE=1 must be set in the server env to allow mutations' };
  }
  if (confirm !== 'yes-i-mean-it') {
    return { error: 'confirm must be exactly "yes-i-mean-it"' };
  }
  if (!cloud || !Array.isArray(args) || args.length === 0) {
    return { error: 'cloud and args[] required' };
  }
  const joined = args.join(' ');
  if (ALWAYS_BLOCKED.some((p) => p.test(joined))) {
    return { error: 'command matches always-blocked pattern (terminate/delete/destroy/…)' };
  }
  const cli = cloud === 'aws' ? 'aws' : cloud === 'gcp' ? 'gcloud' : cloud === 'azure' ? 'az' : null;
  if (!cli) return { error: 'cloud must be aws / gcp / azure' };
  const r = await runCmd(cli, args, { timeoutMs: timeout_seconds * 1000 });
  await audit({ tool: 'cloud_exec_unsafe', cloud, args, code: r.code });
  return r;
}

// ---------------------------------------------------------------------------
// Tool: recent changes (audit trail)
// ---------------------------------------------------------------------------

async function cloudChangesRecent({ cloud = 'aws', hours = 24 } = {}) {
  const sinceIso = new Date(Date.now() - hours * 3_600_000).toISOString();
  if (cloud === 'aws') {
    return awsJson([
      'cloudtrail', 'lookup-events',
      '--start-time', sinceIso,
      '--max-results', '50',
    ]);
  }
  if (cloud === 'gcp') {
    return gcloudJson([
      'logging', 'read',
      `timestamp>="${sinceIso}" AND protoPayload.methodName!=""`,
      '--limit', '50',
    ]);
  }
  if (cloud === 'azure') {
    return azJson([
      'monitor', 'activity-log', 'list',
      '--start-time', sinceIso,
      '--max-events', '50',
    ]);
  }
  return { error: 'unknown cloud' };
}

async function cloudBudgetSet({ cloud = 'aws', name, amount_usd, threshold_pct = 80, email } = {}) {
  if (process.env.CLOUD_OPS_UNSAFE !== '1') {
    return { error: 'CLOUD_OPS_UNSAFE=1 required to create budgets' };
  }
  if (!name || !amount_usd) return { error: 'name and amount_usd required' };
  if (cloud !== 'aws') return { error: 'only AWS supported for now' };
  const account = await awsJson(['sts', 'get-caller-identity']);
  if (!account.ok) return account;
  const budget = {
    BudgetName: name,
    BudgetLimit: { Amount: String(amount_usd), Unit: 'USD' },
    TimeUnit: 'MONTHLY',
    BudgetType: 'COST',
  };
  const notif = email ? [{
    Notification: {
      NotificationType: 'ACTUAL',
      ComparisonOperator: 'GREATER_THAN',
      Threshold: threshold_pct,
      ThresholdType: 'PERCENTAGE',
    },
    Subscribers: [{ SubscriptionType: 'EMAIL', Address: email }],
  }] : [];
  const r = await awsJson([
    'budgets', 'create-budget',
    '--account-id', account.data.Account,
    '--budget', JSON.stringify(budget),
    '--notifications-with-subscribers', JSON.stringify(notif),
  ]);
  await audit({ tool: 'cloud_budget_set', cloud, name, amount_usd, threshold_pct, email });
  return r;
}

// ---------------------------------------------------------------------------
// MCP server
// ---------------------------------------------------------------------------

const server = new Server(
  { name: 'cloud-ops-mcp', version: '1.0.0' },
  { capabilities: { tools: {} } },
);

const TOOLS = [
  { name: 'cloud_accounts', description: 'List AWS accounts, GCP projects, Azure subscriptions the user is authenticated to.', inputSchema: { type: 'object', properties: {} } },
  { name: 'cloud_regions', description: 'List enabled regions for a cloud.', inputSchema: { type: 'object', properties: { cloud: { type: 'string', enum: ['aws', 'gcp', 'azure'] } }, required: ['cloud'] } },
  { name: 'cloud_resources_list', description: 'Inventory resources across clouds (ec2/s3/lambda/rds/compute/storage/functions/vm).', inputSchema: { type: 'object', properties: { cloud: { type: 'string', enum: ['all', 'aws', 'gcp', 'azure'] }, region: { type: 'string' }, kinds: { type: 'array', items: { type: 'string' } } } } },
  { name: 'cloud_resource_describe', description: 'Describe a single resource by ARN / GCP URI / Azure resource id.', inputSchema: { type: 'object', properties: { arn: { type: 'string' } }, required: ['arn'] } },
  { name: 'cloud_tags_audit', description: 'Find resources missing required tags.', inputSchema: { type: 'object', properties: { required_tags: { type: 'array', items: { type: 'string' } } } } },
  { name: 'cloud_cost_summary', description: 'MTD spend by service, with delta vs same-period last month.', inputSchema: { type: 'object', properties: {} } },
  { name: 'cloud_cost_trend', description: 'Daily spend timeseries for the last N days.', inputSchema: { type: 'object', properties: { days: { type: 'integer', minimum: 1, maximum: 365 } } } },
  { name: 'cloud_cost_anomaly', description: 'Detect daily spend anomalies (>sigma from 30-day baseline).', inputSchema: { type: 'object', properties: { sigma: { type: 'number' }, days: { type: 'integer' } } } },
  { name: 'cloud_cost_forecast', description: 'Linear forecast for current-month total from MTD run-rate.', inputSchema: { type: 'object', properties: {} } },
  { name: 'cloud_cost_by_tag', description: 'Spend breakdown by tag key.', inputSchema: { type: 'object', properties: { tag_key: { type: 'string' } }, required: ['tag_key'] } },
  { name: 'cloud_iam_principals', description: 'List users/roles/service accounts.', inputSchema: { type: 'object', properties: { cloud: { type: 'string' } } } },
  { name: 'cloud_iam_policies_attached', description: 'Policies attached to a principal.', inputSchema: { type: 'object', properties: { cloud: { type: 'string' }, principal: { type: 'string' } }, required: ['principal'] } },
  { name: 'cloud_iam_unused', description: 'Principals with no activity in last N days.', inputSchema: { type: 'object', properties: { cloud: { type: 'string' }, days: { type: 'integer' } } } },
  { name: 'cloud_iam_overprivileged', description: 'Heuristics for overly-broad policies (wildcard action + wildcard resource).', inputSchema: { type: 'object', properties: { cloud: { type: 'string' } } } },
  { name: 'cloud_exec_read', description: 'Run a read-only CLI command (aws/gcloud/az). Verbs restricted to describe/list/get/show.', inputSchema: { type: 'object', properties: { cloud: { type: 'string' }, args: { type: 'array', items: { type: 'string' } }, timeout_seconds: { type: 'integer' } }, required: ['cloud', 'args'] } },
  { name: 'cloud_exec_unsafe', description: 'Run any CLI command. Requires CLOUD_OPS_UNSAFE=1 env AND confirm="yes-i-mean-it".', inputSchema: { type: 'object', properties: { cloud: { type: 'string' }, args: { type: 'array', items: { type: 'string' } }, confirm: { type: 'string' }, timeout_seconds: { type: 'integer' } }, required: ['cloud', 'args', 'confirm'] } },
  { name: 'cloud_changes_recent', description: 'What changed in the last N hours (CloudTrail / Audit Log / Activity Log).', inputSchema: { type: 'object', properties: { cloud: { type: 'string' }, hours: { type: 'integer' } } } },
  { name: 'cloud_budget_set', description: 'Create/update a budget with alert threshold (AWS only; requires CLOUD_OPS_UNSAFE=1).', inputSchema: { type: 'object', properties: { cloud: { type: 'string' }, name: { type: 'string' }, amount_usd: { type: 'number' }, threshold_pct: { type: 'number' }, email: { type: 'string' } }, required: ['name', 'amount_usd'] } },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  let result;
  try {
    switch (name) {
      case 'cloud_accounts': result = await cloudAccounts(); break;
      case 'cloud_regions': result = await cloudRegions(args.cloud); break;
      case 'cloud_resources_list': result = await cloudResourcesList(args); break;
      case 'cloud_resource_describe': result = await cloudResourceDescribe(args); break;
      case 'cloud_tags_audit': result = await cloudTagsAudit(args); break;
      case 'cloud_cost_summary': result = await cloudCostSummary(); break;
      case 'cloud_cost_trend': result = await cloudCostTrend(args); break;
      case 'cloud_cost_anomaly': result = await cloudCostAnomaly(args); break;
      case 'cloud_cost_forecast': result = await cloudCostForecast(); break;
      case 'cloud_cost_by_tag': result = await cloudCostByTag(args); break;
      case 'cloud_iam_principals': result = await cloudIamPrincipals(args); break;
      case 'cloud_iam_policies_attached': result = await cloudIamPoliciesAttached(args); break;
      case 'cloud_iam_unused': result = await cloudIamUnused(args); break;
      case 'cloud_iam_overprivileged': result = await cloudIamOverprivileged(args); break;
      case 'cloud_exec_read': result = await cloudExecRead(args); break;
      case 'cloud_exec_unsafe': result = await cloudExecUnsafe(args); break;
      case 'cloud_changes_recent': result = await cloudChangesRecent(args); break;
      case 'cloud_budget_set': result = await cloudBudgetSet(args); break;
      default: throw new Error(`unknown tool: ${name}`);
    }
  } catch (err) {
    result = { error: err.message };
  }
  return { content: [{ type: 'text', text: JSON.stringify(result, null, 2) }] };
});

const transport = new StdioServerTransport();
await server.connect(transport);
