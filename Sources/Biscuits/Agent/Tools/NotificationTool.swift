// NotificationTool.swift — Notification tool surface (Tier 1 §1.5 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 3 MCP tools: `notify_user`, `notify_list`, `notify_cancel`. Uses
// the UserNotifications framework directly. NOT a VMApp — the provider has
// no window. First delivery triggers the macOS notification permission
// prompt lazily (handled by `UNUserNotificationCenter.requestAuthorization`).
//
// Security and caps (plan §1.5):
//   - `title` capped at 256 chars, `body` at 2048 — macOS truncates anyway,
//     the cap just prevents wasted work.
//   - `deliver_at` clamped to [now, now + 30 days] so the agent can't
//     schedule notifications years out by accident.
//   - No action buttons in v1. A notification is a message, nothing more.
//
// Notes on permission level (§"First call confirm" in the plan): `notify_user`
// is `.confirm` in the permission matrix on every call. The plan mentions a
// session-scoped auto-downgrade ("first-call consent"), but implementing that
// requires a session state on the router which is out of scope here. The
// current design is strictly more conservative — user confirms each send.
// `notify_list` and `notify_cancel` are `.auto`.

import Foundation
import UserNotifications

@MainActor
final class NotificationTool: AgentToolProvider {
    let appID = "agent_notifications"
    let providedToolNames = ["notify_user", "notify_list", "notify_cancel"]
    let toolVersion = "1.0.0"

    /// Caps per plan §1.5.
    static let maxTitleChars = 256
    static let maxBodyChars = 2048
    static let maxDeliveryOffsetSeconds: TimeInterval = 30 * 24 * 60 * 60  // 30 days

    /// Tri-state authorization cache. Matches the approach in
    /// `LongRunningNotificationManager` — request lazily, cache the result,
    /// never spam the user on launch.
    private var authorizationGranted: Bool? = nil

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "notify_user",
                   description: "Post a macOS notification to the user. Use this to alert the user when a long-running task has completed or when you need their attention.",
                   schema: h.schema(properties: [
                       "title": h.stringProp("Title text (max 256 chars, truncated by macOS at ~60)."),
                       "body": h.stringProp("Body text (max 2048 chars, truncated by macOS at ~150)."),
                       "sound": h.boolProp("Play notification sound. Default: true."),
                       "deliver_at": h.stringProp("Optional ISO-8601 timestamp for future delivery. Clamped to now+30 days.")
                   ], required: ["title", "body"]), format: format),
            h.tool(name: "notify_list",
                   description: "List pending (scheduled but not yet delivered) notifications this agent has posted.",
                   schema: h.schema(properties: [:], required: []), format: format),
            h.tool(name: "notify_cancel",
                   description: "Cancel a pending notification by its identifier (from notify_list).",
                   schema: h.schema(properties: [
                       "id": h.stringProp("Notification identifier returned by notify_user.")
                   ], required: ["id"]), format: format)
        ]
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "notify_user":
            let title = call.arguments["title"]?.stringValue ?? ""
            return "Notify user: \(String(title.prefix(60)))"
        case "notify_list": return "List pending notifications"
        case "notify_cancel":
            let id = call.arguments["id"]?.stringValue ?? ""
            return "Cancel notification: \(id)"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["notify_list"].contains(toolName)
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "notify_user":     return await executeNotifyUser(input, metadata: metadata)
        case "notify_list":     return await executeNotifyList(metadata: metadata)
        case "notify_cancel":   return await executeNotifyCancel(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown notification tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool implementations

    private func executeNotifyUser(_ input: AgentToolInput,
                                   metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let rawTitle = input.parameters["title"]?.stringValue, !rawTitle.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'title'"), metadata: metadata())
        }
        guard let rawBody = input.parameters["body"]?.stringValue else {
            return .failure(.permanent("Missing required parameter: 'body'"), metadata: metadata())
        }
        let title = String(rawTitle.prefix(Self.maxTitleChars))
        let body = String(rawBody.prefix(Self.maxBodyChars))
        let playSound = input.parameters["sound"]?.boolValue ?? true

        // Optional deliver_at: parse ISO-8601, clamp to [now, now + 30 days].
        var trigger: UNNotificationTrigger? = nil
        if let deliverAtStr = input.parameters["deliver_at"]?.stringValue,
           !deliverAtStr.trimmingCharacters(in: .whitespaces).isEmpty {
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let parsed = fmt.date(from: deliverAtStr)
                ?? ISO8601DateFormatter().date(from: deliverAtStr)
            guard let date = parsed else {
                return .failure(.permanent("Invalid deliver_at — expected ISO-8601 (e.g. '2026-04-22T15:30:00Z')"),
                                metadata: metadata())
            }
            let now = Date()
            let earliest = now
            let latest = now.addingTimeInterval(Self.maxDeliveryOffsetSeconds)
            let clamped = min(max(date, earliest), latest)
            let delay = max(1, clamped.timeIntervalSinceNow)
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
        }

        let granted = await ensureAuthorization()
        guard granted else {
            return .failure(.permanent(
                "Notifications permission denied. Grant in System Settings > Notifications > Biscuits."
            ), metadata: metadata())
        }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if playSound { content.sound = .default }

        let identifier = UUID().uuidString
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            return .failure(.transient("Failed to deliver notification: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let when = trigger == nil ? "immediately" : "scheduled for \(input.parameters["deliver_at"]?.stringValue ?? "(later)")"
        return .success(.text("Notification \(identifier) \(when)."), metadata: metadata())
    }

    private func executeNotifyList(metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let pending = await UNUserNotificationCenter.current().pendingNotificationRequests()
        if pending.isEmpty {
            return .success(.text("No pending notifications."), metadata: metadata())
        }
        let lines = pending.map { req -> String in
            let when: String
            if let timed = req.trigger as? UNTimeIntervalNotificationTrigger {
                when = "in \(Int(timed.timeInterval))s"
            } else {
                when = "(no trigger)"
            }
            return "- \(req.identifier): \(req.content.title) (\(when))"
        }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    private func executeNotifyCancel(_ input: AgentToolInput,
                                     metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let id = input.parameters["id"]?.stringValue, !id.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'id'"), metadata: metadata())
        }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
        return .success(.text("Cancelled \(id)."), metadata: metadata())
    }

    // MARK: - Authorization

    private func ensureAuthorization() async -> Bool {
        if let cached = authorizationGranted { return cached }
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
            authorizationGranted = granted
            return granted
        } catch {
            authorizationGranted = false
            return false
        }
    }
}
