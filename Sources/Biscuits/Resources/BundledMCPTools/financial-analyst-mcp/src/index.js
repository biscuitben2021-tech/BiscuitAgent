#!/usr/bin/env node
// financial-analyst-mcp: Production-grade market data + portfolio analytics via MCP.
// Zero-API-key design — uses Yahoo Finance public chart/quoteSummary endpoints.
// Computes moving averages, RSI, MACD, Bollinger bands, volatility, Sharpe,
// max drawdown, correlation matrices, and portfolio-level risk metrics.
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

const UA = "Mozilla/5.0 (compatible; financial-analyst-mcp/1.0)";

function argText(x) {
  return { type: "text", text: typeof x === "string" ? x : JSON.stringify(x, null, 2) };
}
function errText(msg) {
  return { isError: true, content: [argText(`ERROR: ${msg}`)] };
}

async function yfChart(symbol, range = "1y", interval = "1d") {
  const url = `https://query1.finance.yahoo.com/v8/finance/chart/${encodeURIComponent(symbol)}?range=${range}&interval=${interval}`;
  const r = await fetch(url, { headers: { "User-Agent": UA, "Accept": "application/json" } });
  if (!r.ok) throw new Error(`Yahoo chart ${symbol}: HTTP ${r.status}`);
  const j = await r.json();
  const result = j?.chart?.result?.[0];
  if (!result) throw new Error(`No data for ${symbol}`);
  const ts = result.timestamp ?? [];
  const q = result.indicators?.quote?.[0] ?? {};
  const adj = result.indicators?.adjclose?.[0]?.adjclose ?? q.close ?? [];
  const bars = ts.map((t, i) => ({
    t: new Date(t * 1000).toISOString(),
    o: q.open?.[i] ?? null, h: q.high?.[i] ?? null,
    l: q.low?.[i] ?? null, c: q.close?.[i] ?? null,
    v: q.volume?.[i] ?? null, adj: adj[i] ?? null,
  })).filter(b => b.c != null);
  return { symbol, currency: result.meta?.currency, exchange: result.meta?.exchangeName, bars };
}

async function yfQuoteSummary(symbol, modules = ["price", "summaryDetail", "defaultKeyStatistics", "financialData"]) {
  const url = `https://query2.finance.yahoo.com/v10/finance/quoteSummary/${encodeURIComponent(symbol)}?modules=${modules.join(",")}`;
  const r = await fetch(url, { headers: { "User-Agent": UA } });
  if (!r.ok) throw new Error(`Yahoo quoteSummary ${symbol}: HTTP ${r.status}`);
  const j = await r.json();
  return j?.quoteSummary?.result?.[0] ?? null;
}

async function yfSearch(query, limit = 10) {
  const url = `https://query2.finance.yahoo.com/v1/finance/search?q=${encodeURIComponent(query)}&quotesCount=${limit}&newsCount=0`;
  const r = await fetch(url, { headers: { "User-Agent": UA } });
  if (!r.ok) throw new Error(`Yahoo search: HTTP ${r.status}`);
  const j = await r.json();
  return (j?.quotes ?? []).slice(0, limit).map(q => ({
    symbol: q.symbol, name: q.shortname ?? q.longname,
    exchange: q.exchDisp, type: q.typeDisp,
  }));
}

function sma(values, period) {
  const out = new Array(values.length).fill(null);
  let sum = 0;
  for (let i = 0; i < values.length; i++) {
    sum += values[i];
    if (i >= period) sum -= values[i - period];
    if (i >= period - 1) out[i] = sum / period;
  }
  return out;
}

function ema(values, period) {
  const out = new Array(values.length).fill(null);
  const k = 2 / (period + 1);
  let prev = null;
  for (let i = 0; i < values.length; i++) {
    if (i === period - 1) {
      prev = values.slice(0, period).reduce((a, b) => a + b, 0) / period;
      out[i] = prev;
    } else if (i >= period) {
      prev = values[i] * k + prev * (1 - k);
      out[i] = prev;
    }
  }
  return out;
}

function rsi(values, period = 14) {
  const out = new Array(values.length).fill(null);
  if (values.length < period + 1) return out;
  let gain = 0, loss = 0;
  for (let i = 1; i <= period; i++) {
    const d = values[i] - values[i - 1];
    if (d > 0) gain += d; else loss -= d;
  }
  let avgG = gain / period, avgL = loss / period;
  out[period] = avgL === 0 ? 100 : 100 - 100 / (1 + avgG / avgL);
  for (let i = period + 1; i < values.length; i++) {
    const d = values[i] - values[i - 1];
    const g = d > 0 ? d : 0, l = d < 0 ? -d : 0;
    avgG = (avgG * (period - 1) + g) / period;
    avgL = (avgL * (period - 1) + l) / period;
    out[i] = avgL === 0 ? 100 : 100 - 100 / (1 + avgG / avgL);
  }
  return out;
}

function macd(values, fast = 12, slow = 26, signal = 9) {
  const emaFast = ema(values, fast);
  const emaSlow = ema(values, slow);
  const line = values.map((_, i) => (emaFast[i] != null && emaSlow[i] != null) ? emaFast[i] - emaSlow[i] : null);
  const signalValues = line.map(v => v ?? 0);
  const signalLine = ema(signalValues, signal).map((v, i) => line[i] == null ? null : v);
  const hist = line.map((v, i) => (v != null && signalLine[i] != null) ? v - signalLine[i] : null);
  return { macd: line, signal: signalLine, histogram: hist };
}

function bollinger(values, period = 20, multiplier = 2) {
  const mid = sma(values, period);
  const upper = new Array(values.length).fill(null);
  const lower = new Array(values.length).fill(null);
  for (let i = period - 1; i < values.length; i++) {
    const window = values.slice(i - period + 1, i + 1);
    const m = mid[i];
    const variance = window.reduce((s, v) => s + (v - m) ** 2, 0) / period;
    const sd = Math.sqrt(variance);
    upper[i] = m + multiplier * sd;
    lower[i] = m - multiplier * sd;
  }
  return { middle: mid, upper, lower };
}

function logReturns(closes) {
  const r = [];
  for (let i = 1; i < closes.length; i++) r.push(Math.log(closes[i] / closes[i - 1]));
  return r;
}

function stdev(xs) {
  const n = xs.length;
  if (n < 2) return 0;
  const mean = xs.reduce((a, b) => a + b, 0) / n;
  const v = xs.reduce((s, x) => s + (x - mean) ** 2, 0) / (n - 1);
  return Math.sqrt(v);
}

function annualise(periodMean, periodStd, periodsPerYear = 252) {
  return {
    annualReturn: Math.exp(periodMean * periodsPerYear) - 1,
    annualVol: periodStd * Math.sqrt(periodsPerYear),
  };
}

function sharpeRatio(returns, riskFreeAnnual = 0.04, periodsPerYear = 252) {
  if (returns.length < 2) return null;
  const mean = returns.reduce((a, b) => a + b, 0) / returns.length;
  const sd = stdev(returns);
  const { annualReturn, annualVol } = annualise(mean, sd, periodsPerYear);
  return annualVol === 0 ? null : (annualReturn - riskFreeAnnual) / annualVol;
}

function maxDrawdown(closes) {
  let peak = closes[0], maxDD = 0, peakAt = 0, troughAt = 0, tPeakAt = 0;
  for (let i = 1; i < closes.length; i++) {
    if (closes[i] > peak) { peak = closes[i]; tPeakAt = i; }
    const dd = (closes[i] - peak) / peak;
    if (dd < maxDD) { maxDD = dd; peakAt = tPeakAt; troughAt = i; }
  }
  return { maxDrawdown: maxDD, peakIndex: peakAt, troughIndex: troughAt };
}

function correlation(a, b) {
  const n = Math.min(a.length, b.length);
  if (n < 2) return null;
  const ma = a.slice(-n).reduce((s, x) => s + x, 0) / n;
  const mb = b.slice(-n).reduce((s, x) => s + x, 0) / n;
  let num = 0, da = 0, db = 0;
  for (let i = 0; i < n; i++) {
    const xa = a[a.length - n + i] - ma;
    const xb = b[b.length - n + i] - mb;
    num += xa * xb; da += xa * xa; db += xb * xb;
  }
  return (da === 0 || db === 0) ? null : num / Math.sqrt(da * db);
}

const TOOLS = [
  {
    name: "fin_search",
    description: "Search for tickers, funds, indices, or crypto pairs by name or symbol. Returns matching symbols with exchange + type.",
    inputSchema: { type: "object", required: ["query"], properties: { query: { type: "string" }, limit: { type: "number", default: 10 } } },
  },
  {
    name: "fin_quote",
    description: "Get a live quote for one symbol with price, change, market cap, 52-week range, volume, PE, dividend yield, beta, analyst targets.",
    inputSchema: { type: "object", required: ["symbol"], properties: { symbol: { type: "string" } } },
  },
  {
    name: "fin_history",
    description: "OHLCV price history for a symbol over a range (1d,5d,1mo,3mo,6mo,1y,2y,5y,10y,ytd,max) and interval (1m,2m,5m,15m,30m,60m,90m,1h,1d,5d,1wk,1mo,3mo).",
    inputSchema: {
      type: "object",
      required: ["symbol"],
      properties: {
        symbol: { type: "string" },
        range: { type: "string", default: "1y" },
        interval: { type: "string", default: "1d" },
      },
    },
  },
  {
    name: "fin_indicators",
    description: "Compute technical indicators on a symbol's price history. Returns per-bar series for any subset of: SMA20/SMA50/SMA200, EMA12/EMA26, RSI14, MACD(12,26,9), Bollinger(20,2).",
    inputSchema: {
      type: "object",
      required: ["symbol"],
      properties: {
        symbol: { type: "string" },
        range: { type: "string", default: "1y" },
        interval: { type: "string", default: "1d" },
        indicators: {
          type: "array",
          items: { type: "string", enum: ["sma20", "sma50", "sma200", "ema12", "ema26", "rsi", "macd", "bollinger"] },
          default: ["sma50", "sma200", "rsi", "macd"],
        },
      },
    },
  },
  {
    name: "fin_risk_metrics",
    description: "Risk metrics on a symbol: annualised return, volatility, Sharpe, max drawdown, skew, kurtosis, best/worst day.",
    inputSchema: {
      type: "object",
      required: ["symbol"],
      properties: {
        symbol: { type: "string" },
        range: { type: "string", default: "3y" },
        riskFree: { type: "number", default: 0.04 },
      },
    },
  },
  {
    name: "fin_correlation_matrix",
    description: "Pairwise correlation matrix across N symbols, computed on daily log-returns over a date range.",
    inputSchema: {
      type: "object",
      required: ["symbols"],
      properties: {
        symbols: { type: "array", items: { type: "string" }, minItems: 2, maxItems: 20 },
        range: { type: "string", default: "1y" },
      },
    },
  },
  {
    name: "fin_portfolio_analyze",
    description: "Portfolio analytics on a weighted basket. Given holdings [{symbol, weight}], compute portfolio return, volatility, Sharpe, max drawdown, and each holding's contribution to risk.",
    inputSchema: {
      type: "object",
      required: ["holdings"],
      properties: {
        holdings: {
          type: "array",
          items: { type: "object", required: ["symbol", "weight"], properties: { symbol: { type: "string" }, weight: { type: "number" } } },
          minItems: 1, maxItems: 50,
        },
        range: { type: "string", default: "3y" },
        riskFree: { type: "number", default: 0.04 },
      },
    },
  },
];

const server = new Server({ name: "financial-analyst-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case "fin_search": {
        const results = await yfSearch(args.query, args.limit ?? 10);
        return { content: [argText({ results })] };
      }
      case "fin_quote": {
        const r = await yfQuoteSummary(args.symbol);
        if (!r) return errText("No data");
        const price = r.price ?? {};
        const sd = r.summaryDetail ?? {};
        const dks = r.defaultKeyStatistics ?? {};
        const fd = r.financialData ?? {};
        return {
          content: [argText({
            symbol: args.symbol,
            name: price.longName ?? price.shortName,
            exchange: price.exchangeName,
            currency: price.currency,
            price: price.regularMarketPrice?.raw,
            change: price.regularMarketChange?.raw,
            changePct: price.regularMarketChangePercent?.raw,
            marketCap: price.marketCap?.raw,
            volume: sd.regularMarketVolume?.raw,
            avgVol: sd.averageVolume?.raw,
            pe: sd.trailingPE?.raw, forwardPE: sd.forwardPE?.raw,
            dividendYield: sd.dividendYield?.raw,
            beta: dks.beta?.raw,
            range52w: { low: sd.fiftyTwoWeekLow?.raw, high: sd.fiftyTwoWeekHigh?.raw },
            analystTargetMean: fd.targetMeanPrice?.raw,
            recommendation: fd.recommendationKey,
          })],
        };
      }
      case "fin_history": {
        const h = await yfChart(args.symbol, args.range ?? "1y", args.interval ?? "1d");
        return { content: [argText(h)] };
      }
      case "fin_indicators": {
        const h = await yfChart(args.symbol, args.range ?? "1y", args.interval ?? "1d");
        const closes = h.bars.map(b => b.c);
        const want = new Set(args.indicators ?? ["sma50", "sma200", "rsi", "macd"]);
        const out = { symbol: h.symbol, bars: h.bars, indicators: {} };
        if (want.has("sma20")) out.indicators.sma20 = sma(closes, 20);
        if (want.has("sma50")) out.indicators.sma50 = sma(closes, 50);
        if (want.has("sma200")) out.indicators.sma200 = sma(closes, 200);
        if (want.has("ema12")) out.indicators.ema12 = ema(closes, 12);
        if (want.has("ema26")) out.indicators.ema26 = ema(closes, 26);
        if (want.has("rsi")) out.indicators.rsi = rsi(closes, 14);
        if (want.has("macd")) out.indicators.macd = macd(closes);
        if (want.has("bollinger")) out.indicators.bollinger = bollinger(closes);
        return { content: [argText(out)] };
      }
      case "fin_risk_metrics": {
        const h = await yfChart(args.symbol, args.range ?? "3y", "1d");
        const closes = h.bars.map(b => b.c);
        const rets = logReturns(closes);
        if (rets.length < 2) return errText("Not enough bars");
        const mean = rets.reduce((a, b) => a + b, 0) / rets.length;
        const sd = stdev(rets);
        const { annualReturn, annualVol } = annualise(mean, sd);
        const sharpe = sharpeRatio(rets, args.riskFree ?? 0.04);
        const dd = maxDrawdown(closes);
        const sorted = [...rets].sort((a, b) => a - b);
        const skew = rets.reduce((s, r) => s + ((r - mean) / sd) ** 3, 0) / rets.length;
        const kurt = rets.reduce((s, r) => s + ((r - mean) / sd) ** 4, 0) / rets.length - 3;
        return {
          content: [argText({
            symbol: h.symbol,
            bars: h.bars.length,
            annualReturn, annualVol, sharpe,
            maxDrawdown: dd.maxDrawdown,
            maxDrawdownWindow: {
              from: h.bars[dd.peakIndex]?.t, to: h.bars[dd.troughIndex]?.t,
            },
            bestDay: { date: h.bars[rets.indexOf(sorted[sorted.length - 1]) + 1]?.t, return: sorted[sorted.length - 1] },
            worstDay: { date: h.bars[rets.indexOf(sorted[0]) + 1]?.t, return: sorted[0] },
            skewness: skew, excessKurtosis: kurt,
          })],
        };
      }
      case "fin_correlation_matrix": {
        const range = args.range ?? "1y";
        const series = await Promise.all(args.symbols.map(async s => ({
          symbol: s, rets: logReturns((await yfChart(s, range, "1d")).bars.map(b => b.c)),
        })));
        const matrix = {};
        for (const a of series) {
          matrix[a.symbol] = {};
          for (const b of series) {
            matrix[a.symbol][b.symbol] = a.symbol === b.symbol ? 1 : correlation(a.rets, b.rets);
          }
        }
        return { content: [argText({ symbols: args.symbols, matrix })] };
      }
      case "fin_portfolio_analyze": {
        const range = args.range ?? "3y";
        const data = await Promise.all(args.holdings.map(async h => ({
          ...h, bars: (await yfChart(h.symbol, range, "1d")).bars,
        })));
        const totalW = data.reduce((s, h) => s + h.weight, 0);
        if (totalW <= 0) return errText("Weights must be positive");
        const normalised = data.map(h => ({ ...h, weight: h.weight / totalW }));
        const minBars = Math.min(...normalised.map(h => h.bars.length));
        const trimmed = normalised.map(h => ({ ...h, bars: h.bars.slice(-minBars) }));
        const port = new Array(minBars - 1).fill(0);
        for (const h of trimmed) {
          const closes = h.bars.map(b => b.c);
          const rets = logReturns(closes);
          for (let i = 0; i < rets.length; i++) port[i] += rets[i] * h.weight;
        }
        const mean = port.reduce((a, b) => a + b, 0) / port.length;
        const sd = stdev(port);
        const { annualReturn, annualVol } = annualise(mean, sd);
        const sharpe = sharpeRatio(port, args.riskFree ?? 0.04);
        // equity curve
        const equity = [1];
        for (const r of port) equity.push(equity[equity.length - 1] * Math.exp(r));
        const dd = maxDrawdown(equity);
        // per-holding risk contribution (marginal)
        const contrib = trimmed.map(h => {
          const rets = logReturns(h.bars.map(b => b.c));
          const c = correlation(rets, port);
          const vol = stdev(rets) * Math.sqrt(252);
          return { symbol: h.symbol, weight: h.weight, volatility: vol, correlationToPortfolio: c, riskContribution: h.weight * vol * (c ?? 0) };
        });
        return {
          content: [argText({
            holdings: trimmed.map(h => ({ symbol: h.symbol, weight: h.weight })),
            windowBars: minBars,
            annualReturn, annualVol, sharpe,
            maxDrawdown: dd.maxDrawdown,
            riskContribution: contrib,
          })],
        };
      }
      default: return errText(`Unknown tool: ${name}`);
    }
  } catch (err) {
    return errText(err?.message ?? String(err));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
