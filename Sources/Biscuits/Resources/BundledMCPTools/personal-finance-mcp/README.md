# personal-finance-mcp

Ingest bank and credit-card CSV exports, categorize transactions with a rule + merchant-memory hybrid, detect recurring charges and forgotten subscriptions, track monthly budgets, and produce cash-flow summaries — all locally in a single SQLite file. No Plaid, no cloud, no screen-scraping.

## Why this is worth $1000

- **Mint** — shut down in 2024, forcing users to a paid successor
- **Monarch** — $100/year
- **YNAB** — $109/year
- **Copilot Money** — $95/year
- **A zombie subscription** — $9.99/mo × 12 months × years-before-you-notice. A single forgotten streaming service detected and cancelled = one full year of this tool's value.

The agent wires into your conversation and can answer questions your banking app can't: "did my grocery spend change after I started WFH?", "what's the all-in cost of cat ownership this year?", "which recurring charges are new in the last 90 days?", "if I cut subscriptions below $5 usefulness, how much do I save?". It reads CSVs you already export — no read-only banking API login, no MFA relay, no third-party sees a single transaction.

## Install

```bash
cd "MCP tool/personal-finance-mcp"
npm install
```

## Tools (14)

### Ingestion
- `fin_ingest_csv` — ingest a bank/credit-card CSV. Auto-detects columns (date/description/amount/category). Returns rows inserted + duplicate rows skipped.
- `fin_accounts_list` — list accounts with balance and date range
- `fin_transactions_recent` — last N transactions across all accounts
- `fin_delete_account` — drop an account and all its transactions

### Categorization
- `fin_category_rule_add` — add a rule like `{ match_regex: "trader joe", category: "groceries" }`. Rules applied left-to-right, first match wins.
- `fin_category_rules_list` — list current rules
- `fin_recategorize` — apply rules to already-ingested transactions
- `fin_category_override` — manually set the category for a specific transaction id (sticky across recategorize)

### Search & analysis
- `fin_search` — full-text search transactions by description, date range, amount range, account, category
- `fin_monthly_summary` — for a given month, return income, expense, net, per-category breakdown
- `fin_category_trend` — for a category, month-over-month spend for last N months (detects change points)
- `fin_merchant_top` — top merchants by spend across a date range, optionally per-category

### Recurring & subscription detection
- `fin_recurring_detect` — cluster transactions with similar amount + monthly/weekly/yearly cadence. Returns candidate recurring charges with confidence score.
- `fin_subscriptions_forgotten` — recurring charges that have continued for 6+ months AND haven't been explicitly categorized as a current subscription. "Zombie" candidates.

## CSV format heuristics

The ingester recognizes the standard column naming of Chase, Wells Fargo, Bank of America, Amex, Capital One, Discover, Citi, Apple Card, UK banks (Barclays, Monzo, Starling), German (DKB, N26), and the generic `Date,Description,Amount` / `Date,Payee,Inflow,Outflow` schema. Case-insensitive; any order. Amount sign convention is normalized so expenses are negative.

## Safety

- **Local-only**: zero outbound network, no cloud API
- **Data at rest**: SQLite at `~/.personal-finance-mcp/finance.db` (0600), state dir 0700
- **Idempotent ingest**: dedupes by `(account, date, amount, description)` hash — safe to re-import a CSV overlap
- **Immutable ingest log**: every ingest recorded with file hash, row count, and timestamp for audit

## Example session

```
> fin_ingest_csv path="~/Downloads/chase-2026-01.csv" account="chase-checking"
Ingested 247 transactions. 3 duplicates skipped.

> fin_monthly_summary month="2026-03"
Income: $7,850
Expense: $6,412
Net: +$1,438
Top categories:
  housing     $2,100
  groceries   $724
  dining      $612
  subs/media  $187
  gas         $143

> fin_subscriptions_forgotten
5 zombie subscription candidates:
1. "MIDJOURNEY" $30/mo for 14 months — never categorized as current
2. "CLASSPASS" $79/mo for 9 months — last used 2025-09-12 per description
3. "AWS" $14/mo for 22 months — personal account, tiny constant spend
4. "DROPBOX PLUS" $11.99/mo for 31 months
5. "LINKEDIN PREMIUM" $39.99/mo for 8 months
```

## License

MIT
