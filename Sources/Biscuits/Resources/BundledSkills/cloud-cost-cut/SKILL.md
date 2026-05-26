---
name: cloud-cost-cut
description: Find and quantify cloud cost reduction opportunities — idle resources, over-provisioning, storage rot, egress, commitment coverage, architectural waste.
trust: curated
version: 1.0.0
categories: [operations, finance, infrastructure]
---

# cloud-cost-cut

## When to use
Invoke when the user says "our AWS/GCP/Azure bill is too high", "find cost savings", "we need to cut cloud spend by X%", "cost optimization review", "FinOps pass", "why did our bill spike". Works from a Cost Explorer export, a single CUR/BigQuery billing table, or raw `aws ce get-cost-and-usage` JSON.

## Procedure

1. **Pin the goal quantitatively.** "Cut monthly spend by 25% in 6 weeks without reducing throughput" is actionable. "Save money on AWS" is vanity. Without a number and a date, you'll optimise the wrong thing.
2. **Get 90 days of billing data, not 30.** Monthly views hide weekend idle, end-of-month data loads, seasonal traffic. Pull daily granularity, all services, all tags, grouped by service + usage type + linked account.
3. **Always start with the top-5 services by cost.** The Pareto distribution is unkind: in most cloud bills, EC2 or EKS + S3 + RDS/Aurora + NAT/data transfer + CloudWatch eat 80%+. Obsessing over the long tail is busywork. Ignore anything <5% of the bill until the top-5 are addressed.
4. **Categorize every cost line by optimization type.** Use the 6 buckets — each has a different playbook:
   - **IDLE:** resource provisioned, not used (stopped instances still billed for EBS, unattached EIPs, provisioned DynamoDB with <5% utilization, idle NAT gateways, running dev envs on weekends).
   - **OVERPROVISION:** resource used, sized wrong (4xlarge doing a 2xlarge's work, gp2 when gp3 is cheaper + faster, 1TB RDS with 100GB used, Memcached larger than working set).
   - **STORAGE ROT:** data retained that shouldn't be (S3 versions after object replacement, CloudWatch log groups with infinite retention, EBS snapshots of deleted volumes, orphaned ELB access logs, old AMIs).
   - **EGRESS:** cross-AZ chat, NAT data processing, internet egress, cross-region replication set up and forgotten, CDN origin shield misconfig.
   - **COMMITMENT:** on-demand usage that should be Savings Plan / Reserved Instance / Committed Use Discount / DynamoDB reserved capacity.
   - **ARCHITECTURE:** the problem is the design (Lambda at high RPS where containers would be 10x cheaper; RDS fleet where one multi-tenant schema would do; a mesh of tiny microservices each with its own ALB at $18/mo idle).
5. **Quantify each finding in dollars/month, not percentages or vibes.** "ECS cluster overprovisioned" is not actionable; "3x `m5.2xlarge` tasks at 9% avg CPU, rightsize to `m5.large` saves ~$312/mo, risk low" is. If you can't put a dollar number on it, it doesn't go in the report.
6. **Separate "cheap reversible" from "expensive one-way".** The first priority is bank-this-week wins: shut down an idle RDS replica, delete 400 GB of CloudWatch logs, enable S3 Intelligent Tiering, buy a Savings Plan. Then architectural changes (move service A off Lambda, drop a VPC endpoint) which need engineering time and bake-in risk.
7. **Check commitment coverage last, not first.** A common mistake: rush to buy RIs for current usage, then rightsize two weeks later and be stuck with over-committed capacity for 1-3 years. Rightsize first, commit second.
8. **Inspect data transfer like a detective.** NAT Gateway processing + cross-AZ + inter-region is the invisible third of most bills. Common fixes: VPC endpoints for S3/DynamoDB (kills NAT egress to those services), AZ-local replica routing, CloudFront in front of services that call each other, PrivateLink for SaaS vendors.
9. **Hunt storage class mismatches.** S3 Standard for data that's read once a quarter. EBS gp2 for disks with <3000 IOPS sustained (gp3 is cheaper and faster). EFS Standard for data not accessed in 30+ days (EFS IA is 92% cheaper). Aurora storage with old PITR window. RDS General Purpose at low IOPS (io1/io2 may be cheaper above a threshold, lower below).
10. **Tag hygiene = savings attribution.** Untagged resources are uncontrollable — nobody owns them, nobody turns them off. Before the savings plan, propose a tag policy that makes every dollar attributable to a team. This is often the meta-fix that keeps costs low permanently.
11. **Model the savings before proposing.** For each finding, compute: current $/mo, projected $/mo, delta $/mo, effort (S/M/L engineer-days), risk (low/med/high), reversibility. The sort key is `delta / (effort * risk)`.
12. **Sanity-check against the bill.** If the proposed savings add up to more than the actual spend in a category, the model is wrong. Reconcile each recommendation back to a concrete line on the CUR.

## Pitfalls
- Optimising a cost bucket that's already small. If Lambda is 2% of the bill, a 50% Lambda cut is 1% total. Ignore.
- Buying RIs on workloads scheduled for rearchitecture.
- "Just use spot" without workload analysis. Spot interruption on stateful services costs more than on-demand via lost work + debug time.
- Proposing autoscaling without checking whether cold-start or queue depth makes it a customer-visible slowdown.
- Deleting CloudWatch logs aggressively. Compliance and incident investigation both need the logs you just deleted 2 days before the outage.
- Recommending multi-account consolidation without understanding the blast-radius impact on security and quota separation.
- Not distinguishing list price from actual price. Most enterprise accounts already have a private pricing agreement that invalidates public-price calculations — always use the customer's own CUR/billing export, never public price pages alone.
- Claiming savings that ignore egress implications. Moving a service to a cheaper region doubles the egress cost if its peers stay put.
- Skipping a post-action measurement plan. Without a "verify this saved $X in 30 days" loop, the finding never gets banked.

## Verification
- Every finding has: current $/mo, projected $/mo, delta $/mo, effort, risk, reversibility.
- Findings are sorted by $/effort ratio, not alphabetically or by service.
- The top-5 cost services by spend are each explicitly addressed (or explicitly "no finding, here's why").
- Commitment recommendations come AFTER rightsizing recommendations in the report.
- A "banked wins" section exists separate from "engineering work required".
- A tag-hygiene / attribution recommendation is present.
- Each recommendation has an owner-assignable action item, not just a suggestion.
- Total projected savings reconciles to a specific % of current spend — matches or beats the goal in step 1, or explicitly concedes it doesn't.

## Output format
```
# Cloud Cost Reduction Review — <Account / Org> — <Date>

## Goal
Cut <metric> by <%> in <timeframe> without reducing <throughput/latency/capability>.

## Current Spend Profile (last 90 days)
- Total: $<N>/mo average; $<M>/mo most recent
- Top 5 services: <Service 1> $X (Y%), <Service 2> $X (Y%), ...
- Largest month-over-month change: <Service> +/-$<N> (<driver>)

## Findings by Category

### IDLE ($<total>/mo addressable)
| # | Finding | Current $/mo | Projected $/mo | Delta | Effort | Risk | Reversibility |
|---|---|---|---|---|---|---|---|
| I1 | ... | ... | ... | ... | S | Low | Yes |

### OVERPROVISION ($<total>/mo addressable)
...

### STORAGE ROT ($<total>/mo addressable)
...

### EGRESS / DATA TRANSFER ($<total>/mo addressable)
...

### COMMITMENT COVERAGE ($<total>/mo addressable — apply AFTER rightsizing)
...

### ARCHITECTURE ($<total>/mo addressable — engineering work)
...

## Banked Wins (ship this week)
- [ ] <Action> — owner <name>, delta $<N>/mo, effort S, reversible.
- [ ] ...

## Engineering Work (needs planning)
- [ ] <Action> — owner <name>, delta $<N>/mo, effort L, one-way.
- [ ] ...

## Tag / Attribution Hygiene
- <Current state>: <X%> of spend attributable to a team via tags.
- <Recommendation>: required tags, enforcement mechanism (SCPs / IaC policy), exception process.

## Do Not Do
- <Anti-recommendation 1>: considered and rejected because <reason>.
- <Anti-recommendation 2>: ...

## Measurement Plan
- Banked wins verification: check next bill for <specific Cost Explorer filter>.
- Engineering work verification: dashboard at <URL>, target <metric> by <date>.

## Summary
- Projected monthly savings: $<N> (<X>%).
- Goal (step 1): met / exceeded / shortfall of $<N>.
- Risk profile: <one sentence>.
```
