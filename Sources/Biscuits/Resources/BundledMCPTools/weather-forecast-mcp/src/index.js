#!/usr/bin/env node
// weather-forecast-mcp — forecast, historical, air quality, marine, alerts, frost, GDD, best-day.
// MIT. No API key. Open-Meteo + NWS.

import { Server } from '@modelcontextprotocol/sdk/server/index.js';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from '@modelcontextprotocol/sdk/types.js';

const UA = 'weather-forecast-mcp/1.0 (MCP; contact: local-user)';
const TIMEOUT_MS = 20_000;

// ---------- HTTP helpers ----------

async function httpJSON(url, { headers = {}, timeout = TIMEOUT_MS } = {}) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), timeout);
  try {
    const resp = await fetch(url, {
      headers: { 'User-Agent': UA, Accept: 'application/json', ...headers },
      signal: ctrl.signal,
      redirect: 'follow',
    });
    if (!resp.ok) {
      const body = await resp.text().catch(() => '');
      throw new Error(`HTTP ${resp.status} ${resp.statusText}: ${body.slice(0, 500)}`);
    }
    return await resp.json();
  } finally {
    clearTimeout(timer);
  }
}

function clampLat(x) {
  const n = Number(x);
  if (!Number.isFinite(n) || n < -90 || n > 90) throw new Error(`invalid latitude: ${x}`);
  return n;
}
function clampLon(x) {
  const n = Number(x);
  if (!Number.isFinite(n) || n < -180 || n > 180) throw new Error(`invalid longitude: ${x}`);
  return n;
}
function isoDate(s) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(String(s))) throw new Error(`date must be YYYY-MM-DD: ${s}`);
  return s;
}

function ok(data) {
  return { content: [{ type: 'text', text: JSON.stringify(data, null, 2) }] };
}
function err(message) {
  return { content: [{ type: 'text', text: JSON.stringify({ error: message }, null, 2) }], isError: true };
}

// ---------- Geocoding ----------

async function geocode(query, count = 5) {
  const u = new URL('https://geocoding-api.open-meteo.com/v1/search');
  u.searchParams.set('name', query);
  u.searchParams.set('count', String(count));
  u.searchParams.set('language', 'en');
  u.searchParams.set('format', 'json');
  const r = await httpJSON(u.toString());
  const results = (r.results || []).map(x => ({
    name: x.name,
    country: x.country,
    admin1: x.admin1,
    latitude: x.latitude,
    longitude: x.longitude,
    timezone: x.timezone,
    population: x.population,
    elevation_m: x.elevation,
  }));
  return { query, count: results.length, results };
}

// ---------- Forecast ----------

const HOURLY_VARS = [
  'temperature_2m', 'relative_humidity_2m', 'apparent_temperature',
  'precipitation_probability', 'precipitation', 'rain', 'showers', 'snowfall',
  'weather_code', 'pressure_msl', 'cloud_cover', 'visibility',
  'wind_speed_10m', 'wind_direction_10m', 'wind_gusts_10m',
  'uv_index', 'is_day', 'shortwave_radiation',
];
const DAILY_VARS = [
  'weather_code', 'temperature_2m_max', 'temperature_2m_min',
  'apparent_temperature_max', 'apparent_temperature_min',
  'sunrise', 'sunset', 'daylight_duration', 'sunshine_duration', 'uv_index_max',
  'precipitation_sum', 'rain_sum', 'snowfall_sum',
  'precipitation_probability_max', 'precipitation_hours',
  'wind_speed_10m_max', 'wind_gusts_10m_max', 'wind_direction_10m_dominant',
  'shortwave_radiation_sum', 'et0_fao_evapotranspiration',
];

async function forecast({ latitude, longitude, days = 7, hourly = false, timezone = 'auto', temperature_unit = 'celsius', wind_speed_unit = 'kmh', precipitation_unit = 'mm' }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const d = Math.max(1, Math.min(16, Number(days) || 7));
  const u = new URL('https://api.open-meteo.com/v1/forecast');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('timezone', timezone);
  u.searchParams.set('forecast_days', String(d));
  u.searchParams.set('temperature_unit', temperature_unit);
  u.searchParams.set('wind_speed_unit', wind_speed_unit);
  u.searchParams.set('precipitation_unit', precipitation_unit);
  u.searchParams.set('daily', DAILY_VARS.join(','));
  if (hourly) u.searchParams.set('hourly', HOURLY_VARS.join(','));
  return await httpJSON(u.toString());
}

async function currentConditions({ latitude, longitude, timezone = 'auto' }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const u = new URL('https://api.open-meteo.com/v1/forecast');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('timezone', timezone);
  u.searchParams.set('current', [
    'temperature_2m', 'apparent_temperature', 'relative_humidity_2m',
    'precipitation', 'rain', 'showers', 'snowfall',
    'weather_code', 'cloud_cover', 'pressure_msl',
    'wind_speed_10m', 'wind_direction_10m', 'wind_gusts_10m',
    'is_day',
  ].join(','));
  return await httpJSON(u.toString());
}

async function historical({ latitude, longitude, start_date, end_date, timezone = 'auto', hourly = false }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const s = isoDate(start_date), e = isoDate(end_date);
  const u = new URL('https://archive-api.open-meteo.com/v1/archive');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('start_date', s);
  u.searchParams.set('end_date', e);
  u.searchParams.set('timezone', timezone);
  u.searchParams.set('daily', [
    'temperature_2m_max', 'temperature_2m_min', 'temperature_2m_mean',
    'precipitation_sum', 'rain_sum', 'snowfall_sum',
    'wind_speed_10m_max', 'wind_gusts_10m_max',
    'shortwave_radiation_sum', 'et0_fao_evapotranspiration',
  ].join(','));
  if (hourly) {
    u.searchParams.set('hourly', [
      'temperature_2m', 'relative_humidity_2m', 'precipitation',
      'rain', 'snowfall', 'wind_speed_10m', 'wind_gusts_10m',
      'pressure_msl', 'cloud_cover',
    ].join(','));
  }
  return await httpJSON(u.toString());
}

async function airQuality({ latitude, longitude, timezone = 'auto' }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const u = new URL('https://air-quality-api.open-meteo.com/v1/air-quality');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('timezone', timezone);
  u.searchParams.set('current', [
    'us_aqi', 'european_aqi', 'pm10', 'pm2_5', 'carbon_monoxide',
    'nitrogen_dioxide', 'sulphur_dioxide', 'ozone',
    'uv_index', 'dust', 'alder_pollen', 'birch_pollen',
    'grass_pollen', 'mugwort_pollen', 'olive_pollen', 'ragweed_pollen',
  ].join(','));
  return await httpJSON(u.toString());
}

async function marine({ latitude, longitude, timezone = 'auto', days = 3 }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const d = Math.max(1, Math.min(10, Number(days) || 3));
  const u = new URL('https://marine-api.open-meteo.com/v1/marine');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('timezone', timezone);
  u.searchParams.set('forecast_days', String(d));
  u.searchParams.set('hourly', [
    'wave_height', 'wave_direction', 'wave_period',
    'wind_wave_height', 'swell_wave_height', 'swell_wave_period',
    'ocean_current_velocity', 'sea_surface_temperature',
  ].join(','));
  return await httpJSON(u.toString());
}

// ---------- US NWS alerts ----------

async function nwsAlerts({ latitude, longitude }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const u = new URL('https://api.weather.gov/alerts/active');
  u.searchParams.set('point', `${lat},${lon}`);
  const r = await httpJSON(u.toString(), { headers: { Accept: 'application/geo+json' } });
  const alerts = (r.features || []).map(f => ({
    id: f.id,
    event: f.properties?.event,
    severity: f.properties?.severity,
    urgency: f.properties?.urgency,
    certainty: f.properties?.certainty,
    headline: f.properties?.headline,
    description: f.properties?.description,
    instruction: f.properties?.instruction,
    sent: f.properties?.sent,
    effective: f.properties?.effective,
    expires: f.properties?.expires,
    area: f.properties?.areaDesc,
  }));
  return { latitude: lat, longitude: lon, alert_count: alerts.length, alerts };
}

// ---------- Derived: frost window, GDD, best-day ----------

async function frostWindow({ latitude, longitude, lookback_years = 10, threshold_c = 0 }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const years = Math.max(3, Math.min(30, Number(lookback_years) || 10));
  const thresh = Number(threshold_c);
  const now = new Date();
  const endY = now.getUTCFullYear() - 1;
  const startY = endY - years + 1;
  const u = new URL('https://archive-api.open-meteo.com/v1/archive');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('start_date', `${startY}-01-01`);
  u.searchParams.set('end_date', `${endY}-12-31`);
  u.searchParams.set('timezone', 'auto');
  u.searchParams.set('daily', 'temperature_2m_min');
  const r = await httpJSON(u.toString());
  const dates = r.daily?.time || [];
  const mins = r.daily?.temperature_2m_min || [];
  // Last spring frost (last day ≤thresh before Jul 1) / first fall frost (first day ≤thresh after Jul 1) per year
  const byYear = new Map();
  for (let i = 0; i < dates.length; i++) {
    const d = dates[i], t = mins[i];
    if (typeof t !== 'number') continue;
    const [yy, mm, dd] = d.split('-').map(Number);
    if (!byYear.has(yy)) byYear.set(yy, { lastSpring: null, firstFall: null });
    const rec = byYear.get(yy);
    if (t <= thresh) {
      const doy = dayOfYear(yy, mm, dd);
      if (doy < 183) { // before Jul 1
        if (rec.lastSpring === null || doy > rec.lastSpring.doy) rec.lastSpring = { date: d, doy, temp: t };
      } else {
        if (rec.firstFall === null || doy < rec.firstFall.doy) rec.firstFall = { date: d, doy, temp: t };
      }
    }
  }
  const springDOYs = [...byYear.values()].map(x => x.lastSpring?.doy).filter(x => typeof x === 'number').sort((a, b) => a - b);
  const fallDOYs = [...byYear.values()].map(x => x.firstFall?.doy).filter(x => typeof x === 'number').sort((a, b) => a - b);
  const pct = (arr, p) => arr.length ? arr[Math.min(arr.length - 1, Math.floor((p / 100) * arr.length))] : null;
  return {
    latitude: lat,
    longitude: lon,
    threshold_c: thresh,
    years_observed: byYear.size,
    last_spring_frost: {
      median_doy: pct(springDOYs, 50),
      p10_doy: pct(springDOYs, 10),
      p90_doy: pct(springDOYs, 90),
      p95_safe_planting_doy: pct(springDOYs, 95), // 95% of years, frost is before this day
    },
    first_fall_frost: {
      median_doy: pct(fallDOYs, 50),
      p10_doy: pct(fallDOYs, 10),
      p90_doy: pct(fallDOYs, 90),
      p5_earliest_doy: pct(fallDOYs, 5),
    },
    per_year: [...byYear.entries()].sort((a, b) => a[0] - b[0]).map(([y, rec]) => ({ year: y, last_spring: rec.lastSpring, first_fall: rec.firstFall })),
  };
}

function dayOfYear(y, m, d) {
  const isLeap = (y % 4 === 0 && y % 100 !== 0) || (y % 400 === 0);
  const days = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  let n = d;
  for (let i = 0; i < m - 1; i++) n += days[i];
  return n;
}

async function gdd({ latitude, longitude, start_date, end_date, base_temp_c = 10, upper_cap_c = 30 }) {
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const s = isoDate(start_date), e = isoDate(end_date);
  const base = Number(base_temp_c), cap = Number(upper_cap_c);
  const u = new URL('https://archive-api.open-meteo.com/v1/archive');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('start_date', s);
  u.searchParams.set('end_date', e);
  u.searchParams.set('timezone', 'auto');
  u.searchParams.set('daily', ['temperature_2m_max', 'temperature_2m_min'].join(','));
  const r = await httpJSON(u.toString());
  const times = r.daily?.time || [];
  const maxs = r.daily?.temperature_2m_max || [];
  const mins = r.daily?.temperature_2m_min || [];
  let total = 0;
  const daily = [];
  for (let i = 0; i < times.length; i++) {
    const tmax = Math.min(cap, Number(maxs[i]));
    const tmin = Number(mins[i]);
    if (!Number.isFinite(tmax) || !Number.isFinite(tmin)) continue;
    const avg = (tmax + Math.max(tmin, base)) / 2;
    const g = Math.max(0, avg - base);
    total += g;
    daily.push({ date: times[i], gdd: Number(g.toFixed(2)), cumulative: Number(total.toFixed(2)) });
  }
  return { latitude: lat, longitude: lon, base_temp_c: base, upper_cap_c: cap, start_date: s, end_date: e, total_gdd: Number(total.toFixed(2)), day_count: daily.length, daily };
}

async function bestDay({ latitude, longitude, days = 10, criteria = {} }) {
  const fc = await forecast({ latitude, longitude, days, hourly: false });
  const d = fc.daily || {};
  const times = d.time || [];
  const tmax = d.temperature_2m_max || [];
  const tmin = d.temperature_2m_min || [];
  const psum = d.precipitation_sum || [];
  const wmax = d.wind_speed_10m_max || [];
  const uv = d.uv_index_max || [];
  const pprob = d.precipitation_probability_max || [];

  const prefs = {
    min_temp_c: Number.isFinite(criteria.min_temp_c) ? criteria.min_temp_c : 10,
    max_temp_c: Number.isFinite(criteria.max_temp_c) ? criteria.max_temp_c : 30,
    max_precip_mm: Number.isFinite(criteria.max_precip_mm) ? criteria.max_precip_mm : 1,
    max_wind_kmh: Number.isFinite(criteria.max_wind_kmh) ? criteria.max_wind_kmh : 30,
    max_uv: Number.isFinite(criteria.max_uv) ? criteria.max_uv : 11,
    max_precip_probability: Number.isFinite(criteria.max_precip_probability) ? criteria.max_precip_probability : 30,
  };

  const scored = times.map((t, i) => {
    const obs = {
      date: t,
      temp_max: tmax[i], temp_min: tmin[i],
      precip_mm: psum[i], wind_kmh_max: wmax[i],
      uv_max: uv[i], precip_prob: pprob[i],
    };
    let score = 100;
    const fail = [];
    if (obs.temp_max > prefs.max_temp_c) { score -= 15 * (obs.temp_max - prefs.max_temp_c); fail.push(`too hot (${obs.temp_max}°C)`); }
    if (obs.temp_min < prefs.min_temp_c) { score -= 10 * (prefs.min_temp_c - obs.temp_min); fail.push(`too cold (${obs.temp_min}°C)`); }
    if (obs.precip_mm > prefs.max_precip_mm) { score -= 30 * (obs.precip_mm - prefs.max_precip_mm); fail.push(`too wet (${obs.precip_mm}mm)`); }
    if (obs.wind_kmh_max > prefs.max_wind_kmh) { score -= 2 * (obs.wind_kmh_max - prefs.max_wind_kmh); fail.push(`too windy (${obs.wind_kmh_max}kmh)`); }
    if (obs.uv_max > prefs.max_uv) { score -= 3 * (obs.uv_max - prefs.max_uv); fail.push(`UV too high (${obs.uv_max})`); }
    if (obs.precip_prob > prefs.max_precip_probability) { score -= 1.5 * (obs.precip_prob - prefs.max_precip_probability); fail.push(`rain risk (${obs.precip_prob}%)`); }
    return { ...obs, score: Math.max(0, Math.round(score)), issues: fail };
  });
  scored.sort((a, b) => b.score - a.score);
  return { criteria: prefs, ranked: scored };
}

async function climateNormals({ latitude, longitude }) {
  // Derive 30-year monthly normals from archive data (1991-2020 WMO standard).
  const lat = clampLat(latitude), lon = clampLon(longitude);
  const u = new URL('https://archive-api.open-meteo.com/v1/archive');
  u.searchParams.set('latitude', String(lat));
  u.searchParams.set('longitude', String(lon));
  u.searchParams.set('start_date', '1991-01-01');
  u.searchParams.set('end_date', '2020-12-31');
  u.searchParams.set('timezone', 'auto');
  u.searchParams.set('daily', ['temperature_2m_max', 'temperature_2m_min', 'precipitation_sum'].join(','));
  const r = await httpJSON(u.toString());
  const times = r.daily?.time || [];
  const maxs = r.daily?.temperature_2m_max || [];
  const mins = r.daily?.temperature_2m_min || [];
  const precs = r.daily?.precipitation_sum || [];
  const months = Array.from({ length: 12 }, () => ({ tmax_sum: 0, tmin_sum: 0, prec_sum: 0, n: 0, prec_days: 0 }));
  for (let i = 0; i < times.length; i++) {
    const m = Number(times[i].split('-')[1]);
    const bucket = months[m - 1];
    if (Number.isFinite(maxs[i])) { bucket.tmax_sum += maxs[i]; bucket.n++; }
    if (Number.isFinite(mins[i])) { bucket.tmin_sum += mins[i]; }
    if (Number.isFinite(precs[i])) {
      bucket.prec_sum += precs[i];
      if (precs[i] >= 1.0) bucket.prec_days++;
    }
  }
  const monthly = months.map((b, i) => ({
    month: i + 1,
    avg_high_c: b.n ? Number((b.tmax_sum / b.n).toFixed(1)) : null,
    avg_low_c: b.n ? Number((b.tmin_sum / b.n).toFixed(1)) : null,
    avg_precip_mm: b.n ? Number((b.prec_sum / 30).toFixed(1)) : null, // 30 years of same month
    avg_precip_days: b.n ? Number((b.prec_days / 30).toFixed(1)) : null,
  }));
  return { latitude: lat, longitude: lon, period: '1991-2020 WMO normal', monthly };
}

// ---------- Server wiring ----------

const server = new Server({ name: 'weather-forecast-mcp', version: '1.0.0' }, { capabilities: { tools: {} } });

const TOOLS = [
  {
    name: 'weather_geocode',
    description: 'Resolve a place name (or zip code) to latitude/longitude/timezone. Returns up to N candidates with population and elevation.',
    inputSchema: {
      type: 'object',
      properties: { query: { type: 'string' }, count: { type: 'number', default: 5 } },
      required: ['query'],
    },
  },
  {
    name: 'weather_forecast',
    description: 'Forecast up to 16 days. Daily aggregates always returned; hourly optional for high-resolution planning.',
    inputSchema: {
      type: 'object',
      properties: {
        latitude: { type: 'number' },
        longitude: { type: 'number' },
        days: { type: 'number', default: 7 },
        hourly: { type: 'boolean', default: false },
        timezone: { type: 'string', default: 'auto' },
        temperature_unit: { type: 'string', enum: ['celsius', 'fahrenheit'], default: 'celsius' },
        wind_speed_unit: { type: 'string', enum: ['kmh', 'mph', 'ms', 'kn'], default: 'kmh' },
        precipitation_unit: { type: 'string', enum: ['mm', 'inch'], default: 'mm' },
      },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_current',
    description: 'Current conditions snapshot: temperature, precipitation, wind, cloud cover, pressure. Updated every 15 minutes.',
    inputSchema: {
      type: 'object',
      properties: { latitude: { type: 'number' }, longitude: { type: 'number' }, timezone: { type: 'string', default: 'auto' } },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_historical',
    description: 'Historical weather from 1940 onward. Daily summaries always; hourly optional.',
    inputSchema: {
      type: 'object',
      properties: {
        latitude: { type: 'number' }, longitude: { type: 'number' },
        start_date: { type: 'string' }, end_date: { type: 'string' },
        hourly: { type: 'boolean', default: false },
        timezone: { type: 'string', default: 'auto' },
      },
      required: ['latitude', 'longitude', 'start_date', 'end_date'],
    },
  },
  {
    name: 'weather_air_quality',
    description: 'Current air quality: US AQI, European AQI, PM2.5/PM10, O3, NO2, SO2, CO, plus 6 pollen types and UV index.',
    inputSchema: {
      type: 'object',
      properties: { latitude: { type: 'number' }, longitude: { type: 'number' }, timezone: { type: 'string', default: 'auto' } },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_marine',
    description: 'Marine forecast: wave height/direction/period, swell, ocean currents, sea surface temperature. Up to 10 days.',
    inputSchema: {
      type: 'object',
      properties: { latitude: { type: 'number' }, longitude: { type: 'number' }, days: { type: 'number', default: 3 }, timezone: { type: 'string', default: 'auto' } },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_alerts_us',
    description: 'Active US National Weather Service alerts for a coordinate. Severe, moderate, and advisory level. US only.',
    inputSchema: {
      type: 'object',
      properties: { latitude: { type: 'number' }, longitude: { type: 'number' } },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_frost_window',
    description: 'Last spring frost / first fall frost date distribution over N historical years. Returns median + p10/p90 percentiles for planting decisions.',
    inputSchema: {
      type: 'object',
      properties: {
        latitude: { type: 'number' }, longitude: { type: 'number' },
        lookback_years: { type: 'number', default: 10 },
        threshold_c: { type: 'number', default: 0 },
      },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_gdd',
    description: 'Growing degree days between two dates for agricultural pest/crop models. Uses method: avg(max, min_capped) − base_temp.',
    inputSchema: {
      type: 'object',
      properties: {
        latitude: { type: 'number' }, longitude: { type: 'number' },
        start_date: { type: 'string' }, end_date: { type: 'string' },
        base_temp_c: { type: 'number', default: 10 },
        upper_cap_c: { type: 'number', default: 30 },
      },
      required: ['latitude', 'longitude', 'start_date', 'end_date'],
    },
  },
  {
    name: 'weather_best_day',
    description: 'Score each day of a forecast window against criteria (temperature range, precipitation cap, wind cap, UV, rain probability). Returns ranked list.',
    inputSchema: {
      type: 'object',
      properties: {
        latitude: { type: 'number' }, longitude: { type: 'number' },
        days: { type: 'number', default: 10 },
        criteria: {
          type: 'object',
          properties: {
            min_temp_c: { type: 'number' }, max_temp_c: { type: 'number' },
            max_precip_mm: { type: 'number' }, max_wind_kmh: { type: 'number' },
            max_uv: { type: 'number' }, max_precip_probability: { type: 'number' },
          },
        },
      },
      required: ['latitude', 'longitude'],
    },
  },
  {
    name: 'weather_climate_normals',
    description: '30-year monthly climate normals (1991-2020 WMO standard): avg high/low, precipitation total, precipitation days.',
    inputSchema: {
      type: 'object',
      properties: { latitude: { type: 'number' }, longitude: { type: 'number' } },
      required: ['latitude', 'longitude'],
    },
  },
];

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args = {} } = req.params;
  try {
    switch (name) {
      case 'weather_geocode': return ok(await geocode(args.query, args.count));
      case 'weather_forecast': return ok(await forecast(args));
      case 'weather_current': return ok(await currentConditions(args));
      case 'weather_historical': return ok(await historical(args));
      case 'weather_air_quality': return ok(await airQuality(args));
      case 'weather_marine': return ok(await marine(args));
      case 'weather_alerts_us': return ok(await nwsAlerts(args));
      case 'weather_frost_window': return ok(await frostWindow(args));
      case 'weather_gdd': return ok(await gdd(args));
      case 'weather_best_day': return ok(await bestDay(args));
      case 'weather_climate_normals': return ok(await climateNormals(args));
      default: return err(`unknown tool: ${name}`);
    }
  } catch (e) {
    return err(String(e?.message || e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
console.error('weather-forecast-mcp ready (11 tools, no API key)');
