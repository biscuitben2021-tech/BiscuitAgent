# trading-backtest-mcp

Rigorous historical backtesting for trading strategies defined as JavaScript expressions over OHLCV candles. Realistic fills (slippage, commission, bid-ask spread), full stats (Sharpe, Sortino, Calmar, max drawdown, win rate, profit factor, CAGR), walk-forward optimization, Monte Carlo stress tests, and a multi-strategy comparison mode. No cloud service, no data leaves the machine, no "sign up and we'll charge you $99/mo for the pro tier".

## Why this is worth $1000

A typical retail quant pays:
- **QuantConnect** — $240/yr for cloud + paper trading data
- **Amibroker** — $339 one-time + $339/yr for real-time data
- **TradingView Premium** — $59.95/mo (no programmatic backtesting below Premium)
- **A bad strategy** — infinite. Most retail traders lose money because they did not measure their edge before deploying capital. One avoided bad trade at $1000 notional pays for this tool.

This is the set of primitives those services gate behind their paywall — delivered to you as MCP tools so an agent can design → test → critique → refine a strategy in one conversation. The backtester assumes realistic execution (slippage at a configurable bps + fixed commission + spread), not the look-ahead-free fantasy most beginner tutorials use.

## Install

```bash
cd "MCP tool/trading-backtest-mcp"
npm install
```

## Tools (10)

### Data

- `bt_load_csv` — load an OHLCV CSV. Expected columns: `timestamp,open,high,low,close,volume` (case-insensitive, in any order). Stores in a named dataset.
- `bt_datasets_list` — list loaded datasets with date range, row count, timeframe (inferred from the median delta between bars).
- `bt_dataset_stats` — per-dataset summary: first/last bar, total return, annualized volatility, max drawdown of buy-and-hold, # of bars.

### Strategy definition

Strategies are defined as a pure JavaScript body that runs per-bar. It receives context vars and returns an order-intent string. See the example section.

- `bt_strategy_register` — register a named strategy from a JS body string + optional parameter defaults
- `bt_strategies_list` — list registered strategies

### Backtest

- `bt_run` — run a strategy on a dataset with realistic fills. Returns full stats + trade log.
  - Args: `strategy_name`, `dataset_name`, `initial_cash`, `commission_per_trade`, `slippage_bps`, `spread_bps`, `params` (overrides)
- `bt_compare` — run N strategies on the same dataset, rank by Sharpe and by CAGR
- `bt_walk_forward` — walk-forward optimization: split dataset into K folds, optimize params on in-sample, report out-of-sample performance. Exposes overfitting.
- `bt_monte_carlo` — bootstrap-resample the trade log M times, report distribution of final equity + max DD + % of runs that ended negative
- `bt_sensitivity` — sweep one parameter across a range, return the surface (param value → Sharpe / CAGR / maxDD) so the agent can see if the strategy is at a fragile local optimum

## Safety

- **Sandboxed strategy execution**: strategy bodies run in `new Function()` with a curated vars closure. No `require`, no `import`, no `fetch`, no filesystem. The function is called in a try/catch per bar — one throw per bar just skips that bar and logs.
- **Look-ahead prevention**: the closure for bar `i` exposes only the `close` of `i-1`, not `i`. You cannot accidentally peek at the future.
- **Realistic fills** are the DEFAULT, not opt-in. A strategy cannot claim Sharpe 4 by buying at the low-of-bar.
- **State directory**: `~/.trading-backtest-mcp/` at 0700, datasets cached as JSONL at 0600.

## Strategy API (example)

```javascript
// Registered as strategy "sma-crossover"
// Vars available each bar (bar i, i >= warmup):
//   bar: { timestamp, open, high, low, close, volume }       // current bar, OPEN known, CLOSE not
//   prev: [ last N closes ]                                   // CLOSE values up to bar i-1
//   position: { side: 'long' | 'flat' | 'short', entryPrice, size, bars_held }
//   cash: current cash balance
//   equity: current total equity (cash + MTM of position)
//   params: { fast: 10, slow: 30, ... }                       // user-supplied
//   sma: (n) => arithmetic mean of last n CLOSES (prev[0..n-1])
//   atr: (n) => average true range over last n CLOSED bars
//
// Must return one of:
//   'buy'      — go long at this bar's open * (1 + slippage)
//   'sell'     — close long at this bar's open * (1 - slippage)
//   'short'
//   'cover'
//   null       — no action
//
// Example: SMA crossover
const fast = sma(params.fast);
const slow = sma(params.slow);
const prevFast = sma(params.fast, 1);  // "1 bar ago"
const prevSlow = sma(params.slow, 1);
if (position.side === 'flat' && prevFast < prevSlow && fast > slow) return 'buy';
if (position.side === 'long'  && prevFast > prevSlow && fast < slow) return 'sell';
return null;
```

## Example session

```
> bt_load_csv path="~/Downloads/BTC-USD-daily.csv" name="btc"
Loaded 1825 bars of btc (2021-01-01 → 2026-01-01, daily)

> bt_strategy_register name="sma-crossover" body="<the JS above>" defaults='{"fast":10,"slow":30}'
Registered strategy sma-crossover

> bt_run strategy_name="sma-crossover" dataset_name="btc" initial_cash=10000 slippage_bps=5 commission_per_trade=1
Final equity: $14,820 (+48.2%)
CAGR: 8.17%
Sharpe: 0.64
Sortino: 0.92
Calmar: 0.31
Max drawdown: -26.4%
Win rate: 41% (17W / 24L)
Profit factor: 1.43
Trades: 41
Avg trade: +2.1%

> bt_walk_forward strategy_name="sma-crossover" dataset_name="btc" folds=5 param_grid='{"fast":[5,10,20],"slow":[20,50,100]}'
Fold 1: in-sample best = fast=10 slow=50 (Sharpe 0.88); out-of-sample Sharpe = 0.21
Fold 2: in-sample best = fast=5 slow=50  (Sharpe 1.12); out-of-sample Sharpe = -0.43
...
Overfit index: IS Sharpe / OOS Sharpe = 3.8x  [WARNING: likely overfit]
```

## License

MIT
