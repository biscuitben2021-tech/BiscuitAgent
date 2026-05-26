# financial-analyst-mcp

Production market-data + portfolio analytics MCP server. Zero-API-key design — uses Yahoo Finance public endpoints.

## Tools
- `fin_search` — resolve company name / ticker / ISIN to one or more exchange-qualified symbols
- `fin_quote` — live quote: price, market cap, 52-week range, volume, PE, dividend yield, beta, analyst target
- `fin_history` — OHLCV history at any range/interval (1m → 10y)
- `fin_indicators` — SMA20/50/200, EMA12/26, RSI14, MACD(12,26,9), Bollinger(20,2) — per-bar series
- `fin_risk_metrics` — annualised return, volatility, Sharpe, max drawdown window, skew, kurtosis, best/worst day
- `fin_correlation_matrix` — pairwise correlation across N symbols on daily log-returns
- `fin_portfolio_analyze` — weighted-basket analytics: portfolio return, vol, Sharpe, max DD, per-holding risk contribution

## Run
```bash
npm install
node src/index.js
```

## Why it matters
One integration turns an LLM agent into a junior quant analyst. Every metric that Bloomberg Terminal surfaces for $2,000/month at the individual-security or small-basket level can be computed live from public data. Deterministic math, no API keys, no rate limits inside the process. Suited for personal portfolio reviews, backtest sketches, risk-dashboard agents, and any "analyze this ticker" workflow.

## Notes
Uses Yahoo Finance public chart and quoteSummary endpoints. Not for production HFT — for research, analysis, and reporting. All computation is in-process; no data leaves the host except the direct Yahoo fetch.
