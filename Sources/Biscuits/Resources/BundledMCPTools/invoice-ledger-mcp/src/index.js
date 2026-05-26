#!/usr/bin/env node
// invoice-ledger-mcp
// Small-business finance operations: invoices, double-entry ledger, P&L,
// cash flow, aging reports (AR/AP), late fees, sales tax, client statements.
//
// Storage: simple JSON file per entity (customers, invoices, ledger, payments).
// All monetary values are integer cents to avoid float drift.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import fs from "node:fs/promises";
import fssync from "node:fs";
import path from "node:path";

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

// Money is always integer cents internally. UI-facing numbers parse as dollars.
function toCents(v) {
  if (v == null || v === "") return 0;
  const n = typeof v === "number" ? v : parseFloat(String(v).replace(/[$,\s]/g, ""));
  if (!Number.isFinite(n)) throw new Error(`invalid amount: ${v}`);
  return Math.round(n * 100);
}

function fmtMoney(cents, currency = "USD") {
  const sign = cents < 0 ? "-" : "";
  const abs = Math.abs(cents);
  const dollars = Math.floor(abs / 100);
  const pennies = abs % 100;
  const grouped = dollars.toLocaleString("en-US");
  const symbol = currency === "USD" ? "$" : "";
  return `${sign}${symbol}${grouped}.${String(pennies).padStart(2, "0")}`;
}

function todayISO() {
  return new Date().toISOString().slice(0, 10);
}

function addDays(iso, days) {
  const d = new Date(iso + "T00:00:00Z");
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().slice(0, 10);
}

function daysBetween(isoA, isoB) {
  const a = new Date(isoA + "T00:00:00Z").getTime();
  const b = new Date(isoB + "T00:00:00Z").getTime();
  return Math.round((b - a) / (24 * 60 * 60 * 1000));
}

function slug(s) {
  return String(s || "")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 60);
}

function escapeHTML(s) {
  return String(s || "")
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;")
    .replaceAll("'", "&#39;");
}

// ------------------------- storage ---------------------------------

function resolveBook(bookPath) {
  if (!bookPath) throw new Error("book_path is required");
  return path.resolve(bookPath);
}

const EMPTY_BOOK = () => ({
  version: 1,
  created_at: todayISO(),
  business: {
    name: "",
    address: "",
    email: "",
    phone: "",
    tax_id: "",
    currency: "USD",
  },
  customers: [],
  vendors: [],
  invoices: [],
  bills: [],
  payments: [],
  ledger: [], // { id, date, memo, lines: [{account, debit, credit}] }
  seq: {
    invoice: 1000,
    bill: 2000,
    payment: 3000,
    ledger: 4000,
  },
});

async function loadBook(bookPath) {
  try {
    const raw = await fs.readFile(bookPath, "utf8");
    const obj = JSON.parse(raw);
    return obj;
  } catch (e) {
    if (e.code === "ENOENT") return EMPTY_BOOK();
    throw e;
  }
}

async function saveBook(bookPath, book) {
  const dir = path.dirname(bookPath);
  await fs.mkdir(dir, { recursive: true });
  const tmp = bookPath + ".tmp";
  await fs.writeFile(tmp, JSON.stringify(book, null, 2), "utf8");
  await fs.rename(tmp, bookPath);
}

function nextSeq(book, kind) {
  book.seq[kind] = (book.seq[kind] || 1000) + 1;
  return book.seq[kind];
}

// ------------------------- accounting ------------------------------
// Double-entry: every transaction's debits must equal credits.
// Common accounts we auto-use:
//   Assets:AR                (accounts receivable)
//   Assets:Cash              (bank / cash)
//   Liabilities:AP           (accounts payable)
//   Liabilities:SalesTax     (collected sales tax owed)
//   Income:Sales             (revenue)
//   Expenses:<category>      (e.g. Expenses:Software)

function postLedger(book, entry) {
  const sumD = entry.lines.reduce((s, l) => s + (l.debit || 0), 0);
  const sumC = entry.lines.reduce((s, l) => s + (l.credit || 0), 0);
  if (sumD !== sumC) {
    throw new Error(`unbalanced ledger entry: debits=${sumD} credits=${sumC}`);
  }
  entry.id = `L-${nextSeq(book, "ledger")}`;
  book.ledger.push(entry);
  return entry.id;
}

// ------------------------- invoice ---------------------------------

function computeInvoiceTotals(invoice) {
  let subtotal = 0;
  for (const li of invoice.lines) {
    const lineTotal = Math.round((li.qty || 1) * toCents(li.unit_price));
    li._total_cents = lineTotal;
    subtotal += lineTotal;
  }
  const discountCents = toCents(invoice.discount || 0);
  const afterDiscount = Math.max(0, subtotal - discountCents);
  const taxRate = Number(invoice.tax_rate || 0);
  const taxCents = Math.round(afterDiscount * (taxRate / 100));
  const totalCents = afterDiscount + taxCents;
  invoice._subtotal_cents = subtotal;
  invoice._discount_cents = discountCents;
  invoice._tax_cents = taxCents;
  invoice._total_cents = totalCents;
  return invoice;
}

function renderInvoiceHTML(book, invoice, customer) {
  const biz = book.business || {};
  const cur = biz.currency || "USD";
  const rows = invoice.lines
    .map(
      (l) => `
        <tr>
          <td>${escapeHTML(l.description || "")}</td>
          <td class="num">${l.qty || 1}</td>
          <td class="num">${fmtMoney(toCents(l.unit_price), cur)}</td>
          <td class="num">${fmtMoney(l._total_cents, cur)}</td>
        </tr>`
    )
    .join("");
  const notes = invoice.notes
    ? `<div class="notes"><strong>Notes</strong><br>${escapeHTML(invoice.notes).replaceAll("\n", "<br>")}</div>`
    : "";
  return `<!doctype html>
<html><head><meta charset="utf-8"><title>Invoice ${escapeHTML(invoice.number)}</title>
<style>
  body { font: 14px -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif; color: #222; margin: 48px; }
  h1 { font-size: 28px; margin: 0 0 4px; letter-spacing: -0.5px; }
  .muted { color: #666; }
  table { width: 100%; border-collapse: collapse; margin-top: 24px; }
  th, td { padding: 10px 8px; text-align: left; border-bottom: 1px solid #e5e5e5; }
  th { font-size: 11px; text-transform: uppercase; letter-spacing: 0.5px; color: #888; }
  .num { text-align: right; font-variant-numeric: tabular-nums; }
  .totals { margin-top: 16px; width: 320px; margin-left: auto; }
  .totals td { border: none; padding: 4px 0; }
  .grand { font-weight: 700; font-size: 16px; border-top: 2px solid #222 !important; padding-top: 8px !important; }
  .meta { display: flex; justify-content: space-between; margin-top: 16px; }
  .meta > div { flex: 1; }
  .notes { margin-top: 40px; padding-top: 16px; border-top: 1px solid #eee; color: #555; }
  .status { display: inline-block; padding: 3px 10px; border-radius: 12px; font-size: 11px; text-transform: uppercase; letter-spacing: 1px; background: #fef3c7; color: #92400e; }
  .status.paid { background: #d1fae5; color: #065f46; }
  .status.overdue { background: #fee2e2; color: #991b1b; }
</style></head><body>
<h1>INVOICE</h1>
<div class="muted">#${escapeHTML(invoice.number)} &middot; <span class="status ${escapeHTML(invoice.status || "due")}">${escapeHTML(invoice.status || "due")}</span></div>

<div class="meta">
  <div>
    <strong>${escapeHTML(biz.name || "")}</strong><br>
    ${escapeHTML(biz.address || "").replaceAll("\n", "<br>")}<br>
    ${escapeHTML(biz.email || "")} &middot; ${escapeHTML(biz.phone || "")}
    ${biz.tax_id ? `<br>Tax ID: ${escapeHTML(biz.tax_id)}` : ""}
  </div>
  <div>
    <strong>Bill to</strong><br>
    ${escapeHTML(customer?.name || invoice.customer_id || "")}<br>
    ${escapeHTML(customer?.address || "").replaceAll("\n", "<br>")}<br>
    ${escapeHTML(customer?.email || "")}
  </div>
  <div>
    <strong>Issued</strong> ${escapeHTML(invoice.issue_date)}<br>
    <strong>Due</strong> ${escapeHTML(invoice.due_date)}<br>
    <strong>Terms</strong> ${escapeHTML(invoice.terms || "Net 30")}
  </div>
</div>

<table>
  <thead><tr><th>Description</th><th class="num">Qty</th><th class="num">Rate</th><th class="num">Amount</th></tr></thead>
  <tbody>${rows}</tbody>
</table>

<table class="totals">
  <tr><td>Subtotal</td><td class="num">${fmtMoney(invoice._subtotal_cents, cur)}</td></tr>
  ${invoice._discount_cents ? `<tr><td>Discount</td><td class="num">-${fmtMoney(invoice._discount_cents, cur)}</td></tr>` : ""}
  ${invoice._tax_cents ? `<tr><td>Tax (${invoice.tax_rate}%)</td><td class="num">${fmtMoney(invoice._tax_cents, cur)}</td></tr>` : ""}
  <tr><td class="grand">Total</td><td class="num grand">${fmtMoney(invoice._total_cents, cur)}</td></tr>
</table>

${notes}
</body></html>`;
}

// ------------------------- aging / reports -------------------------

function computeAging(book, asOf = todayISO()) {
  const buckets = {
    current: 0,
    "1_30": 0,
    "31_60": 0,
    "61_90": 0,
    "90_plus": 0,
  };
  const byCustomer = {};

  for (const inv of book.invoices) {
    if (inv.status === "paid" || inv.status === "void") continue;
    const paid = sumPaymentsForInvoice(book, inv.number);
    const open = (inv._total_cents || 0) - paid;
    if (open <= 0) continue;
    const daysLate = daysBetween(inv.due_date, asOf);
    let bucket;
    if (daysLate < 0) bucket = "current";
    else if (daysLate <= 30) bucket = "1_30";
    else if (daysLate <= 60) bucket = "31_60";
    else if (daysLate <= 90) bucket = "61_90";
    else bucket = "90_plus";
    buckets[bucket] += open;

    byCustomer[inv.customer_id] = byCustomer[inv.customer_id] || {
      current: 0,
      "1_30": 0,
      "31_60": 0,
      "61_90": 0,
      "90_plus": 0,
      total: 0,
    };
    byCustomer[inv.customer_id][bucket] += open;
    byCustomer[inv.customer_id].total += open;
  }
  return { as_of: asOf, buckets, by_customer: byCustomer };
}

function sumPaymentsForInvoice(book, invoiceNumber) {
  return book.payments
    .filter((p) => p.invoice_number === invoiceNumber && p.kind === "received")
    .reduce((s, p) => s + (p._amount_cents || 0), 0);
}

function computePnL(book, startDate, endDate) {
  const income = {};
  const expense = {};
  for (const entry of book.ledger) {
    if (entry.date < startDate || entry.date > endDate) continue;
    for (const line of entry.lines) {
      if (line.account.startsWith("Income:")) {
        income[line.account] = (income[line.account] || 0) + (line.credit || 0) - (line.debit || 0);
      } else if (line.account.startsWith("Expenses:")) {
        expense[line.account] = (expense[line.account] || 0) + (line.debit || 0) - (line.credit || 0);
      }
    }
  }
  const totalIncome = Object.values(income).reduce((s, v) => s + v, 0);
  const totalExpense = Object.values(expense).reduce((s, v) => s + v, 0);
  return {
    period: { start: startDate, end: endDate },
    income,
    expense,
    total_income: totalIncome,
    total_expense: totalExpense,
    net_income: totalIncome - totalExpense,
  };
}

function computeCashFlow(book, startDate, endDate) {
  let inflow = 0;
  let outflow = 0;
  const byCategory = {};
  for (const p of book.payments) {
    if (p.date < startDate || p.date > endDate) continue;
    if (p.kind === "received") {
      inflow += p._amount_cents || 0;
      byCategory["in:" + (p.category || "sales")] = (byCategory["in:" + (p.category || "sales")] || 0) + (p._amount_cents || 0);
    } else if (p.kind === "sent") {
      outflow += p._amount_cents || 0;
      byCategory["out:" + (p.category || "uncategorized")] = (byCategory["out:" + (p.category || "uncategorized")] || 0) + (p._amount_cents || 0);
    }
  }
  return {
    period: { start: startDate, end: endDate },
    inflow,
    outflow,
    net_cash: inflow - outflow,
    by_category: byCategory,
  };
}

function computeSalesTax(book, startDate, endDate) {
  // Sum tax collected from invoices issued in range.
  let taxCollected = 0;
  let taxableSales = 0;
  const byRate = {};
  for (const inv of book.invoices) {
    if (inv.status === "void") continue;
    if (inv.issue_date < startDate || inv.issue_date > endDate) continue;
    taxCollected += inv._tax_cents || 0;
    const taxable = (inv._subtotal_cents || 0) - (inv._discount_cents || 0);
    taxableSales += taxable;
    const r = String(inv.tax_rate || 0);
    byRate[r] = byRate[r] || { taxable_sales: 0, tax_collected: 0 };
    byRate[r].taxable_sales += taxable;
    byRate[r].tax_collected += inv._tax_cents || 0;
  }
  return {
    period: { start: startDate, end: endDate },
    taxable_sales: taxableSales,
    tax_collected: taxCollected,
    by_rate: byRate,
  };
}

// ------------------------- tool definitions ------------------------

const TOOLS = [
  {
    name: "book_init",
    description: "Initialize a new book of accounts with business info. Creates the JSON file if missing.",
    inputSchema: {
      type: "object",
      required: ["book_path", "business_name"],
      properties: {
        book_path: { type: "string" },
        business_name: { type: "string" },
        address: { type: "string" },
        email: { type: "string" },
        phone: { type: "string" },
        tax_id: { type: "string" },
        currency: { type: "string", default: "USD" },
      },
    },
  },
  {
    name: "customer_add",
    description: "Add or update a customer.",
    inputSchema: {
      type: "object",
      required: ["book_path", "id", "name"],
      properties: {
        book_path: { type: "string" },
        id: { type: "string" },
        name: { type: "string" },
        email: { type: "string" },
        address: { type: "string" },
        payment_terms_days: { type: "integer", default: 30 },
      },
    },
  },
  {
    name: "invoice_create",
    description: "Create an invoice. Computes subtotal, discount, tax, total. Auto-assigns invoice number.",
    inputSchema: {
      type: "object",
      required: ["book_path", "customer_id", "lines"],
      properties: {
        book_path: { type: "string" },
        customer_id: { type: "string" },
        issue_date: { type: "string", description: "YYYY-MM-DD, defaults to today" },
        due_date: { type: "string", description: "YYYY-MM-DD, defaults to today + terms" },
        terms: { type: "string", default: "Net 30" },
        lines: {
          type: "array",
          items: {
            type: "object",
            required: ["description", "unit_price"],
            properties: {
              description: { type: "string" },
              qty: { type: "number", default: 1 },
              unit_price: { type: "number" },
            },
          },
        },
        discount: { type: "number", default: 0 },
        tax_rate: { type: "number", default: 0, description: "percent, e.g. 8.25" },
        notes: { type: "string" },
      },
    },
  },
  {
    name: "invoice_render",
    description: "Render an invoice to HTML (and optionally PDF-like paginated HTML). Writes to out_path.",
    inputSchema: {
      type: "object",
      required: ["book_path", "invoice_number", "out_path"],
      properties: {
        book_path: { type: "string" },
        invoice_number: { type: "string" },
        out_path: { type: "string" },
      },
    },
  },
  {
    name: "payment_record",
    description: "Record a payment received (customer) or sent (vendor). Posts matching ledger entries.",
    inputSchema: {
      type: "object",
      required: ["book_path", "kind", "amount", "date"],
      properties: {
        book_path: { type: "string" },
        kind: { type: "string", enum: ["received", "sent"] },
        amount: { type: "number" },
        date: { type: "string", description: "YYYY-MM-DD" },
        invoice_number: { type: "string", description: "for received payments" },
        vendor_id: { type: "string", description: "for sent payments" },
        category: { type: "string", description: "expense category for sent payments" },
        memo: { type: "string" },
        method: { type: "string", description: "wire/ach/card/check/other" },
      },
    },
  },
  {
    name: "expense_record",
    description: "Record a standalone expense (posts to Expenses:<category> / Assets:Cash).",
    inputSchema: {
      type: "object",
      required: ["book_path", "amount", "category", "date"],
      properties: {
        book_path: { type: "string" },
        amount: { type: "number" },
        category: { type: "string", description: "e.g. Software, Travel, Payroll" },
        date: { type: "string" },
        memo: { type: "string" },
      },
    },
  },
  {
    name: "aging_report",
    description: "Accounts receivable aging report with standard buckets (current, 1-30, 31-60, 61-90, 90+).",
    inputSchema: {
      type: "object",
      required: ["book_path"],
      properties: {
        book_path: { type: "string" },
        as_of: { type: "string", description: "YYYY-MM-DD, defaults to today" },
      },
    },
  },
  {
    name: "pnl_report",
    description: "Profit & Loss statement for a date range.",
    inputSchema: {
      type: "object",
      required: ["book_path", "start_date", "end_date"],
      properties: {
        book_path: { type: "string" },
        start_date: { type: "string" },
        end_date: { type: "string" },
      },
    },
  },
  {
    name: "cashflow_report",
    description: "Cash-flow summary (inflow vs outflow, categorized) for a date range.",
    inputSchema: {
      type: "object",
      required: ["book_path", "start_date", "end_date"],
      properties: {
        book_path: { type: "string" },
        start_date: { type: "string" },
        end_date: { type: "string" },
      },
    },
  },
  {
    name: "sales_tax_report",
    description: "Sales tax collected over a date range, grouped by rate.",
    inputSchema: {
      type: "object",
      required: ["book_path", "start_date", "end_date"],
      properties: {
        book_path: { type: "string" },
        start_date: { type: "string" },
        end_date: { type: "string" },
      },
    },
  },
  {
    name: "client_statement",
    description: "Generate a customer statement: all invoices + payments over a date range with running balance.",
    inputSchema: {
      type: "object",
      required: ["book_path", "customer_id"],
      properties: {
        book_path: { type: "string" },
        customer_id: { type: "string" },
        start_date: { type: "string" },
        end_date: { type: "string" },
      },
    },
  },
  {
    name: "late_fee_calc",
    description: "Compute late fees per overdue invoice using configurable rate (monthly %) and grace period.",
    inputSchema: {
      type: "object",
      required: ["book_path"],
      properties: {
        book_path: { type: "string" },
        monthly_rate_pct: { type: "number", default: 1.5 },
        grace_days: { type: "integer", default: 0 },
        as_of: { type: "string" },
      },
    },
  },
  {
    name: "ledger_list",
    description: "List ledger entries, optionally filtered by date range or account prefix.",
    inputSchema: {
      type: "object",
      required: ["book_path"],
      properties: {
        book_path: { type: "string" },
        start_date: { type: "string" },
        end_date: { type: "string" },
        account_prefix: { type: "string", description: "e.g. 'Expenses:' or 'Income:Sales'" },
      },
    },
  },
];

// ------------------------- tool handlers ---------------------------

const HANDLERS = {
  async book_init(args) {
    const p = resolveBook(args.book_path);
    const book = fssync.existsSync(p) ? await loadBook(p) : EMPTY_BOOK();
    book.business = {
      name: argText(args.business_name),
      address: argText(args.address),
      email: argText(args.email),
      phone: argText(args.phone),
      tax_id: argText(args.tax_id),
      currency: argText(args.currency) || "USD",
    };
    await saveBook(p, book);
    return ok({ book_path: p, business: book.business });
  },

  async customer_add(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const id = argText(args.id);
    const existing = book.customers.find((c) => c.id === id);
    const rec = {
      id,
      name: argText(args.name),
      email: argText(args.email),
      address: argText(args.address),
      payment_terms_days: args.payment_terms_days || 30,
    };
    if (existing) Object.assign(existing, rec);
    else book.customers.push(rec);
    await saveBook(p, book);
    return ok({ customer: rec, total_customers: book.customers.length });
  },

  async invoice_create(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const customer = book.customers.find((c) => c.id === argText(args.customer_id));
    if (!customer) return fail(`customer not found: ${args.customer_id}`);
    const issueDate = argText(args.issue_date) || todayISO();
    const terms = argText(args.terms) || "Net 30";
    const termDays = (() => {
      const m = terms.match(/Net\s+(\d+)/i);
      return m ? parseInt(m[1], 10) : customer.payment_terms_days || 30;
    })();
    const dueDate = argText(args.due_date) || addDays(issueDate, termDays);
    const num = nextSeq(book, "invoice");
    const invoice = {
      number: String(num),
      customer_id: customer.id,
      issue_date: issueDate,
      due_date: dueDate,
      terms,
      lines: (args.lines || []).map((l) => ({
        description: argText(l.description),
        qty: Number(l.qty || 1),
        unit_price: Number(l.unit_price || 0),
      })),
      discount: Number(args.discount || 0),
      tax_rate: Number(args.tax_rate || 0),
      notes: argText(args.notes),
      status: "due",
      created_at: todayISO(),
    };
    computeInvoiceTotals(invoice);
    book.invoices.push(invoice);

    // Post to ledger: debit AR, credit Income:Sales (+ SalesTax if any)
    const lines = [
      { account: "Assets:AR", debit: invoice._total_cents, credit: 0 },
      { account: "Income:Sales", debit: 0, credit: invoice._subtotal_cents - invoice._discount_cents },
    ];
    if (invoice._tax_cents > 0) {
      lines.push({ account: "Liabilities:SalesTax", debit: 0, credit: invoice._tax_cents });
    }
    postLedger(book, {
      date: issueDate,
      memo: `Invoice #${invoice.number} to ${customer.name}`,
      lines,
    });

    await saveBook(p, book);
    return ok({
      number: invoice.number,
      total: invoice._total_cents,
      total_display: fmtMoney(invoice._total_cents, book.business?.currency || "USD"),
      due_date: invoice.due_date,
      subtotal: invoice._subtotal_cents,
      tax: invoice._tax_cents,
      discount: invoice._discount_cents,
    });
  },

  async invoice_render(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const inv = book.invoices.find((i) => i.number === argText(args.invoice_number));
    if (!inv) return fail(`invoice not found: ${args.invoice_number}`);
    const customer = book.customers.find((c) => c.id === inv.customer_id);
    computeInvoiceTotals(inv);
    const html = renderInvoiceHTML(book, inv, customer);
    const out = path.resolve(argText(args.out_path));
    await fs.mkdir(path.dirname(out), { recursive: true });
    await fs.writeFile(out, html, "utf8");
    return ok({
      out_path: out,
      invoice_number: inv.number,
      total_display: fmtMoney(inv._total_cents, book.business?.currency || "USD"),
    });
  },

  async payment_record(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const kind = argText(args.kind);
    if (kind !== "received" && kind !== "sent") return fail(`kind must be 'received' or 'sent'`);
    const amount = toCents(args.amount);
    const date = argText(args.date);
    if (!date) return fail(`date is required`);

    const pay = {
      id: `P-${nextSeq(book, "payment")}`,
      kind,
      _amount_cents: amount,
      amount: Number(args.amount),
      date,
      invoice_number: argText(args.invoice_number) || null,
      vendor_id: argText(args.vendor_id) || null,
      category: argText(args.category) || null,
      memo: argText(args.memo),
      method: argText(args.method) || "ach",
    };
    book.payments.push(pay);

    if (kind === "received") {
      // Debit Cash, Credit AR
      postLedger(book, {
        date,
        memo: `Payment received${pay.invoice_number ? ` for #${pay.invoice_number}` : ""}`,
        lines: [
          { account: "Assets:Cash", debit: amount, credit: 0 },
          { account: "Assets:AR", debit: 0, credit: amount },
        ],
      });
      // Mark invoice paid if fully covered
      if (pay.invoice_number) {
        const inv = book.invoices.find((i) => i.number === pay.invoice_number);
        if (inv) {
          const totalPaid = sumPaymentsForInvoice(book, inv.number);
          if (totalPaid >= (inv._total_cents || 0)) inv.status = "paid";
          else inv.status = "partial";
        }
      }
    } else {
      // Sent: Debit Expenses:<category>, Credit Cash
      const acct = `Expenses:${pay.category || "Uncategorized"}`;
      postLedger(book, {
        date,
        memo: `Payment sent${pay.vendor_id ? ` to ${pay.vendor_id}` : ""}`,
        lines: [
          { account: acct, debit: amount, credit: 0 },
          { account: "Assets:Cash", debit: 0, credit: amount },
        ],
      });
    }
    await saveBook(p, book);
    return ok({ payment_id: pay.id, kind, amount_display: fmtMoney(amount, book.business?.currency || "USD") });
  },

  async expense_record(args) {
    return HANDLERS.payment_record({
      book_path: args.book_path,
      kind: "sent",
      amount: args.amount,
      date: args.date,
      category: args.category,
      memo: args.memo,
      method: "other",
    });
  },

  async aging_report(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const aging = computeAging(book, argText(args.as_of) || todayISO());
    const cur = book.business?.currency || "USD";
    return ok({
      ...aging,
      buckets_display: Object.fromEntries(
        Object.entries(aging.buckets).map(([k, v]) => [k, fmtMoney(v, cur)])
      ),
    });
  },

  async pnl_report(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const pnl = computePnL(book, argText(args.start_date), argText(args.end_date));
    const cur = book.business?.currency || "USD";
    return ok({
      ...pnl,
      total_income_display: fmtMoney(pnl.total_income, cur),
      total_expense_display: fmtMoney(pnl.total_expense, cur),
      net_income_display: fmtMoney(pnl.net_income, cur),
    });
  },

  async cashflow_report(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const cf = computeCashFlow(book, argText(args.start_date), argText(args.end_date));
    const cur = book.business?.currency || "USD";
    return ok({
      ...cf,
      inflow_display: fmtMoney(cf.inflow, cur),
      outflow_display: fmtMoney(cf.outflow, cur),
      net_cash_display: fmtMoney(cf.net_cash, cur),
    });
  },

  async sales_tax_report(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const rpt = computeSalesTax(book, argText(args.start_date), argText(args.end_date));
    const cur = book.business?.currency || "USD";
    return ok({
      ...rpt,
      taxable_sales_display: fmtMoney(rpt.taxable_sales, cur),
      tax_collected_display: fmtMoney(rpt.tax_collected, cur),
    });
  },

  async client_statement(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const customerID = argText(args.customer_id);
    const customer = book.customers.find((c) => c.id === customerID);
    if (!customer) return fail(`customer not found: ${customerID}`);
    const start = argText(args.start_date) || "0000-01-01";
    const end = argText(args.end_date) || "9999-12-31";

    const events = [];
    for (const inv of book.invoices) {
      if (inv.customer_id !== customerID) continue;
      if (inv.issue_date < start || inv.issue_date > end) continue;
      events.push({
        date: inv.issue_date,
        kind: "invoice",
        number: inv.number,
        amount: inv._total_cents || 0,
        due_date: inv.due_date,
        status: inv.status,
      });
    }
    for (const pay of book.payments) {
      if (pay.kind !== "received") continue;
      if (!pay.invoice_number) continue;
      const inv = book.invoices.find((i) => i.number === pay.invoice_number);
      if (!inv || inv.customer_id !== customerID) continue;
      if (pay.date < start || pay.date > end) continue;
      events.push({
        date: pay.date,
        kind: "payment",
        invoice_number: pay.invoice_number,
        amount: -(pay._amount_cents || 0),
        method: pay.method,
      });
    }
    events.sort((a, b) => a.date.localeCompare(b.date));
    let running = 0;
    for (const e of events) {
      running += e.amount;
      e.running_balance = running;
    }
    const cur = book.business?.currency || "USD";
    return ok({
      customer,
      period: { start, end },
      events: events.map((e) => ({ ...e, amount_display: fmtMoney(e.amount, cur), running_display: fmtMoney(e.running_balance, cur) })),
      closing_balance: running,
      closing_balance_display: fmtMoney(running, cur),
    });
  },

  async late_fee_calc(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const asOf = argText(args.as_of) || todayISO();
    const monthlyRate = Number(args.monthly_rate_pct || 1.5) / 100;
    const grace = Number(args.grace_days || 0);
    const results = [];
    let total = 0;
    for (const inv of book.invoices) {
      if (inv.status === "paid" || inv.status === "void") continue;
      const paid = sumPaymentsForInvoice(book, inv.number);
      const open = (inv._total_cents || 0) - paid;
      if (open <= 0) continue;
      const daysLate = daysBetween(inv.due_date, asOf) - grace;
      if (daysLate <= 0) continue;
      const monthsLate = daysLate / 30;
      const fee = Math.round(open * monthlyRate * monthsLate);
      total += fee;
      results.push({
        invoice_number: inv.number,
        customer_id: inv.customer_id,
        open_amount: open,
        days_late: daysLate,
        fee,
      });
    }
    const cur = book.business?.currency || "USD";
    return ok({
      as_of: asOf,
      monthly_rate_pct: Number(args.monthly_rate_pct || 1.5),
      grace_days: grace,
      total_fees: total,
      total_fees_display: fmtMoney(total, cur),
      results,
    });
  },

  async ledger_list(args) {
    const p = resolveBook(args.book_path);
    const book = await loadBook(p);
    const start = argText(args.start_date) || "0000-01-01";
    const end = argText(args.end_date) || "9999-12-31";
    const prefix = argText(args.account_prefix);
    const filtered = book.ledger
      .filter((e) => e.date >= start && e.date <= end)
      .filter((e) => !prefix || e.lines.some((l) => l.account.startsWith(prefix)));
    return ok({ count: filtered.length, entries: filtered });
  },
};

// ------------------------- server wiring ---------------------------

const server = new Server(
  { name: "invoice-ledger-mcp", version: "1.0.0" },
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
