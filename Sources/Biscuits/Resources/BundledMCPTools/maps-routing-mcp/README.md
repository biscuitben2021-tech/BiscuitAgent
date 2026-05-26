# maps-routing-mcp

Production maps + routing MCP server. No API key required. Backed by **OpenStreetMap Nominatim** (geocoding/reverse-geocoding, ODbL), **OSRM demo cluster** (routing/distance matrix/isochrones, OSRM project), and **Open-Elevation** (terrain altitude, public-domain SRTM).

## Why it exists

Google Maps Platform charges $5 per 1,000 geocodes, $5 per 1,000 directions calls, and $10 per 1,000 distance-matrix elements after the free tier. Mapbox is similar. A single agent doing 10k routing calls a day burns ~$1,500/month before discounts. OpenStreetMap-backed services use the same data quality (OSM is what every paid provider quietly uses underneath) and are free for reasonable volumes — and self-hostable for unlimited volume.

## $1000 rationale

- **Field-service routing / multi-stop optimization**: a plumber, electrician, or HVAC tech with 8 jobs scheduled today saves 30-90 minutes/day with TSP-optimized routing. At $150/hr billable, one week pays for the tool 10x over.
- **Real-estate agents / commute analysis**: "what neighborhoods within a 35-min drive of this office have houses under $700k?" — isochrone + listing intersect. One closed deal pays for everything.
- **Logistics / delivery dispatch**: distance matrix lets you assign 50 deliveries to 5 drivers with min-total-distance balancing. Even a tiny van fleet recoups $1000 in fuel savings inside a month.
- **Sales territory planning**: cluster customers by drive-time, not straight-line distance. The difference between a 30-customer route and a 28-customer route is a real day of revenue.
- **Disaster / event response**: "show me every gas station / hospital / shelter within 5 miles of this evacuation point and rank by drive time." Off-the-shelf paid APIs charge a per-call fee on every request inside a war room. Self-hostable here.

## Tools exposed (8)

| Tool | Purpose |
|------|---------|
| `maps_geocode` | Resolve a free-form address ("1600 Amphitheatre Pkwy") to lat/lon, country, postal code, structured address |
| `maps_reverse_geocode` | Resolve lat/lon to nearest address + neighborhood + administrative hierarchy |
| `maps_route` | Driving/walking/cycling route between 2+ waypoints — geometry, distance, duration, turn-by-turn steps |
| `maps_distance_matrix` | All-pairs distance/duration matrix for N origins × M destinations (used for delivery dispatch) |
| `maps_nearby_search` | Find OSM POIs (restaurants, gas stations, ATMs, hospitals, etc.) within a radius |
| `maps_isochrone` | Drive-time / walk-time reachability polygon — "everywhere I can get to in 20 minutes" |
| `maps_elevation` | Terrain elevation in meters at a point or along a polyline (hiking grade, drainage planning) |
| `maps_static_url` | Build a no-key static-map URL for embedding in reports (OSM tile server) |

## Install

```bash
cd "MCP tool/maps-routing-mcp"
npm install
```

Add to `~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "maps-routing": {
      "command": "node",
      "args": ["/absolute/path/to/MCP tool/maps-routing-mcp/src/index.js"]
    }
  }
}
```

## Example agent prompts

- "Optimal route for these 8 service stops in San Diego, starting from my shop at 32.7,-117.1, return to shop. Driving."
- "Within a 25-minute drive of 40.7128,-74.0060 in evening rush, what zip codes are reachable?" (isochrone + reverse-geocode chain)
- "Cheapest gas stations within 3 miles of I-5 exit 87B." (nearby search + reverse geocode)
- "Hiking elevation profile from 47.5,-121.7 to 47.6,-121.6 sampled every 100m."
- "Drive-time matrix between these 6 warehouses and these 30 store locations — pick the closest warehouse to each store."

## Data sources & rate limits

- **OSM Nominatim** — `https://nominatim.openstreetmap.org` — geocoding/reverse-geocoding. ODbL. **Strict 1 req/sec** for shared instance — server enforces this internally with a token bucket. Self-host Nominatim for unlimited.
- **OSRM** — `https://router.project-osrm.org` — routing/matrix. **Demo cluster — best-effort, no SLA**. Self-host OSRM (Docker, ~30 min) for production. Server URLs are configurable via env (`OSRM_BASE_URL`, `NOMINATIM_BASE_URL`).
- **Open-Elevation** — `https://api.open-elevation.com` — terrain elevation. Public domain SRTM data. Best-effort.

## Configuration

Set in environment (or `claude_desktop_config.json` `env` block):

- `MAPS_USER_AGENT` — required by Nominatim policy. Defaults to `maps-routing-mcp/1.0 (+self-hosted)`. **Override with your contact info if you exceed 100 req/day.**
- `NOMINATIM_BASE_URL` — point at self-hosted Nominatim
- `OSRM_BASE_URL` — point at self-hosted OSRM
- `ELEVATION_BASE_URL` — point at self-hosted Open-Elevation
- `MAPS_GEOCODE_RPS` — token-bucket rate limit for Nominatim (default 1.0)

## Safety

- Per-host token-bucket rate limiter on Nominatim (prevents getting the shared instance IP banned).
- All HTTP requests have a 25s timeout and follow at most 3 redirects.
- Coordinates are clamped to valid lat/lon ranges before any outbound call.
- Distance-matrix calls cap at 100×100 to prevent runaway request size.
- Isochrone polygon vertex count is capped at 200 to keep payloads bounded.

## License

MIT
