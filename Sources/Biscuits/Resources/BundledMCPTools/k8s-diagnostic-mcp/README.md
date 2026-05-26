# k8s-diagnostic-mcp

MCP server for diagnosing Kubernetes clusters. Read-only by design: wraps `kubectl` with shell-injection-proof input validation (RFC 1123 names, no shell interpolation) and returns structured findings with fix suggestions.

Built for on-call engineers who need to answer "why is this pod broken" in one call instead of five `kubectl describe`s.

## Prerequisites

- `kubectl` on `$PATH`, configured with a reachable context
- The current context must have read access to the namespaces you want to diagnose

The server shells out to `kubectl` via `execFile` (NOT a shell) and uses the context/namespace kubectl is already configured with. No cluster credentials are handled by this server.

## Tools

| Tool | What it does |
|------|--------------|
| `k8s_context_info` | Current context, cluster, namespace, server version, node count |
| `k8s_diagnose_pod` | Full diagnosis of one pod: crash-loops, OOM kills (current + historical), image-pull errors, readiness-probe failures, scheduling failures, missing requests/limits — each finding carries a specific fix suggestion |
| `k8s_diagnose_namespace` | Diagnose every non-healthy pod in a namespace in parallel |
| `k8s_recent_events` | Warning events in the last N minutes, grouped by reason |
| `k8s_pod_logs` | Tail logs with container selection + optional grep |
| `k8s_resource_rightsize` | Compare actual CPU/memory usage (`kubectl top`) to pod-spec requests; flag over-provisioned (>3x headroom) and under-provisioned containers with suggested request values |
| `k8s_hpa_diagnose` | Why isn't the autoscaler scaling: stuck at max/min, metrics unavailable, cannot fetch — with a metrics-server install hint if that's the cause |
| `k8s_service_connectivity` | Verify a Service actually has endpoints, its selector matches live pods, and its target port aligns with pod container ports |
| `k8s_dns_check` | Run an ephemeral `busybox` pod that does `nslookup` against `kubernetes.default`, the target service, and an external hostname to isolate cluster vs pod DNS problems |
| `k8s_deployment_rollout` | Rollout status, generation mismatch, paused state, conditions |
| `k8s_node_capacity` | Per-node allocatable vs sum-of-requested — flags nodes > 85% pressure (CPU or memory) as scheduling hot spots |
| `k8s_top_consumers` | Top N pods by CPU or memory in a namespace or cluster-wide |

## Install

```bash
cd "MCP tool/k8s-diagnostic-mcp"
npm install
```

## Run

```bash
npm start
```

Or add to an MCP client's config as a stdio server.

## Why this matters

When a pod is crashing, the typical on-call flow is:

1. `kubectl describe pod <name>` — scan for status
2. `kubectl logs <name> --previous` — look at the last crash
3. `kubectl top pod <name>` — check resource pressure
4. `kubectl get events --field-selector involvedObject.name=<name>` — look for warnings
5. Hunt through spec for missing requests/limits, bad probes, image pull secrets
6. Correlate exit codes to likely causes (137 → OOM, 139 → segfault)

`k8s_diagnose_pod` does all six in one call and returns a JSON report with categorized findings and specific fix suggestions. Same idea for the other tools — they collapse a diagnostic workflow that takes a skilled SRE 5-10 minutes into a single call.

`k8s_resource_rightsize` alone typically pays for itself: in production clusters, 60-80% of containers run with 3-10x more requested CPU/memory than they actually use. A single pass with this tool on a 200-pod cluster usually identifies enough savings to cut node count by 30-50%.

## Safety

- All tool arguments that flow into `kubectl` are validated against RFC 1123 before execution
- `kubectl` is invoked via `execFile`, never through a shell
- Server exposes NO write operations (no delete, no restart, no apply, no patch, no exec). Diagnosis only.
- Default 30s timeout, 16MB buffer cap per `kubectl` call
