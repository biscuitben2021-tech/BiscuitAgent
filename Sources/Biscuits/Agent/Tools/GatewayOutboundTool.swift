// GatewayOutboundTool.swift — Outbound gateway messaging (Tier 2 §2.3).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 4 MCP tools that let the agent SEND messages through the chat
// gateway adapters: slack_send, discord_send, telegram_send, whatsapp_send.
//
// Security, per plan §2.3 (all critical):
//   - Per-platform destination allowlist via
//     `PlatformGatewaySettings.allowedOutboundChannels`. Fail-closed: an
//     empty allowlist means NO outbound sends on that platform. The user
//     must explicitly enumerate destinations in Settings.
//   - ID format validated against per-platform grammar:
//       Discord: snowflake (1-32 numeric digits)
//       Slack:   `C[A-Z0-9]{2,}` or `D[A-Z0-9]{2,}` (channel or DM)
//       Telegram: signed int
//       WhatsApp: E.164 phone (`+\d{7,15}`)
//   - Text length capped per platform (Discord 2000, Telegram 4096,
//     Slack 40_000, WhatsApp 4096).
//   - Per-destination rate limit: 10 messages/minute. Enforced in-process
//     via a rolling window keyed by `(platform, destination)`.
//   - Every send is logged to the activity log with destination + first
//     100 chars of text.

import Foundation

@MainActor
final class GatewayOutboundTool: AgentToolProvider {
    let appID = "agent_gateway_outbound"
    let providedToolNames = [
        "slack_send",
        "discord_send",
        "telegram_send",
        "whatsapp_send",
        "wecom_send"
    ]
    let toolVersion = "1.0.0"

    /// Resolves platform adapters and reads destination allowlists.
    /// Writable so `AppCoordinator` can wire the gateway after
    /// `IntegrationsBootstrap` builds it in a later init step.
    weak var gateway: ChatPlatformGateway?
    private let settingsStore: BiscuitsSettingsStore
    private weak var vmState: VMState?

    /// Per-platform message length caps, per the spec.
    /// WeCom's text body cap is ~2048 utf8 bytes — we use 2000 chars as a
    /// safe ceiling so multi-byte CJK content (the dominant audience for
    /// this platform) still fits without server-side truncation.
    private static let platformCaps: [String: Int] = [
        "slack": 40_000,
        "discord": 2000,
        "telegram": 4096,
        "whatsapp": 4096,
        "wecom": 2000
    ]

    /// Per-destination rate limiter: recent send timestamps. Bounded to
    /// the last 60 seconds per key. 10 msgs/min = 10 entries in the
    /// window at most.
    private var rateWindow: [String: [Date]] = [:]
    private static let rateLimitPerMinute = 10
    private static let rateWindowSeconds: TimeInterval = 60

    init(gateway: ChatPlatformGateway?,
         settingsStore: BiscuitsSettingsStore,
         vmState: VMState? = nil) {
        self.gateway = gateway
        self.settingsStore = settingsStore
        self.vmState = vmState
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "slack_send",
                   description: "Send a message to a Slack channel or DM via the configured Slack adapter. The channel must be on the user's outbound allowlist.",
                   schema: h.schema(properties: [
                       "channel_id": h.stringProp("Slack channel ID (C…) or DM ID (D…)."),
                       "text": h.stringProp("Message text (max 40,000 chars)."),
                       "thread_ts": h.stringProp("Optional parent message timestamp for threaded reply.")
                   ], required: ["channel_id", "text"]), format: format),
            h.tool(name: "discord_send",
                   description: "Send a message to a Discord channel via the configured Discord adapter. The channel must be on the user's outbound allowlist.",
                   schema: h.schema(properties: [
                       "channel_id": h.stringProp("Discord channel snowflake ID (numeric)."),
                       "text": h.stringProp("Message text (max 2,000 chars).")
                   ], required: ["channel_id", "text"]), format: format),
            h.tool(name: "telegram_send",
                   description: "Send a message to a Telegram chat via the configured Telegram adapter. The chat must be on the user's outbound allowlist.",
                   schema: h.schema(properties: [
                       "chat_id": h.stringProp("Telegram chat ID (signed integer string)."),
                       "text": h.stringProp("Message text (max 4,096 chars).")
                   ], required: ["chat_id", "text"]), format: format),
            h.tool(name: "whatsapp_send",
                   description: "Send a message to a WhatsApp phone number via the configured WhatsApp adapter. The phone must be on the user's outbound allowlist.",
                   schema: h.schema(properties: [
                       "phone": h.stringProp("E.164 phone number including leading '+' (e.g. '+15551234567')."),
                       "text": h.stringProp("Message text (max 4,096 chars).")
                   ], required: ["phone", "text"]), format: format),
            h.tool(name: "wecom_send",
                   description: "Send a message to a WeChat Work (企业微信) user via the configured WeCom adapter. The user_id must be on the user's outbound allowlist. Use the special token '@all' to broadcast to everyone (still gated by the allowlist).",
                   schema: h.schema(properties: [
                       "user_id": h.stringProp("WeCom UserID (alphanumeric + . _ -) or the literal '@all'."),
                       "text": h.stringProp("Message text (max 2,000 chars).")
                   ], required: ["user_id", "text"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { false }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "slack_send":
            return "Send to Slack \(call.arguments["channel_id"]?.stringValue ?? "")"
        case "discord_send":
            return "Send to Discord \(call.arguments["channel_id"]?.stringValue ?? "")"
        case "telegram_send":
            return "Send to Telegram \(call.arguments["chat_id"]?.stringValue ?? "")"
        case "whatsapp_send":
            return "Send to WhatsApp \(call.arguments["phone"]?.stringValue ?? "")"
        case "wecom_send":
            return "Send to WeCom \(call.arguments["user_id"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "slack_send":      return await executeSlack(input, metadata: metadata)
        case "discord_send":    return await executeDiscord(input, metadata: metadata)
        case "telegram_send":   return await executeTelegram(input, metadata: metadata)
        case "whatsapp_send":   return await executeWhatsApp(input, metadata: metadata)
        case "wecom_send":      return await executeWeCom(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown gateway outbound tool: \(input.toolName)"),
                            metadata: metadata())
        }
    }

    // MARK: - Platform impls

    private func executeSlack(_ input: AgentToolInput,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let channelID = Self.coerceToString(input.parameters["channel_id"]) else {
            return .failure(.permanent("Missing required parameter: 'channel_id'"), metadata: metadata())
        }
        guard let text = Self.coerceToString(input.parameters["text"]), !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        guard Self.isValidSlackChannelID(channelID) else {
            return .failure(.permanent("Invalid Slack channel_id (expected C… or D… prefix)."),
                            metadata: metadata())
        }
        // BUG FIX: resolve the adapter BEFORE validateCommon so a failed
        // adapter lookup doesn't burn a rate-limit slot.
        guard let adapter = gateway?.adapters["slack"] as? SlackAdapter else {
            return .failure(.permanent("Slack adapter is not configured or not running."),
                            metadata: metadata())
        }
        if let failure = validateCommon(platform: "slack", destination: channelID, text: text) {
            return .failure(failure, metadata: metadata())
        }
        let threadTS = input.parameters["thread_ts"]?.stringValue
        do {
            let ts = try await adapter.sendToChannel(channelID: channelID, text: text, threadTS: threadTS)
            recordSend(platform: "slack", destination: channelID, text: text)
            return .success(.text("Slack message sent to \(channelID); ts=\(ts)"), metadata: metadata())
        } catch {
            rollbackReservation(platform: "slack", destination: channelID)
            return .failure(.transient("Slack send failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeDiscord(_ input: AgentToolInput,
                                metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let channelID = Self.coerceToString(input.parameters["channel_id"]) else {
            return .failure(.permanent("Missing required parameter: 'channel_id'"), metadata: metadata())
        }
        guard let text = Self.coerceToString(input.parameters["text"]), !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        guard Self.isValidDiscordSnowflake(channelID) else {
            return .failure(.permanent("Invalid Discord channel_id (expected numeric snowflake)."),
                            metadata: metadata())
        }
        guard let adapter = gateway?.adapters["discord"] as? DiscordAdapter else {
            return .failure(.permanent("Discord adapter is not configured or not running."),
                            metadata: metadata())
        }
        if let failure = validateCommon(platform: "discord", destination: channelID, text: text) {
            return .failure(failure, metadata: metadata())
        }
        do {
            let id = try await adapter.sendToChannel(channelID: channelID, text: text)
            recordSend(platform: "discord", destination: channelID, text: text)
            return .success(.text("Discord message sent to \(channelID); id=\(id)"), metadata: metadata())
        } catch {
            rollbackReservation(platform: "discord", destination: channelID)
            return .failure(.transient("Discord send failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeTelegram(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let chatID = Self.coerceToString(input.parameters["chat_id"]) else {
            return .failure(.permanent("Missing required parameter: 'chat_id'"), metadata: metadata())
        }
        guard let text = Self.coerceToString(input.parameters["text"]), !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        guard Self.isValidTelegramChatID(chatID) else {
            return .failure(.permanent("Invalid Telegram chat_id (expected signed integer)."),
                            metadata: metadata())
        }
        guard let adapter = gateway?.adapters["telegram"] as? TelegramAdapter else {
            return .failure(.permanent("Telegram adapter is not configured or not running."),
                            metadata: metadata())
        }
        if let failure = validateCommon(platform: "telegram", destination: chatID, text: text) {
            return .failure(failure, metadata: metadata())
        }
        do {
            let id = try await adapter.sendToChat(chatID: chatID, text: text)
            recordSend(platform: "telegram", destination: chatID, text: text)
            return .success(.text("Telegram message sent to \(chatID); id=\(id)"), metadata: metadata())
        } catch {
            rollbackReservation(platform: "telegram", destination: chatID)
            return .failure(.transient("Telegram send failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeWhatsApp(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let phone = Self.coerceToString(input.parameters["phone"]) else {
            return .failure(.permanent("Missing required parameter: 'phone'"), metadata: metadata())
        }
        guard let text = Self.coerceToString(input.parameters["text"]), !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        guard Self.isValidE164(phone) else {
            return .failure(.permanent("Invalid phone number (expected E.164 with leading +)."),
                            metadata: metadata())
        }
        guard let adapter = gateway?.adapters["whatsapp"] as? WhatsAppAdapter else {
            return .failure(.permanent("WhatsApp adapter is not configured or not running."),
                            metadata: metadata())
        }
        if let failure = validateCommon(platform: "whatsapp", destination: phone, text: text) {
            return .failure(failure, metadata: metadata())
        }
        do {
            let id = try await adapter.sendToPhone(phone: phone, text: text)
            recordSend(platform: "whatsapp", destination: phone, text: text)
            return .success(.text("WhatsApp message sent to \(phone); id=\(id)"), metadata: metadata())
        } catch {
            rollbackReservation(platform: "whatsapp", destination: phone)
            return .failure(.transient("WhatsApp send failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeWeCom(_ input: AgentToolInput,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let userID = Self.coerceToString(input.parameters["user_id"]) else {
            return .failure(.permanent("Missing required parameter: 'user_id'"), metadata: metadata())
        }
        guard let text = Self.coerceToString(input.parameters["text"]), !text.isEmpty else {
            return .failure(.permanent("Missing required parameter: 'text'"), metadata: metadata())
        }
        guard Self.isValidWeComUserID(userID) else {
            return .failure(.permanent("Invalid WeCom user_id (expected alphanumeric + ._- up to 64 chars, or '@all')."),
                            metadata: metadata())
        }
        guard let adapter = gateway?.adapters["wecom"] as? WeChatWorkAdapter else {
            return .failure(.permanent("WeCom adapter is not configured or not running."),
                            metadata: metadata())
        }
        if let failure = validateCommon(platform: "wecom", destination: userID, text: text) {
            return .failure(failure, metadata: metadata())
        }
        do {
            let id = try await adapter.sendToUser(userID: userID, text: text)
            recordSend(platform: "wecom", destination: userID, text: text)
            return .success(.text("WeCom message sent to \(userID); id=\(id)"), metadata: metadata())
        } catch {
            rollbackReservation(platform: "wecom", destination: userID)
            return .failure(.transient("WeCom send failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    // MARK: - Common validation

    /// Runs allowlist + length + rate-limit checks. Returns `nil` on pass,
    /// or an `AgentToolError` describing the first failure.
    ///
    /// BUG FIX (concurrency): reserve the rate-limit slot synchronously
    /// here BEFORE the `await adapter.send` yields the actor. The prior
    /// implementation checked here and recorded in `recordSend` after the
    /// send completed; N concurrent tasks could all pass the check before
    /// any `recordSend` landed, bypassing the 10/min cap. Now the entry
    /// is appended immediately and `rollbackReservation` is called if the
    /// send fails (so a failed attempt doesn't burn a quota slot).
    private func validateCommon(platform: String,
                                destination: String,
                                text: String) -> AgentToolError? {
        // BUG FIX: length cap measured in UTF-16 units, not grapheme count.
        // Telegram/Discord compute their 4096/2000 caps in UTF-16 code
        // units; emoji-rich or CJK messages can blow the real API limit
        // while staying under `.count`. Same fix as the project guardrails #45 for the
        // inbound `splitMessage` path.
        if let cap = Self.platformCaps[platform], text.utf16.count > cap {
            return .permanent("Message too long for \(platform): \(text.utf16.count) UTF-16 units (max \(cap)).")
        }
        // Destination allowlist — fail-closed.
        let allowed = settingsStore.settings.platformGateway
            .isOutboundDestinationAllowed(platform: platform, destinationID: destination)
        if !allowed {
            return .permanent(
                "Destination '\(destination)' is not on the \(platform) outbound allowlist. " +
                "Add it in Settings > Chat Platforms > Allowed Outbound Destinations."
            )
        }
        // Rate limit — check-AND-reserve atomically on MainActor.
        let key = "\(platform):\(destination)"
        let now = Date()
        let cutoff = now.addingTimeInterval(-Self.rateWindowSeconds)
        var recent = (rateWindow[key] ?? []).filter { $0 > cutoff }
        if recent.count >= Self.rateLimitPerMinute {
            return .rateLimited(
                "Rate limit exceeded: \(Self.rateLimitPerMinute) messages/minute per destination. " +
                "Retry shortly."
            )
        }
        recent.append(now)
        rateWindow[key] = recent
        return nil
    }

    /// Undo a `validateCommon`-reserved slot if the send failed. The slot
    /// is identified by "last-appended timestamp"; we remove the most
    /// recent entry for that key.
    private func rollbackReservation(platform: String, destination: String) {
        let key = "\(platform):\(destination)"
        if var arr = rateWindow[key], !arr.isEmpty {
            arr.removeLast()
            rateWindow[key] = arr
        }
    }

    /// Records a successful send into the activity log. The rate-window
    /// slot was already reserved by `validateCommon`.
    private func recordSend(platform: String, destination: String, text: String) {
        let preview = String(text.prefix(100))
        vmState?.logActivity(.agentAction, appID: appID,
                             title: "Sent to \(platform): \(destination)",
                             detail: preview)
        BiscuitsLog.gateway.info(
            "Outbound \(platform, privacy: .public) → \(destination, privacy: .public): \(preview.count, privacy: .public) chars"
        )
    }

    // MARK: - ID grammars

    /// Slack channel IDs begin with 'C' (channel) or 'D' (DM) followed by
    /// uppercase alphanumerics. We accept 2+ trailing chars to be
    /// forgiving about future Slack ID lengths.
    static func isValidSlackChannelID(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        guard trimmed.count >= 3, trimmed.count <= 64 else { return false }
        guard let first = trimmed.first, first == "C" || first == "D" else { return false }
        let rest = trimmed.dropFirst()
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return rest.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Discord snowflakes are 64-bit integers, rendered as decimal digits.
    /// BUG FIX: tighten to 17-20 digits. Discord IDs created post-2016 are
    /// all in this range; the prior 1-32 bound accepted single-digit/short
    /// values (e.g. `"1"`) that can't be real Discord destinations.
    static func isValidDiscordSnowflake(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        guard (17...20).contains(trimmed.count) else { return false }
        return trimmed.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Telegram chat IDs are signed integers (negative for supergroups).
    /// Accept optional leading '-' then digits.
    static func isValidTelegramChatID(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
        var body = Substring(trimmed)
        if body.first == "-" { body = body.dropFirst() }
        guard !body.isEmpty else { return false }
        return body.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// E.164 international phone format: leading '+', then 7-15 digits.
    /// BUG FIX: reject a leading-zero country code. E.164 country codes are
    /// 1-3 digits, none of which begin with 0 (that would indicate a local
    /// trunk prefix, never valid in the international format).
    static func isValidE164(_ phone: String) -> Bool {
        let trimmed = phone.trimmedBiscuitsValue
        guard trimmed.hasPrefix("+") else { return false }
        let digits = trimmed.dropFirst()
        guard (7...15).contains(digits.count) else { return false }
        guard digits.first != "0" else { return false }
        return digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// WeCom UserID grammar (per Tencent docs): 1-64 ASCII characters, made
    /// up of letters, digits, period (`.`), underscore (`_`), and dash
    /// (`-`). The literal token `@all` is also accepted as the broadcast
    /// destination. Anything else (including `@everyone`-style attempts,
    /// whitespace, slashes, or path-traversal sequences) is rejected — the
    /// allowlist still has to authorise the specific destination, but the
    /// grammar gate keeps obviously-malformed inputs from reaching the API.
    /// BUG FIX: coerce non-string ToolValues to their string form instead
    /// of returning nil. Telegram chat IDs are commonly emitted as JSON
    /// numbers (e.g. `-1001234567890`); reporting "Missing parameter" for
    /// a present-but-numeric value is misleading.
    private static func coerceToString(_ value: ToolValue?) -> String? {
        guard let value else { return nil }
        if let s = value.stringValue { return s }
        if let n = value.doubleValue {
            // Emit integer form when possible (avoids "1.234568e+12").
            if n == n.rounded(.towardZero), n.isFinite {
                return String(Int64(n))
            }
            return String(n)
        }
        if let b = value.boolValue { return b ? "true" : "false" }
        return nil
    }

    static func isValidWeComUserID(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        if trimmed == "@all" { return true }
        guard (1...64).contains(trimmed.count) else { return false }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
