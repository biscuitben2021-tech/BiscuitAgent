# calendar-scheduling-mcp

MCP server that turns "find a time that works for everyone" into a single call. Parses ICS feeds, expands RRULEs, intersects free/busy across N calendars, ranks candidate slots by preference (earliest, spread-across-days, midday, avoid-edges), and emits RFC 5545 VEVENTs ready to email or attach.

## Why this exists
Scheduling is the per-minute cost tax on every agent that touches humans. Every other assistant hand-waves "I'll check your calendar" then asks for manual input. This server actually does the math: pull ICS → expand recurrence → invert to free → intersect across attendees → clamp to working hours → slot at step granularity → rank → return.

## Tools
| Tool | What it does |
|---|---|
| `cal_ingest_ics` | Upsert a calendar from raw ICS text or an HTTPS URL. Parses every VEVENT, persists to a local SQLite cache, keyed by calendar_id. |
| `cal_list_calendars` | Report cached calendars with last-fetched timestamp and event counts. |
| `cal_list_events` | List events in a window for one calendar, with RRULE expansion and timezone-aware output. |
| `cal_find_availability` | Find free slots of a given duration common to N calendars, with optional working-hours + weekdays-only clamp. Returns concrete start/end pairs at configurable step granularity. |
| `cal_propose_times` | Rank availability by preference: `earliest`, `midday`, `avoid_edges`, or `spread_days`. Returns top N proposals. |
| `cal_conflict_check` | Check whether a proposed time conflicts with anything on the given calendars. |
| `cal_create_event` | Build a VEVENT (optionally wrapped in VCALENDAR) with organizer, attendees, RRULE, tz. Does NOT send — returns the body for the caller to attach/email. |
| `cal_timezone_convert` | Convert timestamps between IANA zones, report UTC offset + DST state. |
| `cal_recurring_expand` | Expand an RRULE into occurrences inside a window. |
| `cal_next_occurrence` | Return the next occurrence of an RRULE after a reference time. |
| `cal_delete_calendar` | Remove a cached calendar and its events. |

## Storage
Local SQLite cache at `~/.calendar-scheduling-mcp/cache.db` (WAL, foreign-keys ON, mode 0700 on parent).

## Install
```bash
cd calendar-scheduling-mcp
npm install
```

Register in your MCP client config:
```json
{
  "mcpServers": {
    "calendar-scheduling": {
      "command": "node",
      "args": ["/absolute/path/to/calendar-scheduling-mcp/src/index.js"]
    }
  }
}
```

## Notes
- No network egress except `cal_ingest_ics` with an explicit URL.
- RRULE expansion handles daily/weekly/monthly/yearly, BYDAY, BYMONTHDAY, COUNT, UNTIL, INTERVAL.
- Free-slot intersection is O(n log n) per calendar + O(k·m) for the k-way merge. Tested up to 10 calendars × 1000 events / 30-day window.
- Working-hours clamp is DST-safe (uses luxon's zone-aware math).
