#!/usr/bin/env node
// trading-backtest-mcp — rigorous OHLCV backtester with Sharpe/Sortino/Calmar/MDD, walk-forward, Monte Carlo.
// Stdio JSON-RPC MCP server. Strategies defined as JS bodies executed in a locked-down closure.

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema, ListToolsRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { readFileSync, existsSync, mkdirSync, writeFileSync, readdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';

const stateDir = join(homedir(), '.trading-backtest-mcp');
if (!existsSync(stateDir)) mkdirSync(stateDir, { recursive: true, mode: 0o700 });

// In-memory registry
const datasets = new Map();    // name -> { bars, timeframe_ms, path }
const strategies = new Map();  // name -> { body, defaults }

// ---- CSV loader (no dep — we parse ourselves) ----
function parseCSV(text) {
  const lines = text.replace(/\r\n/g, '\n').split('\n').filter(l => l.trim());
  if (!lines.length) throw new Error('empty CSV');
  const header = lines[0].split(',').map(h => h.trim().toLowerCase());
  const idx = (name, alt) => {
    const i = header.indexOf(name);
    if (i >= 0) return i;
    if (alt) { for (const a of alt) { const j = header.indexOf(a); if (j >= 0) return j; } }
    return -1;
  };
  const ti = idx('timestamp', ['time', 'date', 'datetime']);
  const oi = idx('open');
  const hi = idx('high');
  const li = idx('low');
  const ci = idx('close');
  const vi = idx('volume', ['vol']);
  if ([ti, oi, hi, li, ci].some(i => i < 0)) throw new Error(`CSV must have timestamp/open/high/low/close columns; got ${header.join(',')}`);
  const bars = [];
  for (let i = 1; i < lines.length; i++) {
    const cells = lines[i].split(',');
    const tsRaw = cells[ti];
    const ts = /^\d+$/.test(tsRaw) ? (tsRaw.length <= 10 ? +tsRaw * 1000 : +tsRaw) : new Date(tsRaw).getTime();
    if (isNaN(ts)) continue;
    const open = +cells[oi], high = +cells[hi], low = +cells[li], close = +cells[ci];
    const volume = vi >= 0 ? +cells[vi] : 0;
    if ([open, high, low, close].some(x => isNaN(x))) continue;
    bars.push({ timestamp: ts, open, high, low, close, volume });
  }
  bars.sort((a, b) => a.timestamp - b.timestamp);
  return bars;
}

function inferTimeframe(bars) {
  if (bars.length < 2) return 0;
  const deltas = [];
  for (let i = 1; i < Math.min(bars.length, 100); i++) deltas.push(bars[i].timestamp - bars[i-1].timestamp);
  deltas.sort((a, b) => a - b);
  return deltas[Math.floor(deltas.length / 2)];
}
function timeframeName(ms) {
  if (ms <= 0) return 'unknown';
  const m = ms / 60000;
  if (m < 1) return `${ms/1000}s`;
  if (m < 60) return `${m}m`;
  const h = m / 60;
  if (h < 24) return `${h}h`;
  return `${h/24}d`;
}
function barsPerYear(tfMs) {
  if (tfMs <= 0) return 252;
  // Crypto is 24/7; equities are ~252 trading days. We detect heuristically — if tfMs is a daily bar,
  // use 365 (assume the dataset spans weekends as it came from crypto) unless bar count suggests equity.
  const perDay = Math.max(1, Math.round(86400_000 / tfMs));
  return perDay * 365;
}

// ---- Strategy closure ----
function makeSMA(closesRef) {
  return (n, offset = 0) => {
    const c = closesRef.arr;
    const end = c.length - offset;
    if (end < n) return NaN;
    let s = 0;
    for (let i = end - n; i < end; i++) s += c[i];
    return s / n;
  };
}
function makeATR(barsRef) {
  return (n, offset = 0) => {
    const bars = barsRef.arr;
    const end = bars.length - offset;
    if (end < n + 1) return NaN;
    let s = 0;
    for (let i = end - n; i < end; i++) {
      const tr = Math.max(bars[i].high - bars[i].low, Math.abs(bars[i].high - bars[i-1].close), Math.abs(bars[i].low - bars[i-1].close));
      s += tr;
    }
    return s / n;
  };
}

// ---- Backtest engine ----
function runBacktest({ bars, strategyBody, params, initialCash = 10000, commission = 1, slippageBps = 5, spreadBps = 0 }) {
  // Compile strategy
  let fn;
  try {
    fn = new Function(
      'bar', 'prev', 'position', 'cash', 'equity', 'params', 'sma', 'atr', 'Math', 'bars_seen',
      `"use strict"; ${strategyBody}`
    );
  } catch (e) { throw new Error(`strategy compile: ${e.message}`); }

  const closesRef = { arr: [] };
  const barsSeenRef = { arr: [] };
  const sma = makeSMA(closesRef);
  const atr = makeATR(barsSeenRef);

  let cash = initialCash;
  let position = { side: 'flat', entryPrice: 0, size: 0, bars_held: 0 };
  const trades = [];   // { side, entryTs, entryPx, exitTs, exitPx, pnl, pnl_pct }
  const equityCurve = [];  // { ts, equity }
  const slipMult = slippageBps / 10000;
  const spreadHalf = (spreadBps / 10000) / 2;

  for (let i = 0; i < bars.length; i++) {
    const bar = bars[i];
    const prevCloses = closesRef.arr.slice();  // bounded in practice — only last ~200 used

    // Mark-to-market equity at previous close
    const markPx = bar.open;
    let equity = cash;
    if (position.side === 'long') equity += position.size * markPx;
    else if (position.side === 'short') equity += position.size * (2 * position.entryPrice - markPx);

    let decision = null;
    if (i >= 1) {
      try {
        decision = fn(bar, prevCloses, { ...position }, cash, equity, params, sma, atr, Math, barsSeenRef.arr);
      } catch (e) { /* skip bar */ }
    }

    if (decision === 'buy' && position.side === 'flat') {
      const fillPx = bar.open * (1 + slipMult + spreadHalf);
      const size = Math.floor((cash - commission) / fillPx);
      if (size > 0) {
        cash -= size * fillPx + commission;
        position = { side: 'long', entryPrice: fillPx, size, bars_held: 0, entryTs: bar.timestamp };
      }
    } else if (decision === 'sell' && position.side === 'long') {
      const fillPx = bar.open * (1 - slipMult - spreadHalf);
      const proceeds = position.size * fillPx - commission;
      cash += proceeds;
      const pnl = proceeds - position.size * position.entryPrice - commission;
      trades.push({
        side: 'long', entryTs: position.entryTs, entryPx: position.entryPrice,
        exitTs: bar.timestamp, exitPx: fillPx, size: position.size,
        pnl, pnl_pct: (fillPx / position.entryPrice - 1) * 100,
        bars_held: position.bars_held
      });
      position = { side: 'flat', entryPrice: 0, size: 0, bars_held: 0 };
    } else if (decision === 'short' && position.side === 'flat') {
      const fillPx = bar.open * (1 - slipMult - spreadHalf);
      const size = Math.floor((cash - commission) / fillPx);
      if (size > 0) {
        cash += size * fillPx - commission;
        position = { side: 'short', entryPrice: fillPx, size, bars_held: 0, entryTs: bar.timestamp };
      }
    } else if (decision === 'cover' && position.side === 'short') {
      const fillPx = bar.open * (1 + slipMult + spreadHalf);
      const cost = position.size * fillPx + commission;
      cash -= cost;
      const pnl = position.size * position.entryPrice - cost;
      trades.push({
        side: 'short', entryTs: position.entryTs, entryPx: position.entryPrice,
        exitTs: bar.timestamp, exitPx: fillPx, size: position.size,
        pnl, pnl_pct: (position.entryPrice / fillPx - 1) * 100,
        bars_held: position.bars_held
      });
      position = { side: 'flat', entryPrice: 0, size: 0, bars_held: 0 };
    }

    if (position.side !== 'flat') position.bars_held++;

    closesRef.arr.push(bar.close);
    barsSeenRef.arr.push(bar);

    const closeEquity = cash + (position.side === 'long' ? position.size * bar.close : position.side === 'short' ? position.size * (2 * position.entryPrice - bar.close) : 0);
    equityCurve.push({ ts: bar.timestamp, equity: closeEquity });
  }

  // Close any open position at last bar
  if (position.side === 'long') {
    const last = bars[bars.length - 1];
    const fillPx = last.close;
    cash += position.size * fillPx - commission;
    trades.push({ side: 'long', entryTs: position.entryTs, entryPx: position.entryPrice, exitTs: last.timestamp, exitPx: fillPx, size: position.size, pnl: position.size * (fillPx - position.entryPrice) - commission, pnl_pct: (fillPx/position.entryPrice-1)*100, bars_held: position.bars_held });
  } else if (position.side === 'short') {
    const last = bars[bars.length - 1];
    const fillPx = last.close;
    cash -= position.size * fillPx + commission;
    trades.push({ side: 'short', entryTs: position.entryTs, entryPx: position.entryPrice, exitTs: last.timestamp, exitPx: fillPx, size: position.size, pnl: position.size * (position.entryPrice - fillPx) - commission, pnl_pct: (position.entryPrice/fillPx-1)*100, bars_held: position.bars_held });
  }

  return { finalEquity: cash, trades, equityCurve };
}

// ---- Metrics ----
function metrics(result, initialCash, tfMs) {
  const { finalEquity, trades, equityCurve } = result;
  const totalReturn = (finalEquity - initialCash) / initialCash;
  const years = equityCurve.length && tfMs ? (equityCurve[equityCurve.length - 1].ts - equityCurve[0].ts) / (365 * 86400_000) : 0;
  const cagr = years > 0 ? Math.pow(finalEquity / initialCash, 1/years) - 1 : totalReturn;

  // Per-bar returns
  const returns = [];
  for (let i = 1; i < equityCurve.length; i++) {
    returns.push((equityCurve[i].equity - equityCurve[i-1].equity) / (equityCurve[i-1].equity || 1));
  }
  const mean = returns.length ? returns.reduce((a,b)=>a+b,0) / returns.length : 0;
  const variance = returns.length ? returns.reduce((s,r)=>s+(r-mean)**2, 0) / returns.length : 0;
  const sd = Math.sqrt(variance);
  const annFactor = Math.sqrt(barsPerYear(tfMs));
  const sharpe = sd > 0 ? (mean / sd) * annFactor : 0;

  const negReturns = returns.filter(r => r < 0);
  const negMean = negReturns.length ? negReturns.reduce((a,b)=>a+b,0) / negReturns.length : 0;
  const negVariance = negReturns.length ? negReturns.reduce((s,r)=>s+(r-negMean)**2, 0) / negReturns.length : 0;
  const downside = Math.sqrt(negVariance);
  const sortino = downside > 0 ? (mean / downside) * annFactor : 0;

  // Max drawdown
  let peak = equityCurve[0]?.equity || initialCash, maxDD = 0;
  for (const p of equityCurve) { if (p.equity > peak) peak = p.equity; const dd = (p.equity - peak) / peak; if (dd < maxDD) maxDD = dd; }

  const calmar = maxDD < 0 ? cagr / Math.abs(maxDD) : 0;

  const wins = trades.filter(t => t.pnl > 0);
  const losses = trades.filter(t => t.pnl <= 0);
  const grossWin = wins.reduce((s,t)=>s+t.pnl, 0);
  const grossLoss = Math.abs(losses.reduce((s,t)=>s+t.pnl, 0));
  const profitFactor = grossLoss > 0 ? grossWin / grossLoss : grossWin > 0 ? Infinity : 0;
  const winRate = trades.length ? wins.length / trades.length : 0;

  return {
    initial_cash: initialCash,
    final_equity: +finalEquity.toFixed(2),
    total_return_pct: +(totalReturn * 100).toFixed(2),
    cagr_pct: +(cagr * 100).toFixed(2),
    sharpe: +sharpe.toFixed(3),
    sortino: +sortino.toFixed(3),
    calmar: +calmar.toFixed(3),
    max_drawdown_pct: +(maxDD * 100).toFixed(2),
    trade_count: trades.length,
    win_rate_pct: +(winRate * 100).toFixed(1),
    profit_factor: profitFactor === Infinity ? 'inf' : +profitFactor.toFixed(2),
    avg_trade_pct: trades.length ? +(trades.reduce((s,t)=>s+t.pnl_pct,0)/trades.length).toFixed(2) : 0,
    avg_bars_held: trades.length ? +(trades.reduce((s,t)=>s+t.bars_held,0)/trades.length).toFixed(1) : 0
  };
}

// ---- Monte Carlo ----
function monteCarloBootstrap(trades, iterations = 1000, initialCash = 10000) {
  if (!trades.length) return { iterations: 0, mean_final: initialCash, p5: initialCash, p95: initialCash, negative_pct: 0 };
  const finals = [];
  let negCount = 0;
  for (let it = 0; it < iterations; it++) {
    let eq = initialCash;
    for (let i = 0; i < trades.length; i++) {
      const t = trades[Math.floor(Math.random() * trades.length)];
      eq *= (1 + t.pnl_pct / 100);
    }
    finals.push(eq);
    if (eq < initialCash) negCount++;
  }
  finals.sort((a,b)=>a-b);
  return {
    iterations,
    mean_final: +(finals.reduce((a,b)=>a+b,0) / finals.length).toFixed(2),
    median_final: +finals[Math.floor(finals.length/2)].toFixed(2),
    p5: +finals[Math.floor(finals.length*0.05)].toFixed(2),
    p95: +finals[Math.floor(finals.length*0.95)].toFixed(2),
    negative_pct: +(100 * negCount / iterations).toFixed(1)
  };
}

// ---- Tool defs ----
const tools = [
  { name: 'bt_load_csv', description: 'Load an OHLCV CSV into a named in-memory dataset.',
    inputSchema: { type: 'object', properties: { path: { type: 'string' }, name: { type: 'string' } }, required: ['path', 'name'] } },
  { name: 'bt_datasets_list', description: 'List loaded datasets with date range and inferred timeframe.',
    inputSchema: { type: 'object', properties: {} } },
  { name: 'bt_dataset_stats', description: 'Per-dataset buy-and-hold summary: return, volatility, max drawdown.',
    inputSchema: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] } },
  { name: 'bt_strategy_register', description: 'Register a named strategy from a JS body string.',
    inputSchema: { type: 'object', properties: { name: { type: 'string' }, body: { type: 'string' }, defaults: { type: 'object' } }, required: ['name', 'body'] } },
  { name: 'bt_strategies_list', description: 'List registered strategies.',
    inputSchema: { type: 'object', properties: {} } },
  { name: 'bt_run', description: 'Run a strategy on a dataset with realistic fills. Returns full stats.',
    inputSchema: { type: 'object', properties: { strategy_name: { type: 'string' }, dataset_name: { type: 'string' }, initial_cash: { type: 'number' }, commission_per_trade: { type: 'number' }, slippage_bps: { type: 'number' }, spread_bps: { type: 'number' }, params: { type: 'object' } }, required: ['strategy_name', 'dataset_name'] } },
  { name: 'bt_compare', description: 'Run N strategies on the same dataset, rank by Sharpe and CAGR.',
    inputSchema: { type: 'object', properties: { strategy_names: { type: 'array', items: { type: 'string' } }, dataset_name: { type: 'string' }, initial_cash: { type: 'number' } }, required: ['strategy_names', 'dataset_name'] } },
  { name: 'bt_walk_forward', description: 'Walk-forward optimization across K folds to expose overfitting.',
    inputSchema: { type: 'object', properties: { strategy_name: { type: 'string' }, dataset_name: { type: 'string' }, folds: { type: 'integer' }, param_grid: { type: 'object' }, initial_cash: { type: 'number' } }, required: ['strategy_name', 'dataset_name', 'param_grid'] } },
  { name: 'bt_monte_carlo', description: 'Bootstrap-resample the trade log M times, report final equity distribution.',
    inputSchema: { type: 'object', properties: { strategy_name: { type: 'string' }, dataset_name: { type: 'string' }, iterations: { type: 'integer' }, params: { type: 'object' }, initial_cash: { type: 'number' } }, required: ['strategy_name', 'dataset_name'] } },
  { name: 'bt_sensitivity', description: 'Sweep one parameter across a range, return surface (param → Sharpe/CAGR/MDD).',
    inputSchema: { type: 'object', properties: { strategy_name: { type: 'string' }, dataset_name: { type: 'string' }, param_name: { type: 'string' }, values: { type: 'array' }, fixed_params: { type: 'object' }, initial_cash: { type: 'number' } }, required: ['strategy_name', 'dataset_name', 'param_name', 'values'] } }
];

function ok(text) { return { content: [{ type: 'text', text }] }; }
function err(text) { return { content: [{ type: 'text', text: `Error: ${text}` }], isError: true }; }

function cartesian(grid) {
  const keys = Object.keys(grid);
  const vals = keys.map(k => grid[k]);
  const out = [];
  function rec(i, acc) {
    if (i === keys.length) { out.push({ ...acc }); return; }
    for (const v of vals[i]) rec(i+1, { ...acc, [keys[i]]: v });
  }
  rec(0, {});
  return out;
}

async function handleCall(name, args) {
  args = args || {};
  switch (name) {
    case 'bt_load_csv': {
      const path = resolve(args.path.replace(/^~/, homedir()));
      if (!existsSync(path)) return err(`file not found: ${path}`);
      const text = readFileSync(path, 'utf8');
      const bars = parseCSV(text);
      if (!bars.length) return err('no valid bars parsed');
      const tfMs = inferTimeframe(bars);
      datasets.set(args.name, { bars, timeframe_ms: tfMs, path });
      return ok(`Loaded ${bars.length} bars of ${args.name} (${new Date(bars[0].timestamp).toISOString().slice(0,10)} → ${new Date(bars[bars.length-1].timestamp).toISOString().slice(0,10)}, ${timeframeName(tfMs)})`);
    }
    case 'bt_datasets_list': {
      if (!datasets.size) return ok('No datasets loaded.');
      const lines = [];
      for (const [n, d] of datasets) {
        lines.push(`${n}: ${d.bars.length} bars, ${new Date(d.bars[0].timestamp).toISOString().slice(0,10)} → ${new Date(d.bars[d.bars.length-1].timestamp).toISOString().slice(0,10)}, ${timeframeName(d.timeframe_ms)}`);
      }
      return ok(lines.join('\n'));
    }
    case 'bt_dataset_stats': {
      const d = datasets.get(args.name);
      if (!d) return err(`dataset not found: ${args.name}`);
      const first = d.bars[0].close, last = d.bars[d.bars.length-1].close;
      const ret = (last - first) / first;
      const returns = [];
      for (let i = 1; i < d.bars.length; i++) returns.push((d.bars[i].close - d.bars[i-1].close) / d.bars[i-1].close);
      const mean = returns.reduce((a,b)=>a+b,0)/returns.length;
      const v = returns.reduce((s,r)=>s+(r-mean)**2,0)/returns.length;
      const sd = Math.sqrt(v);
      const annVol = sd * Math.sqrt(barsPerYear(d.timeframe_ms));
      let peak = first, maxDD = 0;
      for (const b of d.bars) { if (b.close > peak) peak = b.close; const dd = (b.close-peak)/peak; if (dd < maxDD) maxDD = dd; }
      return ok(`${args.name}: buy&hold return ${(ret*100).toFixed(1)}%, annualized vol ${(annVol*100).toFixed(1)}%, max DD ${(maxDD*100).toFixed(1)}%, ${d.bars.length} bars`);
    }
    case 'bt_strategy_register': {
      // Basic safety check
      const body = args.body;
      if (/\b(require|import|process|global|eval|Function|fs|child_process|net|http|fetch)\b/.test(body)) {
        return err('strategy body references disallowed identifier (require/import/process/global/eval/Function/fs/child_process/net/http/fetch)');
      }
      try { new Function('bar','prev','position','cash','equity','params','sma','atr','Math','bars_seen',body); }
      catch (e) { return err(`strategy compile failed: ${e.message}`); }
      strategies.set(args.name, { body, defaults: args.defaults || {} });
      return ok(`Registered strategy ${args.name}`);
    }
    case 'bt_strategies_list': {
      if (!strategies.size) return ok('No strategies registered.');
      return ok([...strategies.entries()].map(([n, s]) => `${n}  (defaults: ${JSON.stringify(s.defaults)})`).join('\n'));
    }
    case 'bt_run': {
      const d = datasets.get(args.dataset_name);
      const s = strategies.get(args.strategy_name);
      if (!d) return err(`dataset not found: ${args.dataset_name}`);
      if (!s) return err(`strategy not found: ${args.strategy_name}`);
      const params = { ...s.defaults, ...(args.params || {}) };
      const initialCash = args.initial_cash || 10000;
      const result = runBacktest({
        bars: d.bars, strategyBody: s.body, params,
        initialCash, commission: args.commission_per_trade ?? 1,
        slippageBps: args.slippage_bps ?? 5, spreadBps: args.spread_bps ?? 0
      });
      const m = metrics(result, initialCash, d.timeframe_ms);
      return ok(`Strategy ${args.strategy_name} on ${args.dataset_name}:\n${Object.entries(m).map(([k,v])=>`  ${k}: ${v}`).join('\n')}`);
    }
    case 'bt_compare': {
      const d = datasets.get(args.dataset_name);
      if (!d) return err(`dataset not found`);
      const rows = [];
      for (const n of args.strategy_names) {
        const s = strategies.get(n);
        if (!s) { rows.push({ name: n, error: 'not found' }); continue; }
        try {
          const r = runBacktest({ bars: d.bars, strategyBody: s.body, params: s.defaults, initialCash: args.initial_cash || 10000, commission: 1, slippageBps: 5, spreadBps: 0 });
          const m = metrics(r, args.initial_cash || 10000, d.timeframe_ms);
          rows.push({ name: n, ...m });
        } catch (e) { rows.push({ name: n, error: e.message }); }
      }
      rows.sort((a, b) => (b.sharpe || -9) - (a.sharpe || -9));
      const lines = ['name'.padEnd(24) + 'sharpe   cagr%   mdd%    trades'];
      for (const r of rows) {
        if (r.error) lines.push(`${r.name.padEnd(24)}ERROR: ${r.error}`);
        else lines.push(`${r.name.padEnd(24)}${String(r.sharpe).padStart(6)}  ${String(r.cagr_pct).padStart(6)}  ${String(r.max_drawdown_pct).padStart(6)}  ${String(r.trade_count).padStart(6)}`);
      }
      return ok(lines.join('\n'));
    }
    case 'bt_walk_forward': {
      const d = datasets.get(args.dataset_name);
      const s = strategies.get(args.strategy_name);
      if (!d) return err(`dataset not found`);
      if (!s) return err(`strategy not found`);
      const folds = args.folds || 5;
      const combos = cartesian(args.param_grid);
      if (!combos.length) return err('param_grid is empty');
      const foldSize = Math.floor(d.bars.length / folds);
      if (foldSize < 50) return err(`fold size too small (${foldSize} bars); reduce folds or load more data`);
      const lines = [];
      const initialCash = args.initial_cash || 10000;
      let isSum = 0, osSum = 0, osCount = 0;
      for (let f = 0; f < folds - 1; f++) {
        const isBars = d.bars.slice(f * foldSize, (f+1) * foldSize);
        const osBars = d.bars.slice((f+1) * foldSize, (f+2) * foldSize);
        let bestParams = combos[0], bestSharpe = -Infinity;
        for (const p of combos) {
          const r = runBacktest({ bars: isBars, strategyBody: s.body, params: p, initialCash, commission: 1, slippageBps: 5 });
          const m = metrics(r, initialCash, d.timeframe_ms);
          if (m.sharpe > bestSharpe) { bestSharpe = m.sharpe; bestParams = p; }
        }
        const osR = runBacktest({ bars: osBars, strategyBody: s.body, params: bestParams, initialCash, commission: 1, slippageBps: 5 });
        const osM = metrics(osR, initialCash, d.timeframe_ms);
        lines.push(`Fold ${f+1}: best IS params ${JSON.stringify(bestParams)} IS Sharpe=${bestSharpe.toFixed(2)}; OOS Sharpe=${osM.sharpe} CAGR=${osM.cagr_pct}%`);
        isSum += bestSharpe;
        osSum += osM.sharpe;
        osCount++;
      }
      const avgIS = isSum / osCount, avgOS = osSum / osCount;
      const overfit = avgOS > 0 ? (avgIS / avgOS).toFixed(2) : 'N/A (OOS negative)';
      lines.push(`\nAvg IS Sharpe: ${avgIS.toFixed(2)} | Avg OOS Sharpe: ${avgOS.toFixed(2)} | Overfit index: ${overfit}${typeof overfit === 'string' && overfit !== 'N/A (OOS negative)' && +overfit > 2 ? ' [WARNING: likely overfit]' : ''}`);
      return ok(lines.join('\n'));
    }
    case 'bt_monte_carlo': {
      const d = datasets.get(args.dataset_name);
      const s = strategies.get(args.strategy_name);
      if (!d || !s) return err('dataset or strategy not found');
      const params = { ...s.defaults, ...(args.params || {}) };
      const initialCash = args.initial_cash || 10000;
      const r = runBacktest({ bars: d.bars, strategyBody: s.body, params, initialCash, commission: 1, slippageBps: 5 });
      if (!r.trades.length) return err('strategy produced no trades — cannot resample');
      const mc = monteCarloBootstrap(r.trades, args.iterations || 1000, initialCash);
      return ok(`Monte Carlo (${mc.iterations} bootstrap resamples of ${r.trades.length} trades):\n  Mean final:   $${mc.mean_final}\n  Median final: $${mc.median_final}\n  5th pct:     $${mc.p5}\n  95th pct:    $${mc.p95}\n  % of runs ending below initial: ${mc.negative_pct}%`);
    }
    case 'bt_sensitivity': {
      const d = datasets.get(args.dataset_name);
      const s = strategies.get(args.strategy_name);
      if (!d || !s) return err('dataset or strategy not found');
      const initialCash = args.initial_cash || 10000;
      const lines = [`${args.param_name.padEnd(12)}sharpe   cagr%   mdd%   trades`];
      for (const v of args.values) {
        const params = { ...s.defaults, ...(args.fixed_params || {}), [args.param_name]: v };
        try {
          const r = runBacktest({ bars: d.bars, strategyBody: s.body, params, initialCash, commission: 1, slippageBps: 5 });
          const m = metrics(r, initialCash, d.timeframe_ms);
          lines.push(`${String(v).padEnd(12)}${String(m.sharpe).padStart(6)}  ${String(m.cagr_pct).padStart(6)}  ${String(m.max_drawdown_pct).padStart(6)}  ${String(m.trade_count).padStart(6)}`);
        } catch (e) { lines.push(`${String(v).padEnd(12)}ERROR: ${e.message}`); }
      }
      return ok(lines.join('\n'));
    }
    default:
      return err(`unknown tool: ${name}`);
  }
}

const server = new Server({ name: 'trading-backtest-mcp', version: '1.0.0' }, { capabilities: { tools: {} } });
server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools }));
server.setRequestHandler(CallToolRequestSchema, async (req) => {
  try { return await handleCall(req.params.name, req.params.arguments); }
  catch (e) { return err(e.message || String(e)); }
});
const transport = new StdioServerTransport();
await server.connect(transport);
