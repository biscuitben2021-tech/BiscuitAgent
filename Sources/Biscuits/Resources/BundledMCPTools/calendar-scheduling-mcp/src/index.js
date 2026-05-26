#!/usr/bin/env node
// calendar-scheduling-mcp
// MCP server for calendar scheduling. ICS parsing, free/busy intersection,
// RRULE expansion, timezone-aware slot proposal, VEVENT generation, conflict
// detection. Persists a local cache at ~/.calendar-scheduling-mcp/cache.db.

import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import Database from "better-sqlite3";
import ICAL from "ical.js";
import rrulePkg from "rrule";
import { DateTime, Interval } from "luxon";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";

const { RRule, RRuleSet, rrulestr } = rrulePkg;

// ------------------------- storage ----------------------------------

const DATA_DIR = path.join(os.homedir(), ".calendar-scheduling-mcp");
if (!fs.existsSync(DATA_DIR)) fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 });
const DB_PATH = path.join(DATA_DIR, "cache.db");

function openDatabase() {
  const db = new Database(DB_PATH);
  db.pragma("journal_mode = WAL");
  db.pragma("synchronous = NORMAL");
  db.pragma("foreign_keys = ON");
  db.exec(`
    CREATE TABLE IF NOT EXISTS calendars (
      id TEXT PRIMARY KEY,
      label TEXT NOT NULL,
      source TEXT NOT NULL,
      fetched_at INTEGER NOT NULL,
      etag TEXT,
      raw TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS events (
      uid TEXT PRIMARY KEY,
      calendar_id TEXT NOT NULL REFERENCES calendars(id) ON DELETE CASCADE,
      summary TEXT,
      description TEXT,
      location TEXT,
      tz TEXT,
      dtstart INTEGER NOT NULL,
      dtend INTEGER NOT NULL,
      rrule TEXT,
      raw TEXT,
      is_recurring INTEGER DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_events_calendar ON events(calendar_id);
    CREATE INDEX IF NOT EXISTS idx_events_range ON events(dtstart, dtend);
  `);
  return db;
}

const db = openDatabase();

// ------------------------- helpers ----------------------------------

function argText(v) {
  if (v === null || v === undefined) return "";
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

function genUID(seed) {
  const h = crypto.createHash("sha256").update(seed).digest("hex").slice(0, 20);
  return `${h}@calendar-scheduling-mcp`;
}

function toMs(input, tz) {
  if (typeof input === "number") return input;
  const s = String(input).trim();
  // Accept ISO-8601 and RFC-5545 basic forms.
  let dt;
  if (/^\d{8}T\d{6}Z?$/.test(s)) {
    const y = s.slice(0, 4), mo = s.slice(4, 6), d = s.slice(6, 8);
    const h = s.slice(9, 11), mi = s.slice(11, 13), se = s.slice(13, 15);
    const iso = `${y}-${mo}-${d}T${h}:${mi}:${se}${s.endsWith("Z") ? "Z" : ""}`;
    dt = DateTime.fromISO(iso, tz ? { zone: tz } : {});
  } else {
    dt = DateTime.fromISO(s, tz ? { zone: tz } : {});
  }
  if (!dt.isValid) throw new Error(`invalid date: ${input}`);
  return dt.toMillis();
}

function fromMs(ms, tz) {
  return DateTime.fromMillis(ms, { zone: tz || "UTC" }).toISO({
    suppressMilliseconds: true,
  });
}

function icsEscape(s) {
  if (s == null) return "";
  return String(s)
    .replace(/\\/g, "\\\\")
    .replace(/;/g, "\\;")
    .replace(/,/g, "\\,")
    .replace(/\r?\n/g, "\\n");
}

function icsFoldLine(line) {
  // RFC 5545 requires lines <= 75 octets, continuation with leading space.
  const out = [];
  let i = 0;
  while (i < line.length) {
    const chunk = line.slice(i, i + (i === 0 ? 75 : 74));
    out.push(i === 0 ? chunk : " " + chunk);
    i += i === 0 ? 75 : 74;
  }
  return out.join("\r\n");
}

function icsDateTime(ms, tz) {
  const dt = DateTime.fromMillis(ms, { zone: tz || "UTC" });
  if (!tz || tz === "UTC") {
    return dt.toFormat("yyyyLLdd'T'HHmmss") + "Z";
  }
  return dt.toFormat("yyyyLLdd'T'HHmmss");
}

// ------------------------- ICS parsing ------------------------------

function parseICS(rawText) {
  const jcal = ICAL.parse(rawText);
  const comp = new ICAL.Component(jcal);
  const vevents = comp.getAllSubcomponents("vevent");
  const results = [];
  for (const ve of vevents) {
    const event = new ICAL.Event(ve);
    const tzid = event.startDate?.timezone || "UTC";
    const dtstart = event.startDate?.toJSDate()?.getTime();
    const dtend = event.endDate?.toJSDate()?.getTime();
    if (dtstart == null || dtend == null) continue;
    const rrProp = ve.getFirstPropertyValue("rrule");
    const rruleString = rrProp ? rrProp.toString() : null;
    results.push({
      uid: event.uid || genUID(`${event.summary}-${dtstart}`),
      summary: event.summary || "",
      description: event.description || "",
      location: event.location || "",
      tz: tzid,
      dtstart,
      dtend,
      rrule: rruleString,
      isRecurring: Boolean(rruleString),
      raw: ve.toString(),
    });
  }
  return results;
}

function upsertCalendar({ id, label, source, raw, etag }) {
  db.prepare(`
    INSERT INTO calendars(id, label, source, fetched_at, etag, raw)
    VALUES(?,?,?,?,?,?)
    ON CONFLICT(id) DO UPDATE SET label=excluded.label, source=excluded.source,
      fetched_at=excluded.fetched_at, etag=excluded.etag, raw=excluded.raw
  `).run(id, label, source, Date.now(), etag || null, raw);
  db.prepare(`DELETE FROM events WHERE calendar_id = ?`).run(id);
  const events = parseICS(raw);
  const insert = db.prepare(`
    INSERT OR REPLACE INTO events
    (uid, calendar_id, summary, description, location, tz, dtstart, dtend, rrule, raw, is_recurring)
    VALUES(?,?,?,?,?,?,?,?,?,?,?)
  `);
  const tx = db.transaction((rows) => {
    for (const e of rows) {
      insert.run(
        e.uid, id, e.summary, e.description, e.location, e.tz,
        e.dtstart, e.dtend, e.rrule, e.raw, e.isRecurring ? 1 : 0
      );
    }
  });
  tx(events);
  return events.length;
}

// ------------------------- RRULE expansion --------------------------

function expandRRule(rruleString, dtstartMs, windowStartMs, windowEndMs, tz) {
  if (!rruleString) {
    if (dtstartMs >= windowStartMs && dtstartMs < windowEndMs) {
      return [dtstartMs];
    }
    return [];
  }
  try {
    const dtstart = new Date(dtstartMs);
    const rule = rrulestr(
      rruleString.startsWith("RRULE:") ? rruleString : `RRULE:${rruleString}`,
      { dtstart }
    );
    const occurrences = rule.between(
      new Date(windowStartMs),
      new Date(windowEndMs),
      true
    );
    return occurrences.map((d) => d.getTime());
  } catch {
    return [];
  }
}

function eventOccurrences(event, startMs, endMs) {
  const durationMs = event.dtend - event.dtstart;
  if (!event.is_recurring || !event.rrule) {
    if (event.dtstart < endMs && event.dtend > startMs) {
      return [{ start: event.dtstart, end: event.dtend, uid: event.uid, summary: event.summary }];
    }
    return [];
  }
  const starts = expandRRule(event.rrule, event.dtstart, startMs, endMs, event.tz);
  return starts.map((s) => ({
    start: s,
    end: s + durationMs,
    uid: event.uid,
    summary: event.summary,
  }));
}

// ------------------------- free/busy --------------------------------

function mergeIntervals(intervals) {
  if (intervals.length === 0) return [];
  const sorted = [...intervals].sort((a, b) => a.start - b.start);
  const out = [sorted[0]];
  for (let i = 1; i < sorted.length; i++) {
    const cur = sorted[i];
    const last = out[out.length - 1];
    if (cur.start <= last.end) {
      last.end = Math.max(last.end, cur.end);
    } else {
      out.push({ ...cur });
    }
  }
  return out;
}

function invertBusy(busy, windowStart, windowEnd) {
  const merged = mergeIntervals(busy);
  const free = [];
  let cursor = windowStart;
  for (const b of merged) {
    if (b.start > cursor) free.push({ start: cursor, end: Math.min(b.start, windowEnd) });
    cursor = Math.max(cursor, b.end);
    if (cursor >= windowEnd) break;
  }
  if (cursor < windowEnd) free.push({ start: cursor, end: windowEnd });
  return free;
}

function intersectFree(freeSets) {
  if (freeSets.length === 0) return [];
  let acc = mergeIntervals(freeSets[0]);
  for (let i = 1; i < freeSets.length; i++) {
    const next = mergeIntervals(freeSets[i]);
    const out = [];
    let a = 0, b = 0;
    while (a < acc.length && b < next.length) {
      const s = Math.max(acc[a].start, next[b].start);
      const e = Math.min(acc[a].end, next[b].end);
      if (s < e) out.push({ start: s, end: e });
      if (acc[a].end < next[b].end) a++;
      else b++;
    }
    acc = out;
  }
  return acc;
}

function clampToWorkingHours(intervals, workingHours, tz) {
  if (!workingHours) return intervals;
  const { startHour, endHour, weekdaysOnly } = workingHours;
  const out = [];
  for (const iv of intervals) {
    let cur = DateTime.fromMillis(iv.start, { zone: tz });
    const end = DateTime.fromMillis(iv.end, { zone: tz });
    while (cur < end) {
      const dayStart = cur.set({ hour: startHour, minute: 0, second: 0, millisecond: 0 });
      const dayEnd = cur.set({ hour: endHour, minute: 0, second: 0, millisecond: 0 });
      const isWeekend = cur.weekday === 6 || cur.weekday === 7;
      if (weekdaysOnly && isWeekend) {
        cur = cur.plus({ days: 1 }).startOf("day");
        continue;
      }
      const s = cur < dayStart ? dayStart : cur;
      const e = end < dayEnd ? end : dayEnd;
      if (s < e) out.push({ start: s.toMillis(), end: e.toMillis() });
      cur = cur.plus({ days: 1 }).startOf("day");
    }
  }
  return mergeIntervals(out);
}

function slotsInIntervals(intervals, durationMins, stepMins = 15) {
  const dur = durationMins * 60_000;
  const step = stepMins * 60_000;
  const out = [];
  for (const iv of intervals) {
    let t = Math.ceil(iv.start / step) * step;
    while (t + dur <= iv.end) {
      out.push({ start: t, end: t + dur });
      t += step;
    }
  }
  return out;
}

// ------------------------- VEVENT build -----------------------------

function buildVEvent({
  uid,
  summary,
  description,
  location,
  tz,
  dtstartMs,
  dtendMs,
  organizer,
  attendees,
  rrule,
}) {
  const lines = [];
  lines.push("BEGIN:VEVENT");
  lines.push(icsFoldLine(`UID:${uid}`));
  lines.push(icsFoldLine(`DTSTAMP:${icsDateTime(Date.now(), "UTC")}`));
  if (tz && tz !== "UTC") {
    lines.push(icsFoldLine(`DTSTART;TZID=${tz}:${icsDateTime(dtstartMs, tz)}`));
    lines.push(icsFoldLine(`DTEND;TZID=${tz}:${icsDateTime(dtendMs, tz)}`));
  } else {
    lines.push(icsFoldLine(`DTSTART:${icsDateTime(dtstartMs, "UTC")}`));
    lines.push(icsFoldLine(`DTEND:${icsDateTime(dtendMs, "UTC")}`));
  }
  lines.push(icsFoldLine(`SUMMARY:${icsEscape(summary || "")}`));
  if (description) lines.push(icsFoldLine(`DESCRIPTION:${icsEscape(description)}`));
  if (location) lines.push(icsFoldLine(`LOCATION:${icsEscape(location)}`));
  if (rrule) lines.push(icsFoldLine(`RRULE:${rrule}`));
  if (organizer) lines.push(icsFoldLine(`ORGANIZER:mailto:${organizer}`));
  for (const a of attendees || []) {
    lines.push(icsFoldLine(
      `ATTENDEE;CN=${icsEscape(a.name || a.email)};RSVP=TRUE:mailto:${a.email}`
    ));
  }
  lines.push("END:VEVENT");
  return lines.join("\r\n");
}

function wrapVCalendar(vevents) {
  const out = [
    "BEGIN:VCALENDAR",
    "VERSION:2.0",
    "PRODID:-//calendar-scheduling-mcp//EN",
    "CALSCALE:GREGORIAN",
    "METHOD:PUBLISH",
  ];
  if (Array.isArray(vevents)) out.push(...vevents);
  else out.push(vevents);
  out.push("END:VCALENDAR");
  return out.join("\r\n");
}

// ------------------------- fetching --------------------------------

async function fetchICS(url) {
  const resp = await fetch(url, {
    headers: { "User-Agent": "calendar-scheduling-mcp/1.0" },
  });
  if (!resp.ok) throw new Error(`fetch failed ${resp.status}`);
  const text = await resp.text();
  const etag = resp.headers.get("etag");
  return { text, etag };
}

// ------------------------- tools -----------------------------------

const TOOLS = [
  {
    name: "cal_ingest_ics",
    description:
      "Parse an ICS payload (inline text or URL) and upsert events into the cache for a named calendar.",
    inputSchema: {
      type: "object",
      properties: {
        calendar_id: { type: "string" },
        label: { type: "string" },
        ics_text: { type: "string", description: "Raw ICS content." },
        ics_url: { type: "string", description: "HTTPS URL to fetch ICS." },
      },
      required: ["calendar_id", "label"],
    },
  },
  {
    name: "cal_list_calendars",
    description: "List cached calendars with fetch time and event count.",
    inputSchema: { type: "object", properties: {} },
  },
  {
    name: "cal_list_events",
    description:
      "List events for one calendar in a time window, expanding recurring rules.",
    inputSchema: {
      type: "object",
      properties: {
        calendar_id: { type: "string" },
        start: { type: "string", description: "ISO timestamp." },
        end: { type: "string", description: "ISO timestamp." },
        tz: { type: "string", description: "IANA timezone for display." },
      },
      required: ["calendar_id", "start", "end"],
    },
  },
  {
    name: "cal_find_availability",
    description:
      "Compute free slots of a given duration common to all listed calendars, respecting optional working hours.",
    inputSchema: {
      type: "object",
      properties: {
        calendar_ids: { type: "array", items: { type: "string" } },
        start: { type: "string" },
        end: { type: "string" },
        duration_mins: { type: "integer", minimum: 5 },
        step_mins: { type: "integer", default: 15 },
        tz: { type: "string", description: "IANA timezone for display + working hours." },
        working_hours: {
          type: "object",
          properties: {
            start_hour: { type: "integer", minimum: 0, maximum: 23 },
            end_hour: { type: "integer", minimum: 1, maximum: 24 },
            weekdays_only: { type: "boolean" },
          },
        },
        max_results: { type: "integer", default: 25 },
      },
      required: ["calendar_ids", "start", "end", "duration_mins"],
    },
  },
  {
    name: "cal_propose_times",
    description:
      "Rank candidate slots by preference: earliest-first, spread-across-days, avoid-edges, or fewest-context-switches.",
    inputSchema: {
      type: "object",
      properties: {
        calendar_ids: { type: "array", items: { type: "string" } },
        start: { type: "string" },
        end: { type: "string" },
        duration_mins: { type: "integer" },
        tz: { type: "string" },
        preference: {
          type: "string",
          enum: ["earliest", "spread_days", "avoid_edges", "midday"],
          default: "earliest",
        },
        working_hours: { type: "object" },
        top_n: { type: "integer", default: 5 },
      },
      required: ["calendar_ids", "start", "end", "duration_mins"],
    },
  },
  {
    name: "cal_conflict_check",
    description:
      "Check whether a proposed time conflicts with any events across given calendars.",
    inputSchema: {
      type: "object",
      properties: {
        calendar_ids: { type: "array", items: { type: "string" } },
        start: { type: "string" },
        end: { type: "string" },
        tz: { type: "string" },
      },
      required: ["calendar_ids", "start", "end"],
    },
  },
  {
    name: "cal_create_event",
    description:
      "Build a single VEVENT (RFC 5545) ready to email / attach / import. Does not send or publish.",
    inputSchema: {
      type: "object",
      properties: {
        summary: { type: "string" },
        description: { type: "string" },
        location: { type: "string" },
        tz: { type: "string" },
        start: { type: "string" },
        end: { type: "string" },
        organizer: { type: "string", description: "Organizer email." },
        attendees: {
          type: "array",
          items: {
            type: "object",
            properties: {
              name: { type: "string" },
              email: { type: "string" },
            },
            required: ["email"],
          },
        },
        rrule: { type: "string", description: "Optional RRULE body, e.g. FREQ=WEEKLY;BYDAY=MO" },
        wrap_vcalendar: { type: "boolean", default: true },
      },
      required: ["summary", "start", "end"],
    },
  },
  {
    name: "cal_timezone_convert",
    description:
      "Convert a timestamp (or an array of timestamps) between timezones and report offsets.",
    inputSchema: {
      type: "object",
      properties: {
        times: { type: "array", items: { type: "string" } },
        from_tz: { type: "string" },
        to_tz: { type: "string" },
      },
      required: ["times", "to_tz"],
    },
  },
  {
    name: "cal_recurring_expand",
    description:
      "Expand an RRULE into concrete occurrences in a window.",
    inputSchema: {
      type: "object",
      properties: {
        rrule: { type: "string" },
        dtstart: { type: "string" },
        window_start: { type: "string" },
        window_end: { type: "string" },
        tz: { type: "string" },
        max_occurrences: { type: "integer", default: 500 },
      },
      required: ["rrule", "dtstart", "window_start", "window_end"],
    },
  },
  {
    name: "cal_next_occurrence",
    description:
      "Return the next occurrence of an RRULE after a given reference time.",
    inputSchema: {
      type: "object",
      properties: {
        rrule: { type: "string" },
        dtstart: { type: "string" },
        after: { type: "string", description: "Reference time; defaults to now." },
        tz: { type: "string" },
      },
      required: ["rrule", "dtstart"],
    },
  },
  {
    name: "cal_delete_calendar",
    description: "Remove a cached calendar and its events.",
    inputSchema: {
      type: "object",
      properties: { calendar_id: { type: "string" } },
      required: ["calendar_id"],
    },
  },
];

// ------------------------- dispatchers ------------------------------

async function handleIngest(args) {
  const id = argText(args.calendar_id).trim();
  const label = argText(args.label).trim();
  if (!id) throw new Error("calendar_id required");
  if (!label) throw new Error("label required");
  let text = argText(args.ics_text);
  let etag = null;
  let source = "inline";
  if (!text && args.ics_url) {
    const fetched = await fetchICS(args.ics_url);
    text = fetched.text;
    etag = fetched.etag;
    source = argText(args.ics_url);
  }
  if (!text) throw new Error("provide ics_text or ics_url");
  const count = upsertCalendar({ id, label, source, raw: text, etag });
  return ok({ calendar_id: id, event_count: count, source });
}

function handleListCalendars() {
  const rows = db.prepare(`
    SELECT c.id, c.label, c.source, c.fetched_at, c.etag,
      (SELECT COUNT(*) FROM events e WHERE e.calendar_id = c.id) AS event_count
    FROM calendars c ORDER BY c.label
  `).all();
  return ok({ calendars: rows });
}

function loadEventsForCalendar(calendarId, startMs, endMs) {
  const rows = db.prepare(`
    SELECT uid, summary, description, location, tz, dtstart, dtend, rrule, is_recurring
    FROM events WHERE calendar_id = ?
      AND (is_recurring = 1 OR (dtend > ? AND dtstart < ?))
  `).all(calendarId, startMs, endMs);
  const out = [];
  for (const r of rows) {
    const occs = eventOccurrences(r, startMs, endMs);
    for (const o of occs) out.push(o);
  }
  return out;
}

function handleListEvents(args) {
  const id = argText(args.calendar_id).trim();
  const tz = argText(args.tz) || "UTC";
  const startMs = toMs(args.start, tz);
  const endMs = toMs(args.end, tz);
  if (endMs <= startMs) throw new Error("end must be after start");
  const events = loadEventsForCalendar(id, startMs, endMs)
    .sort((a, b) => a.start - b.start)
    .map((e) => ({
      uid: e.uid,
      summary: e.summary,
      start: fromMs(e.start, tz),
      end: fromMs(e.end, tz),
    }));
  return ok({ calendar_id: id, count: events.length, events });
}

function busyIntervalsForCalendars(calendarIds, startMs, endMs) {
  const sets = [];
  for (const id of calendarIds) {
    const evs = loadEventsForCalendar(id, startMs, endMs);
    const busy = evs.map((e) => ({ start: e.start, end: e.end }));
    sets.push(busy);
  }
  return sets;
}

function handleFindAvailability(args) {
  const tz = argText(args.tz) || "UTC";
  const startMs = toMs(args.start, tz);
  const endMs = toMs(args.end, tz);
  if (endMs <= startMs) throw new Error("end must be after start");
  const duration = Number(args.duration_mins);
  if (!Number.isFinite(duration) || duration < 5) {
    throw new Error("duration_mins must be >= 5");
  }
  const step = Number(args.step_mins ?? 15);
  const cals = args.calendar_ids || [];
  if (!Array.isArray(cals) || cals.length === 0) {
    throw new Error("calendar_ids must be non-empty");
  }
  const busySets = busyIntervalsForCalendars(cals, startMs, endMs);
  const freeSets = busySets.map((b) => invertBusy(b, startMs, endMs));
  let common = intersectFree(freeSets);
  if (args.working_hours) {
    const wh = {
      startHour: Number(args.working_hours.start_hour ?? 9),
      endHour: Number(args.working_hours.end_hour ?? 17),
      weekdaysOnly: Boolean(args.working_hours.weekdays_only ?? true),
    };
    common = clampToWorkingHours(common, wh, tz);
  }
  const slots = slotsInIntervals(common, duration, step);
  const max = Number(args.max_results ?? 25);
  const trimmed = slots.slice(0, max).map((s) => ({
    start: fromMs(s.start, tz),
    end: fromMs(s.end, tz),
  }));
  return ok({
    duration_mins: duration,
    tz,
    total_slots: slots.length,
    slots: trimmed,
  });
}

function handleProposeTimes(args) {
  const tz = argText(args.tz) || "UTC";
  const startMs = toMs(args.start, tz);
  const endMs = toMs(args.end, tz);
  const duration = Number(args.duration_mins);
  const pref = argText(args.preference) || "earliest";
  const topN = Number(args.top_n ?? 5);
  const cals = args.calendar_ids || [];
  const busySets = busyIntervalsForCalendars(cals, startMs, endMs);
  const freeSets = busySets.map((b) => invertBusy(b, startMs, endMs));
  let common = intersectFree(freeSets);
  if (args.working_hours) {
    common = clampToWorkingHours(
      common,
      {
        startHour: Number(args.working_hours.start_hour ?? 9),
        endHour: Number(args.working_hours.end_hour ?? 17),
        weekdaysOnly: Boolean(args.working_hours.weekdays_only ?? true),
      },
      tz
    );
  }
  const slots = slotsInIntervals(common, duration, 15);
  const scored = slots.map((s) => {
    const local = DateTime.fromMillis(s.start, { zone: tz });
    const hour = local.hour + local.minute / 60;
    let score = 0;
    if (pref === "earliest") {
      score = -s.start;
    } else if (pref === "midday") {
      score = -Math.abs(hour - 13);
    } else if (pref === "avoid_edges") {
      score = -Math.abs(hour - 11) - Math.abs(hour - 15) * 0.5;
    } else if (pref === "spread_days") {
      score = local.ordinal * 10 - hour;
    }
    return { slot: s, score };
  });
  scored.sort((a, b) => b.score - a.score);
  const out = [];
  const seenDays = new Set();
  for (const item of scored) {
    const dayKey = DateTime.fromMillis(item.slot.start, { zone: tz }).toISODate();
    if (pref === "spread_days" && seenDays.has(dayKey)) continue;
    seenDays.add(dayKey);
    out.push({
      start: fromMs(item.slot.start, tz),
      end: fromMs(item.slot.end, tz),
    });
    if (out.length >= topN) break;
  }
  return ok({ preference: pref, tz, proposals: out });
}

function handleConflictCheck(args) {
  const tz = argText(args.tz) || "UTC";
  const startMs = toMs(args.start, tz);
  const endMs = toMs(args.end, tz);
  const cals = args.calendar_ids || [];
  const conflicts = [];
  for (const id of cals) {
    const evs = loadEventsForCalendar(id, startMs, endMs);
    for (const e of evs) {
      if (e.start < endMs && e.end > startMs) {
        conflicts.push({
          calendar_id: id,
          uid: e.uid,
          summary: e.summary,
          start: fromMs(e.start, tz),
          end: fromMs(e.end, tz),
        });
      }
    }
  }
  return ok({ conflict: conflicts.length > 0, conflicts });
}

function handleCreateEvent(args) {
  const tz = argText(args.tz) || "UTC";
  const startMs = toMs(args.start, tz);
  const endMs = toMs(args.end, tz);
  if (endMs <= startMs) throw new Error("end must be after start");
  const uid = genUID(`${args.summary}-${startMs}-${endMs}`);
  const vevent = buildVEvent({
    uid,
    summary: argText(args.summary),
    description: argText(args.description),
    location: argText(args.location),
    tz,
    dtstartMs: startMs,
    dtendMs: endMs,
    organizer: argText(args.organizer),
    attendees: args.attendees || [],
    rrule: argText(args.rrule) || null,
  });
  const body = (args.wrap_vcalendar ?? true) ? wrapVCalendar(vevent) : vevent;
  return ok({ uid, ics: body });
}

function handleTimezoneConvert(args) {
  const toTz = argText(args.to_tz);
  if (!toTz) throw new Error("to_tz required");
  const fromTz = argText(args.from_tz) || null;
  const times = Array.isArray(args.times) ? args.times : [];
  const converted = times.map((t) => {
    const dt = fromTz
      ? DateTime.fromISO(t, { zone: fromTz })
      : DateTime.fromISO(t);
    if (!dt.isValid) throw new Error(`invalid time: ${t}`);
    const to = dt.setZone(toTz);
    return {
      input: t,
      from_tz: fromTz || dt.zoneName,
      to_tz: toTz,
      iso: to.toISO({ suppressMilliseconds: true }),
      offset_mins: to.offset,
      dst: to.isInDST,
    };
  });
  return ok({ converted });
}

function handleRecurringExpand(args) {
  const tz = argText(args.tz) || "UTC";
  const dtstartMs = toMs(args.dtstart, tz);
  const winStart = toMs(args.window_start, tz);
  const winEnd = toMs(args.window_end, tz);
  const max = Number(args.max_occurrences ?? 500);
  const starts = expandRRule(args.rrule, dtstartMs, winStart, winEnd, tz);
  const occs = starts.slice(0, max).map((s) => fromMs(s, tz));
  return ok({ count: occs.length, occurrences: occs, truncated: starts.length > max });
}

function handleNextOccurrence(args) {
  const tz = argText(args.tz) || "UTC";
  const dtstartMs = toMs(args.dtstart, tz);
  const after = args.after ? toMs(args.after, tz) : Date.now();
  const rrString = argText(args.rrule);
  try {
    const rule = rrulestr(
      rrString.startsWith("RRULE:") ? rrString : `RRULE:${rrString}`,
      { dtstart: new Date(dtstartMs) }
    );
    const next = rule.after(new Date(after), true);
    if (!next) return ok({ next: null });
    return ok({ next: fromMs(next.getTime(), tz) });
  } catch (e) {
    throw new Error(`rrule parse failed: ${errText(e)}`);
  }
}

function handleDeleteCalendar(args) {
  const id = argText(args.calendar_id).trim();
  if (!id) throw new Error("calendar_id required");
  const info = db.prepare(`DELETE FROM calendars WHERE id = ?`).run(id);
  return ok({ deleted: info.changes > 0 });
}

// ------------------------- server ----------------------------------

const server = new Server(
  { name: "calendar-scheduling-mcp", version: "1.0.0" },
  { capabilities: { tools: {} } }
);

server.setRequestHandler(ListToolsRequestSchema, async () => ({ tools: TOOLS }));

server.setRequestHandler(CallToolRequestSchema, async (req) => {
  const { name, arguments: args } = req.params;
  try {
    switch (name) {
      case "cal_ingest_ics": return await handleIngest(args || {});
      case "cal_list_calendars": return handleListCalendars();
      case "cal_list_events": return handleListEvents(args || {});
      case "cal_find_availability": return handleFindAvailability(args || {});
      case "cal_propose_times": return handleProposeTimes(args || {});
      case "cal_conflict_check": return handleConflictCheck(args || {});
      case "cal_create_event": return handleCreateEvent(args || {});
      case "cal_timezone_convert": return handleTimezoneConvert(args || {});
      case "cal_recurring_expand": return handleRecurringExpand(args || {});
      case "cal_next_occurrence": return handleNextOccurrence(args || {});
      case "cal_delete_calendar": return handleDeleteCalendar(args || {});
      default: return fail(`unknown tool: ${name}`);
    }
  } catch (e) {
    return fail(errText(e));
  }
});

const transport = new StdioServerTransport();
await server.connect(transport);
