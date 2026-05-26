# invoice-ledger-mcp

MCP server for small-business finance operations. A single JSON "book" file holds customers, invoices, payments, and a double-entry ledger. All money is stored in integer cents to avoid float drift.

## Tools

| Tool | What it does |
|------|--------------|
| `book_init` | Initialize a book with business name, address, tax ID, currency |
| `customer_add` | Add or update a customer with payment terms |
| `invoice_create` | Create an invoice; auto-computes subtotal / discount / tax / total; posts to AR |
| `invoice_render` | Render an invoice to styled HTML (print or PDF-via-browser ready) |
| `payment_record` | Record payment received or sent; auto-marks invoices paid/partial |
| `expense_record` | Shortcut for recording a standalone expense |
| `aging_report` | A/R aging buckets: current, 1-30, 31-60, 61-90, 90+ — grouped by customer |
| `pnl_report` | Profit & Loss for a date range, broken down by Income:* and Expenses:* accounts |
| `cashflow_report` | Inflow vs outflow, categorized, for a date range |
| `sales_tax_report` | Sales tax collected over a period, grouped by rate (for filing) |
| `client_statement` | All invoices + payments for a customer with running balance |
| `late_fee_calc` | Compute late fees per overdue invoice using monthly rate + grace |
| `ledger_list` | Raw ledger entries, filterable by date range or account prefix |

## Install

```bash
cd "MCP tool/invoice-ledger-mcp"
npm install
```

## Run

```bash
npm start
```

Or add to an MCP client's config as a stdio server.

## How it stores data

All state lives in a single JSON file at `book_path`. You pass that path on every call, so you can maintain multiple books (one per entity, one per fiscal year, one per client) with the same MCP process.

The ledger uses standard double-entry accounts:

- `Assets:AR` — accounts receivable (invoices issued, not yet paid)
- `Assets:Cash` — bank / cash balance
- `Liabilities:SalesTax` — sales tax collected, owed to tax authority
- `Income:Sales` — revenue (net of discounts and tax)
- `Expenses:<category>` — expenses grouped by category you supply

Every transaction posts matching debits and credits — the book will never go unbalanced.

## Why this matters

Small businesses that can't afford QuickBooks ($30-200/mo) currently reconcile in spreadsheets that drift, double-count, and break at tax time. A self-contained MCP tool that produces real double-entry books + HTML invoices + tax reports is the difference between "I hope my CPA can figure this out" and a clean set of books they can hand over in January. The aging + late-fee tools alone pay for themselves the first quarter.
