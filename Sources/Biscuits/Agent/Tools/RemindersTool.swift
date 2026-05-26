// RemindersTool.swift — Apple Reminders CRUD (Tier 2 §2.1 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 6 MCP tools backed by EventKit's EKEventStore in reminder mode.
// TCC prompts for Reminders access on first use. All write tools are
// .confirm; the two list tools are .auto (read-only).
//
// Security notes per the plan:
//   - `id` strings are validated against EventKit's identifier format
//     (UUID-like hyphen/alphanumeric, length-bound).
//   - `title` / `notes` are length-capped to avoid runaway blob writes.
//   - `.notDetermined` triggers the standard `requestAccess` prompt;
//     `.denied` returns an actionable error directing the user to
//     System Settings > Privacy & Security > Reminders.
//   - All operations run on the main actor. EKEventStore is thread-safe
//     but the access-request completion may hop threads, so we always
//     bridge back to @MainActor before touching published state.

import Foundation
import EventKit

@MainActor
final class RemindersTool: AgentToolProvider {
    let appID = "agent_reminders"
    let providedToolNames = [
        "reminders_list",
        "reminders_create",
        "reminders_update",
        "reminders_complete",
        "reminders_delete",
        "reminders_lists"
    ]
    let toolVersion = "1.0.0"

    /// Shared event store. EKEventStore is designed to be long-lived; the
    /// granted-access state is a process-wide flag so reusing the same
    /// store avoids a second prompt on subsequent calls.
    private let store = EKEventStore()

    /// Access-state cache (tri-state). Mirrors NotificationTool's pattern.
    private var accessGranted: Bool? = nil

    /// Caps per plan §2.1. EventKit will accept longer strings, but these
    /// are conservative limits that prevent a runaway agent from writing
    /// megabytes of notes.
    static let maxTitleChars = 1024
    static let maxNotesChars = 16_384

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "reminders_list",
                   description: "List reminders from Apple Reminders, optionally filtered by list name. Does not include completed reminders by default.",
                   schema: h.schema(properties: [
                       "list_name": h.stringProp("Optional list name to filter by. Omit to return reminders across all lists."),
                       "include_completed": h.boolProp("Include completed reminders. Default: false.")
                   ], required: []), format: format),
            h.tool(name: "reminders_lists",
                   description: "Enumerate the user's Reminders lists.",
                   schema: h.schema(properties: [:], required: []), format: format),
            h.tool(name: "reminders_create",
                   description: "Create a new reminder. Returns the new reminder's identifier.",
                   schema: h.schema(properties: [
                       "title": h.stringProp("Reminder title (required)."),
                       "notes": h.stringProp("Optional notes / description."),
                       "due_date": h.stringProp("Optional ISO-8601 due-date (e.g. '2026-04-30T09:00:00Z')."),
                       "list_name": h.stringProp("Optional list to add the reminder to. Defaults to the user's default list."),
                       "priority": h.intProp("Priority 0-9. 0 = none, 1 = high, 5 = medium, 9 = low (EventKit convention).")
                   ], required: ["title"]), format: format),
            h.tool(name: "reminders_update",
                   description: "Update a reminder by ID. Only specified fields are changed.",
                   schema: h.schema(properties: [
                       "id": h.stringProp("EventKit reminder identifier."),
                       "title": h.stringProp("New title."),
                       "notes": h.stringProp("New notes."),
                       "due_date": h.stringProp("New ISO-8601 due date (empty string to clear)."),
                       "priority": h.intProp("New priority (0-9).")
                   ], required: ["id"]), format: format),
            h.tool(name: "reminders_complete",
                   description: "Mark a reminder as completed.",
                   schema: h.schema(properties: [
                       "id": h.stringProp("EventKit reminder identifier.")
                   ], required: ["id"]), format: format),
            h.tool(name: "reminders_delete",
                   description: "Delete a reminder by ID.",
                   schema: h.schema(properties: [
                       "id": h.stringProp("EventKit reminder identifier.")
                   ], required: ["id"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["reminders_list", "reminders_lists"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "reminders_list":
            let list = call.arguments["list_name"]?.stringValue ?? "all lists"
            return "List reminders (\(list))"
        case "reminders_lists":
            return "List Reminders calendars"
        case "reminders_create":
            let title = call.arguments["title"]?.stringValue ?? ""
            return "Create reminder: \(String(title.prefix(40)))"
        case "reminders_update":
            let id = call.arguments["id"]?.stringValue ?? ""
            return "Update reminder: \(id)"
        case "reminders_complete":
            return "Complete reminder: \(call.arguments["id"]?.stringValue ?? "")"
        case "reminders_delete":
            return "Delete reminder: \(call.arguments["id"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        // Every tool call gates on Reminders access.
        guard await ensureAccess() else {
            return .failure(.permanent(
                "Reminders access was denied. Grant it in System Settings > Privacy & Security > Reminders."
            ), metadata: metadata())
        }

        switch input.toolName {
        case "reminders_list":      return await executeList(input, metadata: metadata)
        case "reminders_lists":     return await executeLists(metadata: metadata)
        case "reminders_create":    return await executeCreate(input, metadata: metadata)
        case "reminders_update":    return await executeUpdate(input, metadata: metadata)
        case "reminders_complete":  return await executeComplete(input, metadata: metadata)
        case "reminders_delete":    return await executeDelete(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown reminders tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Access

    /// Request Reminders access if not yet determined. Cached for the
    /// process lifetime.
    private func ensureAccess() async -> Bool {
        if let cached = accessGranted { return cached }

        let status = EKEventStore.authorizationStatus(for: .reminder)
        switch status {
        case .authorized, .fullAccess:
            accessGranted = true
            return true
        case .denied, .restricted:
            accessGranted = false
            return false
        case .notDetermined, .writeOnly:
            // .writeOnly was introduced in macOS 14 for Calendar but not
            // used for Reminders; treated as "prompt anyway".
            return await requestAccess()
        @unknown default:
            accessGranted = false
            return false
        }
    }

    private func requestAccess() async -> Bool {
        if #available(macOS 14.0, *) {
            do {
                let granted = try await store.requestFullAccessToReminders()
                accessGranted = granted
                return granted
            } catch {
                accessGranted = false
                return false
            }
        } else {
            // macOS 13 fallback: the pre-14 requestAccess API.
            return await withCheckedContinuation { continuation in
                store.requestAccess(to: .reminder) { [weak self] granted, _ in
                    Task { @MainActor in
                        self?.accessGranted = granted
                        continuation.resume(returning: granted)
                    }
                }
            }
        }
    }

    // MARK: - Tool impls

    private func executeLists(metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let calendars = store.calendars(for: .reminder)
        if calendars.isEmpty {
            return .success(.text("No Reminders lists available."), metadata: metadata())
        }
        let lines = calendars.map { "- \($0.title)" }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    private func executeList(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let listName = input.parameters["list_name"]?.stringValue
        let includeCompleted = input.parameters["include_completed"]?.boolValue ?? false

        var calendars: [EKCalendar] = store.calendars(for: .reminder)
        if let target = listName?.trimmedBiscuitsValue, !target.isEmpty {
            calendars = calendars.filter { $0.title == target }
            if calendars.isEmpty {
                return .failure(.notFound("No Reminders list named '\(target)'"), metadata: metadata())
            }
        }

        let predicate = store.predicateForReminders(in: calendars)
        let reminders: [EKReminder] = await withCheckedContinuation { cont in
            store.fetchReminders(matching: predicate) { cont.resume(returning: $0 ?? []) }
        }

        let filtered = includeCompleted ? reminders : reminders.filter { !$0.isCompleted }
        if filtered.isEmpty {
            return .success(.text("No reminders found."), metadata: metadata())
        }

        var lines: [String] = []
        let fmt = ISO8601DateFormatter()
        for r in filtered {
            var parts: [String] = []
            parts.append("- [\(r.calendarItemIdentifier)] \(r.title ?? "(untitled)")")
            if let notes = r.notes, !notes.isEmpty {
                parts.append("    notes: \(String(notes.prefix(200)))")
            }
            if let due = r.dueDateComponents?.date {
                parts.append("    due: \(fmt.string(from: due))")
            }
            if r.isCompleted { parts.append("    completed: true") }
            if r.priority != 0 { parts.append("    priority: \(r.priority)") }
            parts.append("    list: \(r.calendar.title)")
            lines.append(parts.joined(separator: "\n"))
        }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    private func executeCreate(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let rawTitle = input.parameters["title"]?.stringValue,
              !rawTitle.trimmedBiscuitsValue.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'title'"), metadata: metadata())
        }
        let title = String(rawTitle.prefix(Self.maxTitleChars))
        let notes = (input.parameters["notes"]?.stringValue).map { String($0.prefix(Self.maxNotesChars)) }

        // Target calendar.
        let calendars = store.calendars(for: .reminder)
        let listName = (input.parameters["list_name"]?.stringValue ?? "").trimmedBiscuitsValue
        let targetCalendar: EKCalendar?
        if !listName.isEmpty {
            targetCalendar = calendars.first { $0.title == listName }
            if targetCalendar == nil {
                return .failure(.notFound("No Reminders list named '\(listName)'"), metadata: metadata())
            }
        } else {
            targetCalendar = store.defaultCalendarForNewReminders() ?? calendars.first
        }
        guard let cal = targetCalendar else {
            return .failure(.permanent("No Reminders list available to write to."), metadata: metadata())
        }

        let reminder = EKReminder(eventStore: store)
        reminder.title = title
        reminder.notes = notes
        reminder.calendar = cal
        if let priority = input.parameters["priority"]?.intValue,
           (0...9).contains(priority) {
            reminder.priority = priority
        }
        if let dueStr = input.parameters["due_date"]?.stringValue,
           !dueStr.trimmedBiscuitsValue.isEmpty {
            if let date = Self.parseISO8601(dueStr) {
                // BUG FIX: include `.timeZone` in components and explicitly
                // set it. Without this, dueDateComponents has nil timeZone,
                // which EventKit treats as "floating" (fires at wall-clock
                // time in whatever zone the user is in). An ISO-8601 UTC
                // input like "2026-04-30T09:00:00Z" should fire at an
                // absolute moment, not drift with timezone changes.
                var comps = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute, .second, .timeZone], from: date
                )
                comps.timeZone = Calendar.current.timeZone
                reminder.dueDateComponents = comps
            } else {
                return .failure(.permanent("Invalid due_date — expected ISO-8601 (e.g. '2026-04-30T09:00:00Z')"),
                                metadata: metadata())
            }
        }
        do {
            try store.save(reminder, commit: true)
        } catch {
            return .failure(.transient("Failed to save reminder: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text("Created reminder '\(title)' with id \(reminder.calendarItemIdentifier)."),
                        metadata: metadata())
    }

    private func executeUpdate(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let id = input.parameters["id"]?.stringValue,
              Self.isValidCalendarItemID(id) else {
            return .failure(.permanent("Missing or invalid 'id'"), metadata: metadata())
        }
        guard let item = store.calendarItem(withIdentifier: id) as? EKReminder else {
            return .failure(.notFound("Reminder not found: \(id)"), metadata: metadata())
        }

        if let raw = input.parameters["title"]?.stringValue {
            item.title = String(raw.prefix(Self.maxTitleChars))
        }
        if let raw = input.parameters["notes"]?.stringValue {
            item.notes = String(raw.prefix(Self.maxNotesChars))
        }
        if let priority = input.parameters["priority"]?.intValue,
           (0...9).contains(priority) {
            item.priority = priority
        }
        if let dueStr = input.parameters["due_date"]?.stringValue {
            let trimmed = dueStr.trimmedBiscuitsValue
            if trimmed.isEmpty {
                item.dueDateComponents = nil
            } else if let date = Self.parseISO8601(trimmed) {
                var comps = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute, .second, .timeZone], from: date
                )
                comps.timeZone = Calendar.current.timeZone
                item.dueDateComponents = comps
            } else {
                return .failure(.permanent("Invalid due_date"), metadata: metadata())
            }
        }
        do {
            try store.save(item, commit: true)
        } catch {
            return .failure(.transient("Failed to update reminder: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text("Updated reminder \(id)."), metadata: metadata())
    }

    private func executeComplete(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let id = input.parameters["id"]?.stringValue,
              Self.isValidCalendarItemID(id) else {
            return .failure(.permanent("Missing or invalid 'id'"), metadata: metadata())
        }
        guard let item = store.calendarItem(withIdentifier: id) as? EKReminder else {
            return .failure(.notFound("Reminder not found: \(id)"), metadata: metadata())
        }
        item.isCompleted = true
        do {
            try store.save(item, commit: true)
        } catch {
            return .failure(.transient("Failed to complete reminder: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text("Completed reminder \(id)."), metadata: metadata())
    }

    private func executeDelete(_ input: AgentToolInput, metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let id = input.parameters["id"]?.stringValue,
              Self.isValidCalendarItemID(id) else {
            return .failure(.permanent("Missing or invalid 'id'"), metadata: metadata())
        }
        guard let item = store.calendarItem(withIdentifier: id) as? EKReminder else {
            return .failure(.notFound("Reminder not found: \(id)"), metadata: metadata())
        }
        do {
            try store.remove(item, commit: true)
        } catch {
            return .failure(.transient("Failed to delete reminder: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return .success(.text("Deleted reminder \(id)."), metadata: metadata())
    }

    // MARK: - Helpers

    /// EventKit calendar item identifiers are opaque strings; in practice
    /// they look like `"<UUID-ish>"` or `"<store>://x?cal=..."`. We accept
    /// anything 1-256 chars composed of URL-safe characters.
    /// BUG FIX: reject leading '-' / '/' / '.' so a forged identifier can't
    /// be interpreted as a flag or path downstream.
    static func isValidCalendarItemID(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        guard (1...256).contains(trimmed.count) else { return false }
        if trimmed.hasPrefix("-") || trimmed.hasPrefix("/") || trimmed.hasPrefix(".") {
            return false
        }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_:/.?&=%")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func parseISO8601(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        let plain = ISO8601DateFormatter()
        return plain.date(from: s)
    }
}
