# weather-forecast-mcp

Production weather MCP server. No API key required. Backed by **Open-Meteo** (forecast, historical, air quality, marine — CC-BY 4.0, free for commercial use) and **US National Weather Service** (severe alerts, free, no-auth).

## Why it exists

Weather data is infrastructure. OpenWeatherMap, AccuWeather, Tomorrow.io, Weather.com API all charge $50-500/month for production use. Open-Meteo is Apache-licensed, rate-limit-generous (10k req/day free), and uses ECMWF + NOAA + DWD under the hood — the same models paid APIs resell.

## $1000 rationale

- **Event planning / weddings / film shoots**: one rained-out reshoot or outdoor wedding reschedule is $5k-$50k. A 10-day forecast with precipitation probability + hourly windows is the difference between tarps-ready and cancelled.
- **Agriculture / landscaping / construction**: frost-window detection, GDD (growing degree days), evapotranspiration estimates, wind-gust windows for crane lifts. One avoided crop loss or safety shutdown clears $1000 by orders of magnitude.
- **Travel / logistics / trip planning**: optimal flight day selection using historical delay correlation with weather at hub airports; best-weather-week selector for a destination given a flexible 3-month window. One avoided $400 rebooking fee + one great trip, paid for.
- **Insurance / claims prep**: "prove it rained on my roof on X date" — historical hourly rainfall for any coordinate back to 1940. Documentation that would cost $250/hr from a forensic meteorologist.
- **Solar / energy / HVAC sizing**: solar radiation historical tables drive kW-panel sizing. One oversized vs undersized install is $5k-$20k.

## Tools exposed (11)

| Tool | Purpose |
|------|---------|
| `weather_geocode` | Resolve "Paris" / "Paris, TX" / zip code to lat/lon + timezone |
| `weather_forecast` | 1-16 day forecast with hourly or daily aggregation |
| `weather_current` | Current conditions snapshot (observations, not forecast) |
| `weather_historical` | Historical hourly/daily data back to 1940 for any coordinate |
| `weather_air_quality` | PM2.5, PM10, O3, NO2, SO2, CO, pollen, UV index |
| `weather_marine` | Wave height, swell direction, wave period, sea temp |
| `weather_alerts_us` | Active NWS severe-weather alerts for a US location |
| `weather_frost_window` | First/last frost date probabilities for a coordinate |
| `weather_gdd` | Growing degree days between two dates (crop/pest models) |
| `weather_best_day` | Score each day of a forecast window against user criteria |
| `weather_climate_normals` | 30-year climate normals (monthly averages) for a location |

## Install

```bash
cd "MCP tool/weather-forecast-mcp"
npm install
```

Add to `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "weather-forecast": {
      "command": "node",
      "args": ["/absolute/path/to/MCP tool/weather-forecast-mcp/src/index.js"]
    }
  }
}
```

## Example agent prompts

- "Best weekend in the next 6 weeks to fly to Barcelona — low rain, low wind, warm but not >32C."
- "Was there measurable rain at 40.7128,-74.0060 between 2-4am on 2024-08-17?" (insurance claim backup)
- "Frost window for Ithaca NY — when's the safest plant-out date for tomato seedlings at 95% confidence?"
- "Cumulative GDD (base 50F) at my farm from April 1 through today vs the 10-year average."
- "Next NWS severe alert within 50 miles of 38.9,-77.0."

## Data sources

- **Open-Meteo** — `https://api.open-meteo.com` — forecast, historical, air quality, marine. Apache 2.0. No key. 10k req/day soft limit; `-commercial` subdomain for paid SLA.
- **Open-Meteo Geocoding** — `https://geocoding-api.open-meteo.com` — free geocoding.
- **NWS API** — `https://api.weather.gov` — US severe alerts. Public domain. Requires a `User-Agent` header identifying the caller (handled internally).

## Safety

- All HTTP requests have a 20s timeout and follow at most 3 redirects.
- Coordinates are clamped to valid ranges before any outbound request.
- All responses from external APIs are validated against expected schema before being returned to the agent.
- Dates are parsed in ISO-8601 and echoed back in the requested timezone (default: location's local TZ).

## License

MIT
