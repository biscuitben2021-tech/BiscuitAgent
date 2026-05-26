#!/usr/bin/env node
// k8s-diagnostic-mcp
// Kubernetes diagnostics via shell-out to kubectl. Focuses on the five
// categories that take up 80% of cluster-ops time: pod failure diagnosis,
// resource right-sizing, HPA tuning, connectivity/DNS checks, and event
// correlation. Read-only except for explicit restart/delete tools.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileP = promisify(execFile);

// ------------------------- helpers ---------------------------------

function argText(v) {
  if (v == null) return "";
  return typeof v === "string" ? v : String(v);
}

function errText(e) {
  if (!e) return "unknown error";
  if (e instanceof Error) return e.message;
  return typeof e === "string" ? e : JSON.stringify(e);
}

function ok(obj) {
  return { content: [{ type: "text", text: JSON.stringify(obj, null, 2) }] };
}

function fail(message) {
  return {
    isError: true,
    content: [{ type: "text", text: JSON.stringify({ error: message }) }],
  };
}

// Validate kubernetes name strings (RFC 1123 subset) so we never shell-inject.
// Namespaces / pod names / deployment names all match this grammar.
const K8S_NAME = /^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$/;
const K8S_LABEL_SEL = /^[A-Za-z0-9_.=,!\-\/]+$/;

function assertName(name, field = "name") {
  const s = argText(name);
  if (!s) throw new Error(`${field} is required`);
  if (s.length > 253) throw new Error(`${field} too long`);
  if (!K8S_NAME.test(s)) throw new Error(`invalid ${field} (must match RFC 1123)`);
  return s;
}

function assertLabelSelector(sel) {
  const s = argText(sel);
  if (!s) return "";
  if (s.length > 512) throw new Error(`label selector too long`);
  if (!K8S_LABEL_SEL.test(s)) throw new Error(`invalid label selector`);
  return s;
}

async function kubectl(args, { timeoutMs = 30000 } = {}) {
  try {
    const { stdout, stderr } = await execFileP("kubectl", args, {
      timeout: timeoutMs,
      maxBuffer: 16 * 1024 * 1024,
    });
    return { stdout, stderr, ok: true };
  } catch (e) {
    return {
      stdout: e.stdout || "",
      stderr: e.stderr || errText(e),
      ok: false,
      code: e.code,
    };
  }
}

async function kubectlJSON(args, opts) {
  const r = await kubectl([...args, "-o", "json"], opts);
  if (!r.ok) throw new Error(`kubectl failed: ${r.stderr.trim()}`);
  return JSON.parse(r.stdout);
}

// ------------------------- resource parsing ------------------------

// Parse memory strings: "512Mi", "1.5Gi", "2G" -> bytes
function parseMem(v) {
  if (v == null) return 0;
  const s = String(v).trim();
  const m = s.match(/^([0-9.]+)\s*([KMGTPE]i?|)$/);
  if (!m) return 0;
  const n = parseFloat(m[1]);
  const unit = m[2];
  const table = {
    "": 1, K: 1e3, M: 1e6, G: 1e9, T: 1e12, P: 1e15, E: 1e18,
    Ki: 1024, Mi: 1024 ** 2, Gi: 1024 ** 3, Ti: 1024 ** 4, Pi: 1024 ** 5, Ei: 1024 ** 6,
  };
  return n * (table[unit] ?? 1);
}

// Parse CPU strings: "500m", "2", "1.5" -> millicores
function parseCPU(v) {
  if (v == null) return 0;
  const s = String(v).trim();
  if (s.endsWith("m")) return parseFloat(s.slice(0, -1));
  return parseFloat(s) * 1000;
}

function fmtMem(bytes) {
  if (bytes >= 1024 ** 3) return (bytes / 1024 ** 3).toFixed(2) + "Gi";
  if (bytes >= 1024 ** 2) return (bytes / 1024 ** 2).toFixed(0) + "Mi";
  if (bytes >= 1024) return (bytes / 1024).toFixed(0) + "Ki";
  return bytes + "B";
}

function fmtCPU(mcpu) {
  if (mcpu >= 1000) return (mcpu / 1000).toFixed(2);
  return mcpu.toFixed(0) + "m";
}

// ------------------------- diagnosis logic -------------------------

function diagnosePod(pod) {
  const findings = [];
  const phase = pod.status?.phase;
  const containerStatuses = pod.status?.containerStatuses || [];
  const initStatuses = pod.status?.initContainerStatuses || [];

  // Pending pods: usually scheduling failure
  if (phase === "Pending") {
    const conds = pod.status?.conditions || [];
    const schedCond = conds.find((c) => c.type === "PodScheduled" && c.status === "False");
    if (schedCond) {
      findings.push({
        severity: "critical",
        category: "scheduling",
        message: `Pod cannot be scheduled: ${schedCond.reason} - ${schedCond.message || ""}`,
        fix_hint: matchScheduleFix(schedCond.reason, schedCond.message),
      });
    }
  }

  for (const cs of [...containerStatuses, ...initStatuses]) {
    const waiting = cs.state?.waiting;
    const terminated = cs.state?.terminated;
    const lastTerm = cs.lastState?.terminated;

    if (waiting) {
      const reason = waiting.reason || "";
      if (reason === "CrashLoopBackOff") {
        findings.push({
          severity: "critical",
          category: "crash_loop",
          container: cs.name,
          message: `Container ${cs.name} is in CrashLoopBackOff (restart count: ${cs.restartCount})`,
          last_termination: lastTerm ? { reason: lastTerm.reason, exit_code: lastTerm.exitCode, signal: lastTerm.signal } : null,
          fix_hint: crashLoopHint(lastTerm),
        });
      } else if (reason === "ImagePullBackOff" || reason === "ErrImagePull") {
        findings.push({
          severity: "critical",
          category: "image_pull",
          container: cs.name,
          message: `Cannot pull image: ${waiting.message || reason}`,
          fix_hint: "Verify image tag exists in registry. Check imagePullSecrets. Confirm node has network access to registry.",
        });
      } else if (reason === "CreateContainerConfigError") {
        findings.push({
          severity: "critical",
          category: "config",
          container: cs.name,
          message: `Config error: ${waiting.message || reason}`,
          fix_hint: "Check referenced ConfigMaps and Secrets exist in namespace. Verify key names match.",
        });
      } else if (reason) {
        findings.push({
          severity: "warn",
          category: "waiting",
          container: cs.name,
          message: `Container waiting: ${reason} - ${waiting.message || ""}`,
        });
      }
    }

    if (terminated && terminated.reason === "OOMKilled") {
      findings.push({
        severity: "critical",
        category: "oom",
        container: cs.name,
        message: `Container ${cs.name} was OOMKilled (exit 137)`,
        fix_hint: "Increase resources.limits.memory. Profile heap usage. Check for memory leaks.",
      });
    }
    if (lastTerm && lastTerm.reason === "OOMKilled") {
      findings.push({
        severity: "warn",
        category: "oom_history",
        container: cs.name,
        message: `Container ${cs.name} was previously OOMKilled (last exit 137)`,
      });
    }
    if (cs.restartCount >= 5) {
      findings.push({
        severity: "warn",
        category: "restart_count",
        container: cs.name,
        message: `High restart count: ${cs.restartCount}`,
      });
    }
    if (cs.ready === false && phase === "Running") {
      findings.push({
        severity: "warn",
        category: "readiness",
        container: cs.name,
        message: `Container running but not ready — readiness probe failing`,
        fix_hint: "Check readinessProbe config (endpoint, port, timeouts). Verify app actually listens on that port.",
      });
    }
  }

  // Resource requests/limits sanity
  const specContainers = pod.spec?.containers || [];
  for (const c of specContainers) {
    const req = c.resources?.requests || {};
    const lim = c.resources?.limits || {};
    if (!req.memory && !lim.memory) {
      findings.push({
        severity: "info",
        category: "resources",
        container: c.name,
        message: `No memory requests or limits set — pod may be evicted under pressure`,
      });
    }
    if (!req.cpu) {
      findings.push({
        severity: "info",
        category: "resources",
        container: c.name,
        message: `No CPU requests set — scheduler will place anywhere (may cause noisy-neighbor issues)`,
      });
    }
  }

  return findings;
}

function matchScheduleFix(reason, message) {
  const m = (message || "").toLowerCase();
  if (m.includes("insufficient cpu")) return "Nodes out of CPU capacity. Reduce pod CPU requests, add nodes, or scale down other workloads.";
  if (m.includes("insufficient memory")) return "Nodes out of memory capacity. Reduce pod memory requests, add nodes, or scale down other workloads.";
  if (m.includes("didn't match") && m.includes("selector")) return "No nodes match the pod's nodeSelector/affinity. Verify node labels.";
  if (m.includes("taint")) return "All candidate nodes have taints the pod doesn't tolerate. Add matching tolerations or remove taints.";
  if (m.includes("volume")) return "PersistentVolume binding issue. Verify StorageClass exists and PVC is bound.";
  return "Check node capacity (kubectl describe nodes), nodeSelector/affinity, taints, and PVC status.";
}

function crashLoopHint(lastTerm) {
  if (!lastTerm) return "Fetch logs: kubectl logs <pod> -c <container> --previous";
  const exit = lastTerm.exitCode;
  if (exit === 137) return "OOMKilled. Increase memory limits.";
  if (exit === 143) return "SIGTERM (graceful shutdown failed to complete in gracePeriod). Check shutdown handlers.";
  if (exit === 139) return "SIGSEGV (segmentation fault). Native code crash — check recent binary changes.";
  if (exit === 1) return "Generic error exit — check container logs for stack trace.";
  if (exit === 127) return "Command not found — check container image ENTRYPOINT/CMD and PATH.";
  if (exit === 126) return "Permission denied running command — check file permissions / securityContext.";
  return `Exit code ${exit}. Check logs with --previous flag for stack trace.`;
}

function diagnoseHPA(hpa) {
  const findings = [];
  const curReplicas = hpa.status?.currentReplicas ?? 0;
  const desiredReplicas = hpa.status?.desiredReplicas ?? 0;
  const minReplicas = hpa.spec?.minReplicas ?? 1;
  const maxReplicas = hpa.spec?.maxReplicas ?? 0;

  if (curReplicas === maxReplicas) {
    findings.push({
      severity: "warn",
      message: `HPA at max replicas (${maxReplicas}) — may be throttled. Consider raising maxReplicas or tuning thresholds.`,
    });
  }
  if (curReplicas === minReplicas && desiredReplicas > minReplicas) {
    findings.push({
      severity: "warn",
      message: `HPA wants to scale up but stuck at min (${minReplicas}). Likely metrics unavailable.`,
    });
  }

  const conds = hpa.status?.conditions || [];
  const ableCond = conds.find((c) => c.type === "AbleToScale");
  const metricsCond = conds.find((c) => c.type === "ScalingActive");
  if (ableCond && ableCond.status === "False") {
    findings.push({ severity: "critical", message: `Cannot scale: ${ableCond.reason} - ${ableCond.message}` });
  }
  if (metricsCond && metricsCond.status === "False") {
    findings.push({
      severity: "critical",
      message: `Metrics unavailable: ${metricsCond.reason} - ${metricsCond.message}`,
      fix_hint: "Install metrics-server: kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml",
    });
  }

  // Check target vs current metric
  const metrics = hpa.status?.currentMetrics || [];
  for (const m of metrics) {
    if (m.resource?.name === "cpu") {
      const cur = m.resource.current?.averageUtilization;
      const target = hpa.spec?.metrics?.find((x) => x.resource?.name === "cpu")?.resource?.target?.averageUtilization;
      if (target && cur != null && cur < target * 0.3) {
        findings.push({
          severity: "info",
          message: `CPU far below target (${cur}% vs ${target}%). HPA unlikely to scale up — consider lowering target or different metric.`,
        });
      }
    }
  }

  return findings;
}

// ------------------------- tool definitions ------------------------

const TOOLS = [
  {
    name: "k8s_context_info",
    description: "Return current kubectl context, cluster version, and node count. Use to confirm you're pointed at the right cluster.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "k8s_diagnose_pod",
    description: "Full diagnostic report for a single pod: phase, container states, reasons, recent events, common-cause match (OOM, CrashLoop, ImagePull, readiness failure), and fix hints.",
    inputSchema: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string" },
        namespace: { type: "string", default: "default" },
      },
    },
  },
  {
    name: "k8s_diagnose_namespace",
    description: "Scan every pod in a namespace and return categorized findings (critical / warn / info). Fast triage when the on-call alarm fires.",
    inputSchema: {
      type: "object",
      properties: {
        namespace: { type: "string", default: "default" },
        label_selector: { type: "string" },
      },
    },
  },
  {
    name: "k8s_recent_events",
    description: "Pull recent warning/error events sorted by timestamp. Filter by namespace or involved-object name. The single most useful triage command.",
    inputSchema: {
      type: "object",
      properties: {
        namespace: { type: "string", default: "default" },
        involved_name: { type: "string" },
        since_minutes: { type: "integer", default: 60 },
      },
    },
  },
  {
    name: "k8s_pod_logs",
    description: "Fetch pod logs. Supports --previous, tail, and container selection. Truncated to 200 KB to fit in context.",
    inputSchema: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string" },
        namespace: { type: "string", default: "default" },
        container: { type: "string" },
        previous: { type: "boolean", default: false },
        tail: { type: "integer", default: 200 },
      },
    },
  },
  {
    name: "k8s_resource_rightsize",
    description: "For each pod matching a selector, compare actual usage (via metrics-server) to requests/limits and recommend new values. The single-most-cost-saving tool in the suite.",
    inputSchema: {
      type: "object",
      properties: {
        namespace: { type: "string", default: "default" },
        label_selector: { type: "string" },
        headroom_pct: { type: "number", default: 25, description: "percent headroom over observed peak" },
      },
    },
  },
  {
    name: "k8s_hpa_diagnose",
    description: "Diagnose HorizontalPodAutoscaler state: scale bounds, metric availability, whether scaling is stuck.",
    inputSchema: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string" },
        namespace: { type: "string", default: "default" },
      },
    },
  },
  {
    name: "k8s_service_connectivity",
    description: "Verify a Service has endpoints, that the selector matches pods, and that target ports exist on those pods. Catches the single most common Service misconfiguration.",
    inputSchema: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string" },
        namespace: { type: "string", default: "default" },
      },
    },
  },
  {
    name: "k8s_dns_check",
    description: "Run DNS resolution check from within the cluster by dispatching an ephemeral busybox pod. Reports resolution path for kubernetes.default, a service, and an external hostname.",
    inputSchema: {
      type: "object",
      properties: {
        namespace: { type: "string", default: "default" },
        target_service: { type: "string", description: "service to resolve, e.g. 'my-svc.default.svc.cluster.local'" },
        target_external: { type: "string", default: "google.com" },
      },
    },
  },
  {
    name: "k8s_deployment_rollout",
    description: "Rollout status + history for a deployment. Flags stuck rollouts, identifies the last-good revision.",
    inputSchema: {
      type: "object",
      required: ["name"],
      properties: {
        name: { type: "string" },
        namespace: { type: "string", default: "default" },
      },
    },
  },
  {
    name: "k8s_node_capacity",
    description: "Report per-node CPU and memory allocatable vs requested. Identifies capacity pressure before the next scale-up fails.",
    inputSchema: {
      type: "object",
      properties: {
        label_selector: { type: "string" },
      },
    },
  },
  {
    name: "k8s_top_consumers",
    description: "Top N pods/nodes by CPU or memory (via metrics-server). Triage: which workload is eating the cluster?",
    inputSchema: {
      type: "object",
      properties: {
        scope: { type: "string", enum: ["pod", "node"], default: "pod" },
        metric: { type: "string", enum: ["cpu", "memory"], default: "cpu" },
        namespace: { type: "string" },
        limit: { type: "integer", default: 10 },
      },
    },
  },
];

// ------------------------- tool handlers ---------------------------

const HANDLERS = {
  async k8s_context_info() {
    const ctx = await kubectl(["config", "current-context"]);
    const ver = await kubectl(["version", "--output=json"]);
    const nodes = await kubectl(["get", "nodes", "-o", "json"]);
    let nodeCount = 0;
    try {
      if (nodes.ok) nodeCount = JSON.parse(nodes.stdout).items?.length || 0;
    } catch {}
    let server = "unknown";
    try {
      if (ver.ok) {
        const v = JSON.parse(ver.stdout);
        server = v.serverVersion?.gitVersion || "unknown";
      }
    } catch {}
    return ok({
      current_context: ctx.stdout.trim() || null,
      server_version: server,
      node_count: nodeCount,
    });
  },

  async k8s_diagnose_pod(args) {
    const name = assertName(args.name, "name");
    const ns = assertName(args.namespace || "default", "namespace");
    let pod;
    try {
      pod = await kubectlJSON(["get", "pod", name, "-n", ns]);
    } catch (e) {
      return fail(errText(e));
    }
    const findings = diagnosePod(pod);
    // Recent events for this pod
    const evr = await kubectl([
      "get", "events", "-n", ns,
      "--field-selector", `involvedObject.name=${name},involvedObject.kind=Pod`,
      "--sort-by=.lastTimestamp",
    ]);
    return ok({
      pod: {
        name: pod.metadata?.name,
        namespace: pod.metadata?.namespace,
        phase: pod.status?.phase,
        node: pod.spec?.nodeName,
        start_time: pod.status?.startTime,
        containers: (pod.spec?.containers || []).map((c) => c.name),
      },
      findings,
      events_text: evr.stdout.trim() || "(no events)",
    });
  },

  async k8s_diagnose_namespace(args) {
    const ns = assertName(args.namespace || "default", "namespace");
    const sel = assertLabelSelector(args.label_selector);
    const a = ["get", "pods", "-n", ns];
    if (sel) a.push("-l", sel);
    let list;
    try {
      list = await kubectlJSON(a);
    } catch (e) {
      return fail(errText(e));
    }
    const results = [];
    let criticalCount = 0;
    let warnCount = 0;
    for (const pod of list.items || []) {
      const findings = diagnosePod(pod);
      if (findings.length === 0) continue;
      const crit = findings.filter((f) => f.severity === "critical").length;
      const warn = findings.filter((f) => f.severity === "warn").length;
      criticalCount += crit;
      warnCount += warn;
      results.push({
        pod: pod.metadata?.name,
        phase: pod.status?.phase,
        findings,
      });
    }
    return ok({
      namespace: ns,
      pod_count: list.items?.length || 0,
      pods_with_issues: results.length,
      critical_findings: criticalCount,
      warn_findings: warnCount,
      pods: results,
    });
  },

  async k8s_recent_events(args) {
    const ns = assertName(args.namespace || "default", "namespace");
    const since = Number(args.since_minutes || 60);
    const a = ["get", "events", "-n", ns, "--sort-by=.lastTimestamp"];
    if (args.involved_name) {
      a.push("--field-selector", `involvedObject.name=${assertName(args.involved_name, "involved_name")}`);
    }
    const r = await kubectl(a);
    if (!r.ok) return fail(r.stderr);
    // Coarse filter: drop events older than since_minutes
    const lines = r.stdout.split("\n");
    const cutoff = Date.now() - since * 60 * 1000;
    const kept = [lines[0]];
    for (let i = 1; i < lines.length; i++) {
      const line = lines[i];
      if (!line.trim()) continue;
      // kubectl get events default table has LAST SEEN as first col (e.g. "3m21s")
      const ageMatch = line.match(/^(\d+(?:\.\d+)?)([smhd])/);
      if (ageMatch) {
        const num = parseFloat(ageMatch[1]);
        const unit = ageMatch[2];
        const ms = num * { s: 1000, m: 60000, h: 3600000, d: 86400000 }[unit];
        if (Date.now() - ms < cutoff) continue;
      }
      kept.push(line);
    }
    return ok({
      namespace: ns,
      since_minutes: since,
      events_text: kept.join("\n"),
    });
  },

  async k8s_pod_logs(args) {
    const name = assertName(args.name, "name");
    const ns = assertName(args.namespace || "default", "namespace");
    const tail = Math.max(1, Math.min(10000, Number(args.tail || 200)));
    const a = ["logs", name, "-n", ns, `--tail=${tail}`];
    if (args.container) a.push("-c", assertName(args.container, "container"));
    if (args.previous) a.push("--previous");
    const r = await kubectl(a, { timeoutMs: 45000 });
    if (!r.ok) return fail(r.stderr || "logs fetch failed");
    const cap = 200 * 1024;
    const out = r.stdout.length > cap
      ? r.stdout.slice(r.stdout.length - cap) + "\n[...truncated head — showing last 200KB]"
      : r.stdout;
    return ok({
      pod: name,
      namespace: ns,
      container: args.container || null,
      previous: !!args.previous,
      tail_lines: tail,
      log_bytes: r.stdout.length,
      logs: out,
    });
  },

  async k8s_resource_rightsize(args) {
    const ns = assertName(args.namespace || "default", "namespace");
    const sel = assertLabelSelector(args.label_selector);
    const headroom = Number(args.headroom_pct || 25) / 100;
    // Get pod specs
    const getArgs = ["get", "pods", "-n", ns];
    if (sel) getArgs.push("-l", sel);
    let list;
    try {
      list = await kubectlJSON(getArgs);
    } catch (e) {
      return fail(errText(e));
    }
    // Get top pods for usage
    const topArgs = ["top", "pods", "-n", ns, "--no-headers", "--containers"];
    if (sel) topArgs.push("-l", sel);
    const topR = await kubectl(topArgs);
    const usage = new Map();
    if (topR.ok) {
      for (const line of topR.stdout.split("\n")) {
        const parts = line.trim().split(/\s+/);
        if (parts.length < 4) continue;
        const [pod, ctr, cpu, mem] = parts;
        usage.set(`${pod}/${ctr}`, { cpu_m: parseCPU(cpu), mem_bytes: parseMem(mem) });
      }
    }
    const recs = [];
    for (const pod of list.items || []) {
      const podName = pod.metadata?.name;
      for (const c of pod.spec?.containers || []) {
        const reqCPU = parseCPU(c.resources?.requests?.cpu);
        const reqMem = parseMem(c.resources?.requests?.memory);
        const limCPU = parseCPU(c.resources?.limits?.cpu);
        const limMem = parseMem(c.resources?.limits?.memory);
        const u = usage.get(`${podName}/${c.name}`) || { cpu_m: 0, mem_bytes: 0 };
        const recCPU = Math.max(50, Math.ceil(u.cpu_m * (1 + headroom)));
        const recMem = Math.max(64 * 1024 * 1024, Math.ceil(u.mem_bytes * (1 + headroom)));
        const cpuDelta = reqCPU ? ((recCPU - reqCPU) / reqCPU) * 100 : null;
        const memDelta = reqMem ? ((recMem - reqMem) / reqMem) * 100 : null;
        recs.push({
          pod: podName,
          container: c.name,
          current: {
            requests: { cpu: fmtCPU(reqCPU), memory: reqMem ? fmtMem(reqMem) : "(unset)" },
            limits: { cpu: limCPU ? fmtCPU(limCPU) : "(unset)", memory: limMem ? fmtMem(limMem) : "(unset)" },
            observed: { cpu: fmtCPU(u.cpu_m), memory: fmtMem(u.mem_bytes) },
          },
          recommended: {
            requests: { cpu: fmtCPU(recCPU), memory: fmtMem(recMem) },
            limits: { cpu: fmtCPU(Math.ceil(recCPU * 2)), memory: fmtMem(Math.ceil(recMem * 1.5)) },
          },
          delta_pct: {
            cpu: cpuDelta == null ? null : Math.round(cpuDelta),
            memory: memDelta == null ? null : Math.round(memDelta),
          },
          savings_note:
            reqCPU > 0 && u.cpu_m < reqCPU * 0.3
              ? "CPU over-provisioned by >3x — significant savings available"
              : reqMem > 0 && u.mem_bytes < reqMem * 0.3
              ? "Memory over-provisioned by >3x — significant savings available"
              : null,
        });
      }
    }
    return ok({
      namespace: ns,
      headroom_pct: Number(args.headroom_pct || 25),
      recommendations: recs,
      note: topR.ok ? null : "metrics-server unavailable — recommendations based on zero observed usage (install metrics-server first)",
    });
  },

  async k8s_hpa_diagnose(args) {
    const name = assertName(args.name, "name");
    const ns = assertName(args.namespace || "default", "namespace");
    let hpa;
    try {
      hpa = await kubectlJSON(["get", "hpa", name, "-n", ns]);
    } catch (e) {
      return fail(errText(e));
    }
    const findings = diagnoseHPA(hpa);
    return ok({
      hpa: {
        name: hpa.metadata?.name,
        namespace: hpa.metadata?.namespace,
        target: hpa.spec?.scaleTargetRef,
        min: hpa.spec?.minReplicas,
        max: hpa.spec?.maxReplicas,
        current: hpa.status?.currentReplicas,
        desired: hpa.status?.desiredReplicas,
        metrics: hpa.spec?.metrics,
      },
      findings,
    });
  },

  async k8s_service_connectivity(args) {
    const name = assertName(args.name, "name");
    const ns = assertName(args.namespace || "default", "namespace");
    let svc, endpoints;
    try {
      svc = await kubectlJSON(["get", "service", name, "-n", ns]);
    } catch (e) {
      return fail(errText(e));
    }
    try {
      endpoints = await kubectlJSON(["get", "endpoints", name, "-n", ns]);
    } catch {
      endpoints = { subsets: [] };
    }
    const findings = [];
    const addrCount = (endpoints.subsets || []).reduce(
      (s, ss) => s + (ss.addresses?.length || 0),
      0
    );
    if (addrCount === 0) {
      findings.push({
        severity: "critical",
        message: `Service has zero ready endpoints — no pods match selector or none are ready`,
        fix_hint: "Check that pods matching the selector exist AND pass their readiness probe.",
      });
    }
    const selector = svc.spec?.selector;
    if (selector) {
      const sel = Object.entries(selector).map(([k, v]) => `${k}=${v}`).join(",");
      try {
        const pods = await kubectlJSON(["get", "pods", "-n", ns, "-l", sel]);
        const matched = pods.items?.length || 0;
        const ready = (pods.items || []).filter(
          (p) => (p.status?.conditions || []).find((c) => c.type === "Ready" && c.status === "True")
        ).length;
        findings.push({
          severity: matched === 0 ? "critical" : ready === 0 ? "critical" : "info",
          message: `Selector matches ${matched} pods, ${ready} are Ready`,
        });
        if (matched > 0) {
          const svcPorts = svc.spec?.ports || [];
          for (const sp of svcPorts) {
            const targetPort = sp.targetPort;
            const containerPorts = (pods.items[0].spec?.containers || []).flatMap((c) => c.ports || []);
            const match = containerPorts.find(
              (cp) => cp.containerPort === targetPort || cp.name === targetPort
            );
            if (!match) {
              findings.push({
                severity: "warn",
                message: `Service port ${sp.port} targets '${targetPort}' but no matching container port declared on pod. Traffic may still work if app listens there, but standard misconfig.`,
              });
            }
          }
        }
      } catch (e) {
        findings.push({ severity: "warn", message: `could not inspect matching pods: ${errText(e)}` });
      }
    }
    return ok({
      service: {
        name: svc.metadata?.name,
        namespace: svc.metadata?.namespace,
        type: svc.spec?.type,
        cluster_ip: svc.spec?.clusterIP,
        ports: svc.spec?.ports,
        selector,
      },
      ready_endpoints: addrCount,
      findings,
    });
  },

  async k8s_dns_check(args) {
    const ns = assertName(args.namespace || "default", "namespace");
    const svcTarget = argText(args.target_service);
    const extTarget = argText(args.target_external) || "google.com";
    if (svcTarget && !/^[a-z0-9.\-]+$/i.test(svcTarget)) {
      return fail("invalid target_service (must be DNS-safe chars)");
    }
    if (!/^[a-z0-9.\-]+$/i.test(extTarget)) {
      return fail("invalid target_external");
    }
    const script = [
      "echo '=== kubernetes.default ==='",
      "nslookup kubernetes.default 2>&1 || true",
      svcTarget ? `echo '=== ${svcTarget} ==='; nslookup ${svcTarget} 2>&1 || true` : "",
      `echo '=== ${extTarget} ==='`,
      `nslookup ${extTarget} 2>&1 || true`,
    ].filter(Boolean).join("\n");
    const r = await kubectl([
      "run", `dns-check-${Date.now()}`,
      "-n", ns,
      "--rm", "-i", "--restart=Never",
      "--image=busybox:1.36",
      "--command", "--",
      "sh", "-c", script,
    ], { timeoutMs: 60000 });
    return ok({
      namespace: ns,
      target_service: svcTarget || null,
      target_external: extTarget,
      result: r.stdout || r.stderr,
      ok: r.ok,
    });
  },

  async k8s_deployment_rollout(args) {
    const name = assertName(args.name, "name");
    const ns = assertName(args.namespace || "default", "namespace");
    const status = await kubectl(["rollout", "status", "deployment", name, "-n", ns, "--timeout=5s"]);
    const history = await kubectl(["rollout", "history", "deployment", name, "-n", ns]);
    let deploy;
    try {
      deploy = await kubectlJSON(["get", "deployment", name, "-n", ns]);
    } catch (e) {
      return fail(errText(e));
    }
    const findings = [];
    const conditions = deploy.status?.conditions || [];
    const progCond = conditions.find((c) => c.type === "Progressing");
    if (progCond && progCond.status === "False") {
      findings.push({
        severity: "critical",
        message: `Rollout stuck: ${progCond.reason} - ${progCond.message}`,
        fix_hint: "Check new ReplicaSet's pods for image-pull / config errors. Consider rollback.",
      });
    }
    const availCond = conditions.find((c) => c.type === "Available");
    if (availCond && availCond.status === "False") {
      findings.push({
        severity: "critical",
        message: `Deployment unavailable: ${availCond.reason} - ${availCond.message}`,
      });
    }
    return ok({
      deployment: name,
      namespace: ns,
      replicas: {
        spec: deploy.spec?.replicas,
        available: deploy.status?.availableReplicas,
        ready: deploy.status?.readyReplicas,
        updated: deploy.status?.updatedReplicas,
        unavailable: deploy.status?.unavailableReplicas,
      },
      rollout_status_text: status.stdout.trim() || status.stderr.trim(),
      rollout_history_text: history.stdout.trim(),
      findings,
    });
  },

  async k8s_node_capacity(args) {
    const sel = assertLabelSelector(args.label_selector);
    const a = ["get", "nodes", "-o", "json"];
    if (sel) a.splice(2, 0, "-l", sel);
    let list;
    try {
      list = await kubectlJSON(a);
    } catch (e) {
      return fail(errText(e));
    }
    const nodes = [];
    for (const n of list.items || []) {
      const alloc = n.status?.allocatable || {};
      const cap = n.status?.capacity || {};
      // Sum pods on this node via separate call
      const podsR = await kubectl(["get", "pods", "--all-namespaces", "-o", "json", "--field-selector", `spec.nodeName=${n.metadata.name}`]);
      let reqCPU = 0, reqMem = 0, pods = 0;
      if (podsR.ok) {
        try {
          const p = JSON.parse(podsR.stdout);
          pods = p.items.length;
          for (const pd of p.items) {
            for (const c of pd.spec?.containers || []) {
              reqCPU += parseCPU(c.resources?.requests?.cpu);
              reqMem += parseMem(c.resources?.requests?.memory);
            }
          }
        } catch {}
      }
      const allocCPU = parseCPU(alloc.cpu);
      const allocMem = parseMem(alloc.memory);
      const cpuPct = allocCPU > 0 ? Math.round((reqCPU / allocCPU) * 100) : 0;
      const memPct = allocMem > 0 ? Math.round((reqMem / allocMem) * 100) : 0;
      nodes.push({
        name: n.metadata?.name,
        pods,
        allocatable: { cpu: fmtCPU(allocCPU), memory: fmtMem(allocMem) },
        capacity: { cpu: cap.cpu, memory: cap.memory },
        requested: { cpu: fmtCPU(reqCPU), memory: fmtMem(reqMem) },
        utilization_pct: { cpu: cpuPct, memory: memPct },
        status: cpuPct > 85 || memPct > 85 ? "pressure" : "ok",
      });
    }
    return ok({ nodes, summary: { count: nodes.length, under_pressure: nodes.filter((n) => n.status === "pressure").length } });
  },

  async k8s_top_consumers(args) {
    const scope = args.scope === "node" ? "nodes" : "pods";
    const metric = args.metric === "memory" ? "memory" : "cpu";
    const limit = Math.max(1, Math.min(100, Number(args.limit || 10)));
    const a = ["top", scope, "--no-headers"];
    if (args.namespace && scope === "pods") a.push("-n", assertName(args.namespace, "namespace"));
    else if (scope === "pods") a.push("--all-namespaces");
    const r = await kubectl(a);
    if (!r.ok) return fail(`kubectl top failed: ${r.stderr.trim() || "is metrics-server installed?"}`);
    const rows = [];
    for (const line of r.stdout.split("\n")) {
      const parts = line.trim().split(/\s+/);
      if (parts.length < 3) continue;
      let obj;
      if (scope === "nodes") {
        const [name, cpu, cpuPct, mem, memPct] = parts;
        obj = { name, cpu_m: parseCPU(cpu), cpu_pct: parseInt(cpuPct) || 0, mem_bytes: parseMem(mem), mem_pct: parseInt(memPct) || 0 };
      } else {
        if (!args.namespace) {
          const [ns, name, cpu, mem] = parts;
          obj = { namespace: ns, name, cpu_m: parseCPU(cpu), mem_bytes: parseMem(mem) };
        } else {
          const [name, cpu, mem] = parts;
          obj = { namespace: args.namespace, name, cpu_m: parseCPU(cpu), mem_bytes: parseMem(mem) };
        }
      }
      rows.push(obj);
    }
    rows.sort((a, b) => (metric === "cpu" ? b.cpu_m - a.cpu_m : b.mem_bytes - a.mem_bytes));
    const top = rows.slice(0, limit).map((r) => ({
      ...r,
      cpu_display: fmtCPU(r.cpu_m),
      memory_display: fmtMem(r.mem_bytes),
    }));
    return ok({ scope, metric, count: top.length, top });
  },
};

// ------------------------- server wiring ---------------------------

const server = new Server(
  { name: "k8s-diagnostic-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  const handler = HANDLERS[name];
  if (!handler) return fail(`unknown tool: ${name}`);
  try {
    return await handler(args || {});
  } catch (e) {
    return fail(errText(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
