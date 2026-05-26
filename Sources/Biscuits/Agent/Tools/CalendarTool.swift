import EventKit
import Foundation

@MainActor
final class CalendarToolProvider: ObservableObject, VMAppToolProvider {
    let appID = "calendar"
    var providedToolNames: [String] {
        ["calendar_list", "calendar_create", "calendar_update", "calendar_delete", "calendar_search"]
    }

    private let store = EKEventStore()
    private var hasAccess = false

    func requestAccess() async -> Bool {
        if hasAccess { return true }
        do {
            if #available(macOS 14.0, *) {
                hasAccess = try await store.requestFullAccessToEvents()
            } else {
                hasAccess = try await store.requestAccess(to: .event)
            }
        } catch {
            hasAccess = false
        }
        return hasAccess
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(
                name: "calendar_list",
                description: "List calendar events in a date range. Returns title, start, end, location, and notes.",
                schema: MCPToolHelper.schema(properties: [
                    "start": MCPToolHelper.stringProp("Start date in ISO 8601 format (e.g. 2025-01-15T09:00:00Z). Defaults to now."),
                    "end": MCPToolHelper.stringProp("End date in ISO 8601 format. Defaults to 7 days from now."),
                    "calendar": MCPToolHelper.stringProp("Calendar name to filter. Optional — lists all calendars if omitted.")
                ], required: []),
                format: format
            ),
            MCPToolHelper.tool(
                name: "calendar_create",
                description: "Create a new calendar event.",
                schema: MCPToolHelper.schema(properties: [
                    "title": MCPToolHelper.stringProp("Event title"),
                    "start": MCPToolHelper.stringProp("Start date/time in ISO 8601"),
                    "end": MCPToolHelper.stringProp("End date/time in ISO 8601"),
                    "notes": MCPToolHelper.stringProp("Event notes/description. Optional."),
                    "location": MCPToolHelper.stringProp("Event location. Optional."),
                    "calendar": MCPToolHelper.stringProp("Calendar name to add to. Optional — uses default calendar.")
                ], required: ["title", "start", "end"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "calendar_update",
                description: "Update an existing calendar event by event ID.",
                schema: MCPToolHelper.schema(properties: [
                    "eventID": MCPToolHelper.stringProp("The event identifier"),
                    "title": MCPToolHelper.stringProp("New title. Optional."),
                    "start": MCPToolHelper.stringProp("New start date/time in ISO 8601. Optional."),
                    "end": MCPToolHelper.stringProp("New end date/time in ISO 8601. Optional."),
                    "notes": MCPToolHelper.stringProp("New notes. Optional."),
                    "location": MCPToolHelper.stringProp("New location. Optional.")
                ], required: ["eventID"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "calendar_delete",
                description: "Delete a calendar event by event ID.",
                schema: MCPToolHelper.schema(properties: [
                    "eventID": MCPToolHelper.stringProp("The event identifier to delete")
                ], required: ["eventID"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "calendar_search",
                description: "Search calendar events by keyword.",
                schema: MCPToolHelper.schema(properties: [
                    "query": MCPToolHelper.stringProp("Search query to match against event titles and notes"),
                    "days": MCPToolHelper.intProp("Number of days to search (past and future). Default: 30")
                ], required: ["query"]),
                format: format
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["calendar_list", "calendar_search"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "calendar_list": return "Listing calendar events"
        case "calendar_create": return "Creating calendar event"
        case "calendar_update": return "Updating calendar event"
        case "calendar_delete": return "Deleting calendar event"
        case "calendar_search": return "Searching calendar"
        default: return call.name
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        guard await requestAccess() else {
            return ToolResultPayload(toolCallID: call.id, content: "Calendar access denied. Please grant Biscuits access to Calendar in System Settings > Privacy & Security > Calendars.", isError: true)
        }

        switch call.name {
        case "calendar_list": return executeList(call)
        case "calendar_create": return executeCreate(call)
        case "calendar_update": return executeUpdate(call)
        case "calendar_delete": return executeDelete(call)
        case "calendar_search": return executeSearch(call)
        default:
            return ToolResultPayload(toolCallID: call.id, content: "Unknown tool: \(call.name)", isError: true)
        }
    }

    // MARK: - List

    private func executeList(_ call: ToolCall) -> ToolResultPayload {
        let iso = ISO8601DateFormatter()
        let startDate = call.arguments["start"]?.stringValue.flatMap { iso.date(from: $0) } ?? Date()
        let endDate = call.arguments["end"]?.stringValue.flatMap { iso.date(from: $0) } ?? startDate.addingTimeInterval(7 * 86400)
        let calName = call.arguments["calendar"]?.stringValue

        // EventKit raises NSInvalidArgumentException when end < start,
        // which Swift cannot catch. Guard explicitly.
        guard endDate >= startDate else {
            return ToolResultPayload(toolCallID: call.id, content: "Invalid date range: end date must be on or after start date.", isError: true)
        }

        let predicate = store.predicateForEvents(withStart: startDate, end: endDate, calendars: nil)
        var events = store.events(matching: predicate)

        if let calName {
            events = events.filter { $0.calendar.title.localizedCaseInsensitiveContains(calName) }
        }

        if events.isEmpty {
            return ToolResultPayload(toolCallID: call.id, content: "No events found in the given range.")
        }

        let df = DateFormatter()
        df.dateStyle = .medium; df.timeStyle = .short

        let listing = events.prefix(50).map { e in
            var line = "- \(e.title ?? "Untitled") | \(df.string(from: e.startDate)) — \(df.string(from: e.endDate))"
            if let loc = e.location, !loc.isEmpty { line += " | \(loc)" }
            line += " | id: \(e.eventIdentifier ?? "?")"
            return line
        }.joined(separator: "\n")

        return ToolResultPayload(toolCallID: call.id, content: "Events (\(events.count)):\n\(listing)")
    }

    // MARK: - Create

    private func executeCreate(_ call: ToolCall) -> ToolResultPayload {
        guard let title = call.arguments["title"]?.stringValue,
              let startStr = call.arguments["start"]?.stringValue,
              let endStr = call.arguments["end"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required arguments: title, start, end", isError: true)
        }

        let iso = ISO8601DateFormatter()
        guard let start = iso.date(from: startStr), let end = iso.date(from: endStr) else {
            return ToolResultPayload(toolCallID: call.id, content: "Invalid date format. Use ISO 8601 (e.g. 2025-01-15T09:00:00Z)", isError: true)
        }

        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = start
        event.endDate = end
        event.notes = call.arguments["notes"]?.stringValue
        event.location = call.arguments["location"]?.stringValue

        if let calName = call.arguments["calendar"]?.stringValue {
            event.calendar = store.calendars(for: .event).first { $0.title == calName } ?? store.defaultCalendarForNewEvents
        } else {
            event.calendar = store.defaultCalendarForNewEvents
        }

        do {
            try store.save(event, span: .thisEvent)
            return ToolResultPayload(toolCallID: call.id, content: "Event created: \(title) (id: \(event.eventIdentifier ?? "?"))")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to create event: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Update

    private func executeUpdate(_ call: ToolCall) -> ToolResultPayload {
        guard let eventID = call.arguments["eventID"]?.stringValue,
              let event = store.event(withIdentifier: eventID) else {
            return ToolResultPayload(toolCallID: call.id, content: "Event not found", isError: true)
        }

        let iso = ISO8601DateFormatter()
        if let t = call.arguments["title"]?.stringValue { event.title = t }
        if let s = call.arguments["start"]?.stringValue, let d = iso.date(from: s) { event.startDate = d }
        if let e = call.arguments["end"]?.stringValue, let d = iso.date(from: e) { event.endDate = d }
        if let n = call.arguments["notes"]?.stringValue { event.notes = n }
        if let l = call.arguments["location"]?.stringValue { event.location = l }

        do {
            try store.save(event, span: .thisEvent)
            return ToolResultPayload(toolCallID: call.id, content: "Event updated: \(event.title ?? "Untitled")")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to update: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Delete

    private func executeDelete(_ call: ToolCall) -> ToolResultPayload {
        guard let eventID = call.arguments["eventID"]?.stringValue,
              let event = store.event(withIdentifier: eventID) else {
            return ToolResultPayload(toolCallID: call.id, content: "Event not found", isError: true)
        }

        do {
            try store.remove(event, span: .thisEvent)
            return ToolResultPayload(toolCallID: call.id, content: "Event deleted.")
        } catch {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to delete: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Search

    private func executeSearch(_ call: ToolCall) -> ToolResultPayload {
        guard let query = call.arguments["query"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'query' argument", isError: true)
        }

        // BUG FIX: clamp `days` in the floating-point domain BEFORE
        // converting to Int to avoid a fatal trap on out-of-range Double
        // values (e.g. 1e20). `ToolValue.intValue` uses `Int(Double)` which
        // traps on NaN, Inf, and values outside Int.min...Int.max.
        let rawDaysDouble = call.arguments["days"]?.doubleValue ?? 30
        let days = Int(max(1, min(rawDaysDouble, 365)))
        let start = Date().addingTimeInterval(Double(-days) * 86400)
        let end = Date().addingTimeInterval(Double(days) * 86400)

        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate).filter { event in
            (event.title ?? "").localizedCaseInsensitiveContains(query) ||
            (event.notes ?? "").localizedCaseInsensitiveContains(query) ||
            (event.location ?? "").localizedCaseInsensitiveContains(query)
        }

        if events.isEmpty {
            return ToolResultPayload(toolCallID: call.id, content: "No events matching '\(query)'.")
        }

        let df = DateFormatter()
        df.dateStyle = .medium; df.timeStyle = .short

        let listing = events.prefix(30).map { e in
            "- \(e.title ?? "Untitled") | \(df.string(from: e.startDate)) | id: \(e.eventIdentifier ?? "?")"
        }.joined(separator: "\n")

        return ToolResultPayload(toolCallID: call.id, content: "Results (\(events.count)):\n\(listing)")
    }
}
