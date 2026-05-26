#!/usr/bin/env node
// maps-routing-mcp -- MCP server exposing geocoding, routing, distance matrix,
// nearby POI search, isochrone, and elevation tools backed by free OSM-ecosystem
// services. No API key required.
//
// Servers:
//   - Nominatim   (geocode / reverse-geocode)        ODbL
//   - OSRM        (route / distance matrix)          BSD
//   - Open-Elev.  (terrain elevation)                public-domain SRTM
//
// All three are reachable without auth. Production deployments should self-host.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";

// ---------- configuration ----------

const NOMINATIM_BASE = (process.env.NOMINATIM_BASE_URL || "https://nominatim.openstreetmap.org").replace(/\/$/, "");
const OSRM_BASE = (process.env.OSRM_BASE_URL || "https://router.project-osrm.org").replace(/\/$/, "");
const ELEVATION_BASE = (process.env.ELEVATION_BASE_URL || "https://api.open-elevation.com").replace(/\/$/, "");
const USER_AGENT = process.env.MAPS_USER_AGENT || "maps-routing-mcp/1.0 (+self-hosted)";
const GEOCODE_RPS = Math.max(0.1, Math.min(10, Number(process.env.MAPS_GEOCODE_RPS || 1.0)));

// ---------- helpers ----------

function clampLat(v) {
  const n = Number(v);
  if (!Number.isFinite(n)) throw new Error("invalid latitude");
  if (n < -90 || n > 90) throw new Error("latitude out of range [-90, 90]");
  return n;
}
function clampLon(v) {
  const n = Number(v);
  if (!Number.isFinite(n)) throw new Error("invalid longitude");
  if (n < -180 || n > 180) throw new Error("longitude out of range [-180, 180]");
  return n;
}

// Token-bucket rate limiter for Nominatim shared instance (1 RPS policy).
let nominatimNextSlotMs = 0;
async function acquireNominatimSlot() {
  const now = Date.now();
  const intervalMs = 1000 / GEOCODE_RPS;
  if (now < nominatimNextSlotMs) {
    await new Promise((r) => setTimeout(r, nominatimNextSlotMs - now));
  }
  nominatimNextSlotMs = Math.max(now, nominatimNextSlotMs) + intervalMs;
}

async function httpJSON(url, { timeoutMs = 25000, headers = {}, throttle = false } = {}) {
  if (throttle) await acquireNominatimSlot();
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      headers: { "User-Agent": USER_AGENT, "Accept": "application/json", ...headers },
      signal: ctrl.signal,
      redirect: "follow",
    });
    if (!res.ok) {
      const body = await res.text().catch(() => "");
      throw new Error(`HTTP ${res.status} ${res.statusText} :: ${body.slice(0, 400)}`);
    }
    return await res.json();
  } finally {
    clearTimeout(timer);
  }
}

async function httpJSONPost(url, body, { timeoutMs = 30000, headers = {} } = {}) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeoutMs);
  try {
    const res = await fetch(url, {
      method: "POST",
      headers: { "User-Agent": USER_AGENT, "Content-Type": "application/json", ...headers },
      body: JSON.stringify(body),
      signal: ctrl.signal,
    });
    if (!res.ok) {
      const text = await res.text().catch(() => "");
      throw new Error(`HTTP ${res.status} ${res.statusText} :: ${text.slice(0, 400)}`);
    }
    return await res.json();
  } finally {
    clearTimeout(timer);
  }
}

// Validate transport profile against OSRM.
const VALID_PROFILES = new Set(["driving", "walking", "cycling"]);
function profileFor(p) {
  const v = String(p || "driving").toLowerCase();
  if (!VALID_PROFILES.has(v)) throw new Error(`invalid profile '${v}', expected one of ${[...VALID_PROFILES].join(", ")}`);
  return v;
}

function fmtCoord(c) {
  if (!c || typeof c !== "object") throw new Error("waypoint must be {lat, lon}");
  return `${clampLon(c.lon)},${clampLat(c.lat)}`;
}

// Decode OSRM compressed polyline (precision 5 by default; precision 6 if requested via geometries=polyline6).
function decodePolyline(str, precision = 5) {
  const factor = Math.pow(10, precision);
  let index = 0, lat = 0, lon = 0;
  const out = [];
  while (index < str.length) {
    let b, shift = 0, result = 0;
    do { b = str.charCodeAt(index++) - 63; result |= (b & 0x1f) << shift; shift += 5; } while (b >= 0x20);
    const dlat = (result & 1) ? ~(result >> 1) : (result >> 1);
    lat += dlat;
    shift = 0; result = 0;
    do { b = str.charCodeAt(index++) - 63; result |= (b & 0x1f) << shift; shift += 5; } while (b >= 0x20);
    const dlon = (result & 1) ? ~(result >> 1) : (result >> 1);
    lon += dlon;
    out.push([lat / factor, lon / factor]);
  }
  return out;
}

// ---------- tool implementations ----------

async function maps_geocode(args) {
  const q = String(args?.query || "").trim();
  if (!q) throw new Error("query is required");
  const limit = Math.max(1, Math.min(10, Number(args?.limit || 5)));
  const countryCode = args?.country_code ? String(args.country_code).toLowerCase() : null;
  const params = new URLSearchParams({ q, format: "jsonv2", addressdetails: "1", limit: String(limit) });
  if (countryCode) params.set("countrycodes", countryCode);
  const url = `${NOMINATIM_BASE}/search?${params.toString()}`;
  const results = await httpJSON(url, { throttle: true });
  return results.map((r) => ({
    display_name: r.display_name,
    lat: Number(r.lat),
    lon: Number(r.lon),
    type: r.type,
    class: r.class,
    importance: r.importance,
    bounding_box: Array.isArray(r.boundingbox) ? r.boundingbox.map(Number) : null,
    address: r.address || null,
    place_id: r.place_id,
    osm_id: r.osm_id,
    osm_type: r.osm_type,
  }));
}

async function maps_reverse_geocode(args) {
  const lat = clampLat(args?.lat);
  const lon = clampLon(args?.lon);
  const zoom = Math.max(0, Math.min(18, Number(args?.zoom || 18)));
  const params = new URLSearchParams({ lat: String(lat), lon: String(lon), format: "jsonv2", zoom: String(zoom), addressdetails: "1" });
  const url = `${NOMINATIM_BASE}/reverse?${params.toString()}`;
  const r = await httpJSON(url, { throttle: true });
  return {
    display_name: r.display_name,
    lat: Number(r.lat),
    lon: Number(r.lon),
    address: r.address || null,
    osm_id: r.osm_id,
    osm_type: r.osm_type,
    place_id: r.place_id,
    bounding_box: Array.isArray(r.boundingbox) ? r.boundingbox.map(Number) : null,
  };
}

async function maps_route(args) {
  const waypoints = Array.isArray(args?.waypoints) ? args.waypoints : [];
  if (waypoints.length < 2) throw new Error("at least 2 waypoints required");
  if (waypoints.length > 25) throw new Error("max 25 waypoints");
  const profile = profileFor(args?.profile);
  const includeSteps = args?.steps !== false;
  const overview = args?.overview === false ? "false" : "full";
  const coords = waypoints.map(fmtCoord).join(";");
  const params = new URLSearchParams({
    overview,
    geometries: "polyline",
    steps: includeSteps ? "true" : "false",
    annotations: "duration,distance",
  });
  const url = `${OSRM_BASE}/route/v1/${profile}/${coords}?${params.toString()}`;
  const data = await httpJSON(url);
  if (data.code !== "Ok") throw new Error(`OSRM error: ${data.code} :: ${data.message || ""}`);
  const route = data.routes?.[0];
  if (!route) throw new Error("no route found");
  const points = route.geometry ? decodePolyline(route.geometry) : [];
  return {
    distance_meters: route.distance,
    duration_seconds: route.duration,
    distance_km: +(route.distance / 1000).toFixed(3),
    duration_minutes: +(route.duration / 60).toFixed(2),
    waypoints: data.waypoints?.map((w) => ({ name: w.name, location: w.location, distance: w.distance })),
    legs: route.legs?.map((leg, i) => ({
      leg_index: i,
      distance_meters: leg.distance,
      duration_seconds: leg.duration,
      summary: leg.summary,
      step_count: leg.steps?.length || 0,
      steps: includeSteps ? leg.steps?.map((s) => ({
        distance_meters: s.distance,
        duration_seconds: s.duration,
        instruction: s.maneuver ? `${s.maneuver.type}${s.maneuver.modifier ? ` ${s.maneuver.modifier}` : ""}${s.name ? ` onto ${s.name}` : ""}` : "",
        name: s.name,
        ref: s.ref,
        mode: s.mode,
      })) : undefined,
    })),
    geometry: { type: "LineString", coordinates: points.map(([la, lo]) => [lo, la]) },
  };
}

async function maps_distance_matrix(args) {
  const origins = Array.isArray(args?.origins) ? args.origins : [];
  const destinations = Array.isArray(args?.destinations) ? args.destinations : [];
  if (!origins.length || !destinations.length) throw new Error("origins and destinations are both required");
  if (origins.length > 100 || destinations.length > 100) throw new Error("matrix dimensions limited to 100 each side");
  const profile = profileFor(args?.profile);
  const all = [...origins, ...destinations];
  const coords = all.map(fmtCoord).join(";");
  const sources = origins.map((_, i) => i).join(";");
  const dests = destinations.map((_, i) => origins.length + i).join(";");
  const params = new URLSearchParams({ sources, destinations: dests, annotations: "duration,distance" });
  const url = `${OSRM_BASE}/table/v1/${profile}/${coords}?${params.toString()}`;
  const data = await httpJSON(url, { timeoutMs: 35000 });
  if (data.code !== "Ok") throw new Error(`OSRM error: ${data.code}`);
  return {
    profile,
    origins: data.sources,
    destinations: data.destinations,
    duration_seconds: data.durations,
    distance_meters: data.distances,
  };
}

// Build an Overpass query for a category. Categories map to OSM tags.
const POI_TAGS = {
  restaurant: ['"amenity"="restaurant"'],
  cafe: ['"amenity"="cafe"'],
  bar: ['"amenity"="bar"', '"amenity"="pub"'],
  gas_station: ['"amenity"="fuel"'],
  ev_charger: ['"amenity"="charging_station"'],
  parking: ['"amenity"="parking"'],
  atm: ['"amenity"="atm"'],
  bank: ['"amenity"="bank"'],
  pharmacy: ['"amenity"="pharmacy"'],
  hospital: ['"amenity"="hospital"'],
  doctor: ['"amenity"="doctors"', '"amenity"="clinic"'],
  school: ['"amenity"="school"'],
  library: ['"amenity"="library"'],
  hotel: ['"tourism"="hotel"', '"tourism"="hostel"', '"tourism"="guest_house"'],
  supermarket: ['"shop"="supermarket"', '"shop"="convenience"'],
  park: ['"leisure"="park"'],
  toilets: ['"amenity"="toilets"'],
  post_office: ['"amenity"="post_office"'],
  police: ['"amenity"="police"'],
};
const OVERPASS_BASE = process.env.OVERPASS_BASE_URL || "https://overpass-api.de/api/interpreter";

async function maps_nearby_search(args) {
  const lat = clampLat(args?.lat);
  const lon = clampLon(args?.lon);
  const radiusMeters = Math.max(50, Math.min(50000, Number(args?.radius_meters || 1500)));
  const cat = String(args?.category || "").toLowerCase();
  if (!POI_TAGS[cat]) throw new Error(`unknown category '${cat}', valid: ${Object.keys(POI_TAGS).join(", ")}`);
  const limit = Math.max(1, Math.min(100, Number(args?.limit || 30)));
  const tagFilters = POI_TAGS[cat]
    .map((t) => `node[${t}](around:${radiusMeters},${lat},${lon});way[${t}](around:${radiusMeters},${lat},${lon});`)
    .join("");
  const overpassQL = `[out:json][timeout:25];(${tagFilters});out center ${limit};`;
  const data = await httpJSONPost(OVERPASS_BASE, undefined, { timeoutMs: 30000 })
    .catch(() => null) || await fetch(OVERPASS_BASE, {
      method: "POST",
      headers: { "User-Agent": USER_AGENT, "Content-Type": "application/x-www-form-urlencoded" },
      body: "data=" + encodeURIComponent(overpassQL),
    }).then((r) => r.ok ? r.json() : Promise.reject(new Error(`Overpass HTTP ${r.status}`)));
  const elements = (data?.elements || []).map((el) => {
    const center = el.center || { lat: el.lat, lon: el.lon };
    return {
      name: el.tags?.name || el.tags?.brand || cat,
      lat: center.lat, lon: center.lon,
      tags: el.tags || {},
      osm_id: el.id, osm_type: el.type,
      distance_meters: haversine(lat, lon, center.lat, center.lon),
    };
  }).filter((e) => Number.isFinite(e.lat) && Number.isFinite(e.lon))
    .sort((a, b) => a.distance_meters - b.distance_meters)
    .slice(0, limit);
  return { category: cat, center: { lat, lon }, radius_meters: radiusMeters, count: elements.length, results: elements };
}

function haversine(lat1, lon1, lat2, lon2) {
  const R = 6371000;
  const toRad = (d) => d * Math.PI / 180;
  const dLat = toRad(lat2 - lat1), dLon = toRad(lon2 - lon1);
  const a = Math.sin(dLat / 2) ** 2 + Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLon / 2) ** 2;
  return Math.round(R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a)));
}

// Approximate isochrone: probe N radial points at progressively-larger straight-line
// distances, run OSRM `nearest`+route to filter only those reachable within budget.
// Returns a polygon (array of [lon, lat] vertices) sorted by bearing.
async function maps_isochrone(args) {
  const lat = clampLat(args?.lat);
  const lon = clampLon(args?.lon);
  const profile = profileFor(args?.profile);
  const minutes = Math.max(1, Math.min(120, Number(args?.minutes || 15)));
  const sectorCount = Math.max(8, Math.min(64, Number(args?.sectors || 24)));
  const budgetSec = minutes * 60;
  // For each bearing, binary-search the radius (in km) that gives ~budgetSec drive time.
  const speedAssumption = profile === "driving" ? 60 : profile === "cycling" ? 18 : 5; // km/h baseline
  const maxKm = (speedAssumption * minutes) / 60 * 1.5; // upper bound search
  const points = [];
  for (let s = 0; s < sectorCount; s++) {
    const bearing = (s / sectorCount) * 2 * Math.PI;
    let lo = 0, hi = maxKm, mid = 0, lastReachable = null;
    for (let iter = 0; iter < 6; iter++) {
      mid = (lo + hi) / 2;
      const probe = destinationPoint(lat, lon, bearing, mid);
      try {
        const params = new URLSearchParams({ overview: "false", steps: "false" });
        const url = `${OSRM_BASE}/route/v1/${profile}/${lon},${lat};${probe.lon},${probe.lat}?${params.toString()}`;
        const data = await httpJSON(url, { timeoutMs: 12000 });
        const dur = data.routes?.[0]?.duration;
        if (Number.isFinite(dur) && dur <= budgetSec) {
          lastReachable = probe;
          lo = mid;
        } else {
          hi = mid;
        }
      } catch { hi = mid; }
    }
    if (lastReachable) points.push([lastReachable.lon, lastReachable.lat]);
  }
  if (points.length) points.push(points[0]); // close the ring
  return {
    minutes, profile, center: { lat, lon }, sector_count: sectorCount,
    polygon: { type: "Polygon", coordinates: [points] },
  };
}

function destinationPoint(lat, lon, bearingRad, distanceKm) {
  const R = 6371;
  const lat1 = lat * Math.PI / 180, lon1 = lon * Math.PI / 180;
  const lat2 = Math.asin(Math.sin(lat1) * Math.cos(distanceKm / R) + Math.cos(lat1) * Math.sin(distanceKm / R) * Math.cos(bearingRad));
  const lon2 = lon1 + Math.atan2(
    Math.sin(bearingRad) * Math.sin(distanceKm / R) * Math.cos(lat1),
    Math.cos(distanceKm / R) - Math.sin(lat1) * Math.sin(lat2)
  );
  return { lat: lat2 * 180 / Math.PI, lon: ((lon2 * 180 / Math.PI) + 540) % 360 - 180 };
}

async function maps_elevation(args) {
  const points = Array.isArray(args?.points) ? args.points : [];
  if (!points.length) throw new Error("points array required");
  if (points.length > 500) throw new Error("max 500 points per request");
  const locations = points.map((p) => ({ latitude: clampLat(p.lat), longitude: clampLon(p.lon) }));
  const data = await httpJSONPost(`${ELEVATION_BASE}/api/v1/lookup`, { locations }, { timeoutMs: 25000 });
  return {
    count: data.results?.length || 0,
    points: data.results?.map((r) => ({ lat: r.latitude, lon: r.longitude, elevation_meters: r.elevation })) || [],
  };
}

function maps_static_url(args) {
  const lat = clampLat(args?.lat);
  const lon = clampLon(args?.lon);
  const zoom = Math.max(0, Math.min(19, Number(args?.zoom || 13)));
  // staticmap.openstreetmap.de is a community service. Document but caveat.
  const w = Math.max(64, Math.min(1280, Number(args?.width || 600)));
  const h = Math.max(64, Math.min(1280, Number(args?.height || 400)));
  const url = `https://staticmap.openstreetmap.de/staticmap.php?center=${lat},${lon}&zoom=${zoom}&size=${w}x${h}&maptype=mapnik`;
  return { url, lat, lon, zoom, width: w, height: h, note: "Community OSM static-map service. Not for high-volume / commercial use without self-hosting." };
}

// ---------- MCP wiring ----------

const server = new Server({ name: "maps-routing-mcp", version: "1.0.0" }, { capabilities: { tools: {} } });

const TOOLS = [
  {
    name: "maps_geocode",
    description: "Convert a free-form address or place name to lat/lon + structured address. Backed by OSM Nominatim. Rate limited to 1 RPS on shared instance.",
    inputSchema: {
      type: "object",
      properties: {
        query: { type: "string", description: "Address or place name (e.g. '1600 Amphitheatre Pkwy, Mountain View')" },
        limit: { type: "number", description: "Max results (1-10, default 5)" },
        country_code: { type: "string", description: "ISO 3166-1 alpha-2 country code to bias results" },
      },
      required: ["query"],
    },
  },
  {
    name: "maps_reverse_geocode",
    description: "Convert lat/lon to nearest address with administrative hierarchy.",
    inputSchema: {
      type: "object",
      properties: {
        lat: { type: "number" }, lon: { type: "number" },
        zoom: { type: "number", description: "0=country, 10=city, 18=building (default 18)" },
      },
      required: ["lat", "lon"],
    },
  },
  {
    name: "maps_route",
    description: "Compute a driving/walking/cycling route through 2-25 waypoints. Returns geometry, distance, duration, and turn-by-turn steps.",
    inputSchema: {
      type: "object",
      properties: {
        waypoints: { type: "array", items: { type: "object", properties: { lat: { type: "number" }, lon: { type: "number" } }, required: ["lat", "lon"] } },
        profile: { type: "string", enum: ["driving", "walking", "cycling"], default: "driving" },
        steps: { type: "boolean", default: true, description: "Include turn-by-turn instructions" },
        overview: { type: "boolean", default: true, description: "Include polyline overview geometry" },
      },
      required: ["waypoints"],
    },
  },
  {
    name: "maps_distance_matrix",
    description: "Compute all-pairs distance/duration matrix for N origins x M destinations (max 100x100). Used for delivery dispatch, territory planning.",
    inputSchema: {
      type: "object",
      properties: {
        origins: { type: "array", items: { type: "object", properties: { lat: { type: "number" }, lon: { type: "number" } }, required: ["lat", "lon"] } },
        destinations: { type: "array", items: { type: "object", properties: { lat: { type: "number" }, lon: { type: "number" } }, required: ["lat", "lon"] } },
        profile: { type: "string", enum: ["driving", "walking", "cycling"], default: "driving" },
      },
      required: ["origins", "destinations"],
    },
  },
  {
    name: "maps_nearby_search",
    description: "Find OSM points-of-interest (restaurants, gas, ATMs, hospitals, etc.) within a radius. Returns sorted by distance.",
    inputSchema: {
      type: "object",
      properties: {
        lat: { type: "number" }, lon: { type: "number" },
        category: { type: "string", description: "POI category", enum: Object.keys(POI_TAGS) },
        radius_meters: { type: "number", default: 1500 },
        limit: { type: "number", default: 30 },
      },
      required: ["lat", "lon", "category"],
    },
  },
  {
    name: "maps_isochrone",
    description: "Compute reachability polygon — everywhere reachable from a point within N minutes by drive/walk/bike. Approximate (radial probing).",
    inputSchema: {
      type: "object",
      properties: {
        lat: { type: "number" }, lon: { type: "number" },
        minutes: { type: "number", default: 15 },
        profile: { type: "string", enum: ["driving", "walking", "cycling"], default: "driving" },
        sectors: { type: "number", description: "Polygon vertex count (8-64, default 24)" },
      },
      required: ["lat", "lon", "minutes"],
    },
  },
  {
    name: "maps_elevation",
    description: "Terrain elevation in meters at one or more lat/lon points. Useful for hiking grade, drainage, solar panel sizing.",
    inputSchema: {
      type: "object",
      properties: {
        points: { type: "array", items: { type: "object", properties: { lat: { type: "number" }, lon: { type: "number" } }, required: ["lat", "lon"] } },
      },
      required: ["points"],
    },
  },
  {
    name: "maps_static_url",
    description: "Build a no-key static-map image URL for embedding in reports. Returns OSM Mapnik tile-rendered image.",
    inputSchema: {
      type: "object",
      properties: {
        lat: { type: "number" }, lon: { type: "number" },
        zoom: { type: "number", default: 13 },
        width: { type: "number", default: 600 },
        height: { type: "number", default: 400 },
      },
      required: ["lat", "lon"],
    },
  },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    let result;
    switch (name) {
      case "maps_geocode": result = await maps_geocode(args); break;
      case "maps_reverse_geocode": result = await maps_reverse_geocode(args); break;
      case "maps_route": result = await maps_route(args); break;
      case "maps_distance_matrix": result = await maps_distance_matrix(args); break;
      case "maps_nearby_search": result = await maps_nearby_search(args); break;
      case "maps_isochrone": result = await maps_isochrone(args); break;
      case "maps_elevation": result = await maps_elevation(args); break;
      case "maps_static_url": result = maps_static_url(args); break;
      default: throw new Error(`unknown tool: ${name}`);
    }
    return { content: [{ type: "text", text: JSON.stringify(result, null, 2) }] };
  } catch (err) {
    return { content: [{ type: "text", text: `Error: ${err?.message || String(err)}` }], isError: true };
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
