---
name: api-deprecation-plan
description: Deprecate an API without burning customer trust — timeline in months not days, sunset headers, migration SDK, usage telemetry, and a hard cutoff ceremony everyone saw coming.
trust: curated
version: 1.0.0
categories: [api, product, ops]
---

# api-deprecation-plan

## When to use
Invoke when planning to remove or replace a public API endpoint, a library method, a webhook payload shape, an authentication mechanism, or a SaaS feature customers integrated against. Triggered by: "deprecate", "sunset", "remove this endpoint", "breaking change", "API v2 migration", "end-of-life", "we're turning this off".

## Procedure

1. **Confirm it's actually time to deprecate**. Before planning removal, answer:
   - Do we have a replacement ready AND documented?
   - Is the replacement at least feature-parity, or is it strictly better for all use cases?
   - Can any customer migrate with ≤1 day of engineering effort? If it's a multi-week migration, your timeline needs to accommodate that.
   - If you can't answer all three, you're not ready to announce. Keep working on the replacement first.
2. **Measure before announcing — usage telemetry is non-negotiable**:
   - Instrument the deprecated endpoint with logging keyed on: customer ID, daily call count, which fields of the response they touch.
   - Run for at least 30 days to establish a baseline.
   - Rank customers by usage descending. The top 10 customers account for 80% of calls in almost every API; those 10 need personalized outreach, not a blog post.
3. **Timeline — minimum 6 months for external APIs, 12 months for payment/auth APIs**:
   - **Month 0 (today)**: Announce deprecation. Documentation updated, sunset headers shipped, migration guide published.
   - **Months 1-2**: Personal outreach to top 20% of callers. Email, call, Slack — whatever channel you have.
   - **Months 3-4**: Automated emails to everyone who called the endpoint in the last 30 days. Include: their usage volume, example replacement code for their use case, deadline.
   - **Month 5**: "Brownout" days — return 503 for 1 hour on specific announced days, with the sunset header pointing to the replacement. Teaches lagging customers the endpoint is genuinely going away.
   - **Month 6**: Removal. Endpoint returns 410 Gone with migration URL. Leave the 410 handler in place for 6+ months after removal (don't just delete the route — give lost integrations a clear error).
4. **Sunset headers — RFC 8594 compliant, from day 1 of deprecation**:
   - `Sunset: Sat, 31 Dec 2026 23:59:59 GMT` (exact removal date)
   - `Link: <https://docs.example.com/migrate-v1-to-v2>; rel="sunset"` (migration URL)
   - `Deprecation: @1712707200` (Unix timestamp of when deprecation started, per draft RFC)
   - These headers are machine-parseable. Any integration that logs headers (good integrations) now has the deadline in their logs.
5. **Migration guide — this is the MOST IMPORTANT document in the deprecation**:
   - Side-by-side code examples (before / after) in every language your SDK supports
   - Every field of the old response mapped to a field of the new response (or explicitly called out as "removed — here's why")
   - An FAQ with the actual questions you're getting (not made-up ones)
   - A runnable example (codesandbox / glitch / gist) the customer can fork
   - An estimated migration time ("most customers finish in 2-4 hours")
6. **Migration SDK / compat shim (when the migration is complex)**:
   - For expensive migrations (auth, payments, significant data-model changes), ship a client-side adapter: old API shape on the outside, new API calls under the hood.
   - Mark the adapter deprecated at the same time; it's a 6-12 month bridge, not a permanent ride.
   - This is a gift to customers. It's a ton of work for you. Budget it like a real feature, not "oh, we'll throw something together."
7. **Personalized outreach for top-N customers**:
   - Each in the top-10 gets a named human on your team (account manager or engineer) who owns their migration.
   - Calendar them a 30-min call: show them the migration guide, walk their integration, estimate their effort.
   - Give them a Slack Connect / shared Slack channel for questions during migration.
   - Track their migration status in your CRM (or a simple sheet): "not started / in progress / done".
8. **In-product warning — when you have UI**:
   - Dashboard banner: "Your integration uses an API endpoint that's being removed on {date}. [Review migration guide]"
   - Show it to admins / technical roles, not sales roles; avoid pestering the wrong people.
   - Auto-dismiss once they've migrated (detect by call volume dropping to zero).
9. **Deprecation changelog — one canonical URL** that ALL announcements link to. When a customer's Slack gets "hey, where's that deprecation notice?", they should find one authoritative page with:
   - Timeline with dates
   - Affected endpoints / SDK methods
   - Replacement API
   - Migration guide link
   - Sunset header details
   - Contact for questions
10. **Brownout days — the 5-month checkpoint**:
    - Schedule 2-3 specific future dates when the endpoint will return 503 for 1 hour
    - Announce 2 weeks in advance
    - Every 503 response includes sunset headers + migration URL
    - Forces lagging integrations to notice; gives them a taste of the removal without the full pain
11. **Hard-cutoff day — the ceremony**:
    - Pick a date that is NOT a Friday and NOT adjacent to a major holiday
    - Pre-announce at T-30 days, T-7 days, T-1 day, T-1 hour, T-0 (yes, five reminders, all different channels)
    - Removal is a controlled deploy: flip the flag during business hours in your primary timezone, monitor error rates, be ready to roll back if the telemetry shows an unanticipated break.
12. **Post-removal**:
    - 410 Gone responses for at least 6 months, with migration URL in body
    - Customer-success ticket monitoring for any "my integration broke" — these are customers who ignored every signal; help them migrate now, not argue about the timeline
    - Postmortem the deprecation internally: who migrated late, what signals did we miss, what would we do differently next time

## Pitfalls
- "We'll just email everyone once." Most customer integrations are owned by engineers who have moved teams or companies. You need multiple channels over multiple months.
- Relying on blog posts. No one reads your blog at the timing you need them to.
- Removing the endpoint on the announced date without a staged rollout. The universe's oldest cron job will break at midnight in a timezone you forgot about.
- Skipping the telemetry. Without usage data, you have no idea who's affected or whether migration is happening.
- Forgetting internal customers. Your own services that integrate against your deprecated API also need to migrate. They usually do not.
- Vague sunset dates. "End of Q4" is not a date. Pick a day and publish it.
- No replacement yet. Deprecating before the replacement is ready is a self-own. Customers can't migrate if there's nowhere to migrate TO.
- Public announcement before top customers are notified. They will find out from Twitter and that's bad.
- Removing the 410 handler along with the route. Old integrations getting "Connection refused" or a 404 that maps to "maybe we deleted it" is worse than a clear 410.
- Underestimating your own team's work. You will write the migration guide, answer support questions, run brownout days, update the changelog — this is a project, not a checkbox.

## Verification
- Timeline announced ≥6 months out (≥12 for auth/payments).
- Sunset headers live on every response from the deprecated endpoint.
- Migration guide published at announcement time with working code examples.
- Usage telemetry ranks customers by call volume; top-20% outreached personally.
- Dashboard banner shown to affected customers in-product.
- Deprecation changelog at a single canonical URL, linked from every announcement.
- Brownout day(s) announced and executed 1 month before removal.
- Removal on a non-Friday, non-holiday date, during business hours.
- 410 Gone handler left in place for ≥6 months after removal.

## Output format
```
# API Deprecation Plan: <endpoint / method / feature>

## Summary
- **What's being deprecated**: <>
- **Why**: <1 sentence>
- **Replacement**: <>
- **Deprecation announcement date**: <YYYY-MM-DD>
- **Hard removal date**: <YYYY-MM-DD> (min +6 months, non-Friday)

## Usage telemetry (measured over 30 days)
- Total calls/day: <>
- Unique customers calling: <>
- Top 10 customers by volume: <linked to CRM>
- % of calls from customers on current SDK version: <>

## Communication plan
| Month | Action | Channel | Owner |
|-------|--------|---------|-------|
| 0     | Announce + publish migration guide | Blog + changelog + email | <> |
| 1-2   | Personal outreach, top 20% | Account manager / 1:1 | <> |
| 3-4   | Broadcast email + in-product banner | Email + dashboard | <> |
| 5     | Brownout day(s) | Automated 503 | <> |
| 6     | Hard removal | Deploy | <> |

## Technical implementation
- Sunset header live: <yes/no>, spec-compliant: <yes>
- Migration guide URL: <>
- Compat shim / SDK adapter: <yes/no>, repo: <>
- In-product banner: <yes/no>, shown to roles: <>
- 410 Gone handler: <yes, ships with removal>

## Top-N customer tracker
| Customer | Volume | Owner | Migration status | ETA |
|----------|--------|-------|------------------|-----|
| <>       | <>/day | <>    | not started / in progress / done | <> |

## Post-removal
- 410 Gone handler sunset date: <removal +6 months>
- Postmortem owner: <>
- Postmortem due date: <removal +2 weeks>
```
