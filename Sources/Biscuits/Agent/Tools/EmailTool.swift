import Foundation

/// Email account configuration
struct EmailAccountConfig: Codable, Equatable {
    var imapHost: String = ""
    var imapPort: Int = 993
    var smtpHost: String = ""
    var smtpPort: Int = 587
    var username: String = ""
    var useTLS: Bool = true
    var isConfigured: Bool { !imapHost.isEmpty && !smtpHost.isEmpty && !username.isEmpty }
}

@MainActor
final class EmailToolProvider: ObservableObject, VMAppToolProvider {
    let appID = "email"
    var providedToolNames: [String] {
        ["email_list", "email_read", "email_send", "email_search", "email_reply", "email_folders"]
    }

    private(set) var config: EmailAccountConfig
    private let settingsStore: BiscuitsSettingsStore

    init(settingsStore: BiscuitsSettingsStore, config: EmailAccountConfig = EmailAccountConfig()) {
        self.settingsStore = settingsStore
        self.config = config
    }

    func updateConfig(_ config: EmailAccountConfig) {
        self.config = config
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(
                name: "email_list",
                description: "List recent emails from a mailbox folder. Returns subject, sender, date, and message sequence number.",
                schema: MCPToolHelper.schema(properties: [
                    "folder": MCPToolHelper.stringProp("Mailbox folder. Default: INBOX"),
                    "limit": MCPToolHelper.intProp("Max number of emails to return. Default: 20")
                ], required: []),
                format: format
            ),
            MCPToolHelper.tool(
                name: "email_read",
                description: "Read the full body text of an email by its sequence number.",
                schema: MCPToolHelper.schema(properties: [
                    "messageSeq": MCPToolHelper.stringProp("Message sequence number from email_list"),
                    "folder": MCPToolHelper.stringProp("Mailbox folder. Default: INBOX")
                ], required: ["messageSeq"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "email_send",
                description: "Send an email.",
                schema: MCPToolHelper.schema(properties: [
                    "to": MCPToolHelper.stringProp("Recipient email address (comma-separated for multiple)"),
                    "subject": MCPToolHelper.stringProp("Email subject line"),
                    "body": MCPToolHelper.stringProp("Email body text"),
                    "cc": MCPToolHelper.stringProp("CC recipients (comma-separated). Optional."),
                    "bcc": MCPToolHelper.stringProp("BCC recipients (comma-separated). Optional.")
                ], required: ["to", "subject", "body"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "email_search",
                description: "Search emails by criteria.",
                schema: MCPToolHelper.schema(properties: [
                    "query": MCPToolHelper.stringProp("Search text to match in subject or body"),
                    "folder": MCPToolHelper.stringProp("Mailbox folder to search. Default: INBOX")
                ], required: ["query"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "email_reply",
                description: "Reply to an email by its sequence number.",
                schema: MCPToolHelper.schema(properties: [
                    "messageSeq": MCPToolHelper.stringProp("Message sequence number to reply to"),
                    "body": MCPToolHelper.stringProp("Reply body text"),
                    "folder": MCPToolHelper.stringProp("Mailbox folder. Default: INBOX")
                ], required: ["messageSeq", "body"]),
                format: format
            ),
            MCPToolHelper.tool(
                name: "email_folders",
                description: "List all mailbox folders.",
                schema: MCPToolHelper.schema(properties: [:], required: []),
                format: format
            )
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["email_list", "email_read", "email_search", "email_folders"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "email_list": return "Listing emails"
        case "email_read": return "Reading email"
        case "email_send": return "Sending email"
        case "email_search": return "Searching emails"
        case "email_reply": return "Replying to email"
        case "email_folders": return "Listing folders"
        default: return call.name
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        guard config.isConfigured else {
            return ToolResultPayload(toolCallID: call.id, content: "Email not configured. Go to Settings > Email to add your account.", isError: true)
        }

        guard let password = KeychainHelper.shared.loadAPIKey(for: "email_\(config.username)"),
              !password.isEmpty else {
            return ToolResultPayload(toolCallID: call.id, content: "Email password not found in Keychain. Re-enter in Settings.", isError: true)
        }

        switch call.name {
        case "email_list": return await executeList(call, password: password)
        case "email_read": return await executeRead(call, password: password)
        case "email_send": return await executeSend(call, password: password)
        case "email_search": return await executeSearch(call, password: password)
        case "email_reply": return await executeReply(call, password: password)
        case "email_folders": return await executeFolders(call, password: password)
        default:
            return ToolResultPayload(toolCallID: call.id, content: "Unknown tool: \(call.name)", isError: true)
        }
    }

    // MARK: - IMAP Operations

    private func withIMAPClient<T>(_ password: String, folder: String = "INBOX", body: (IMAPClient) async throws -> T) async -> Result<T, Error> {
        let client = IMAPClient(host: config.imapHost, port: UInt16(config.imapPort), useTLS: config.useTLS)
        do {
            try await client.connect()
            try await client.login(username: config.username, password: password)
            _ = try await client.selectMailbox(folder)
            let result = try await body(client)
            await client.logout()
            return .success(result)
        } catch {
            await client.logout()
            return .failure(error)
        }
    }

    private func executeList(_ call: ToolCall, password: String) async -> ToolResultPayload {
        let folder = call.arguments["folder"]?.stringValue ?? "INBOX"
        let limit = call.arguments["limit"]?.intValue ?? 20

        let result = await withIMAPClient(password, folder: folder) { client in
            try await client.fetchHeaders(range: "1:\(limit)")
        }

        switch result {
        case .success(let raw):
            return ToolResultPayload(toolCallID: call.id, content: raw.prefix(4000).description)
        case .failure(let err):
            return ToolResultPayload(toolCallID: call.id, content: "IMAP error: \(err.localizedDescription)", isError: true)
        }
    }

    private func executeRead(_ call: ToolCall, password: String) async -> ToolResultPayload {
        guard let seq = call.arguments["messageSeq"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'messageSeq'", isError: true)
        }
        let folder = call.arguments["folder"]?.stringValue ?? "INBOX"

        let result = await withIMAPClient(password, folder: folder) { client in
            try await client.fetchBody(messageSeq: seq)
        }

        switch result {
        case .success(let raw):
            return ToolResultPayload(toolCallID: call.id, content: raw.prefix(8000).description)
        case .failure(let err):
            return ToolResultPayload(toolCallID: call.id, content: "IMAP error: \(err.localizedDescription)", isError: true)
        }
    }

    private func executeSearch(_ call: ToolCall, password: String) async -> ToolResultPayload {
        guard let query = call.arguments["query"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'query'", isError: true)
        }
        let folder = call.arguments["folder"]?.stringValue ?? "INBOX"

        let result = await withIMAPClient(password, folder: folder) { client in
            try await client.search(criteria: "TEXT \"\(query)\"")
        }

        switch result {
        case .success(let raw):
            return ToolResultPayload(toolCallID: call.id, content: raw.prefix(4000).description)
        case .failure(let err):
            return ToolResultPayload(toolCallID: call.id, content: "IMAP error: \(err.localizedDescription)", isError: true)
        }
    }

    private func executeFolders(_ call: ToolCall, password: String) async -> ToolResultPayload {
        let client = IMAPClient(host: config.imapHost, port: UInt16(config.imapPort), useTLS: config.useTLS)
        do {
            try await client.connect()
            try await client.login(username: config.username, password: password)
            let folders = try await client.listMailboxes()
            await client.logout()
            return ToolResultPayload(toolCallID: call.id, content: folders.prefix(4000).description)
        } catch {
            await client.logout()
            return ToolResultPayload(toolCallID: call.id, content: "IMAP error: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - SMTP Operations

    private func executeSend(_ call: ToolCall, password: String) async -> ToolResultPayload {
        guard let toStr = call.arguments["to"]?.stringValue,
              let subject = call.arguments["subject"]?.stringValue,
              let body = call.arguments["body"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing required: to, subject, body", isError: true)
        }

        let to = toStr.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let cc = (call.arguments["cc"]?.stringValue ?? "").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let bcc = (call.arguments["bcc"]?.stringValue ?? "").components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }

        // Outlook/Office365 requires STARTTLS on port 587, which NWConnection cannot
        // upgrade mid-stream. Route those hosts through curl, which handles STARTTLS natively.
        if isOutlookHost {
            do {
                try await sendViaOutlookCurl(
                    from: config.username, to: to, subject: subject,
                    body: body, cc: cc, bcc: bcc, password: password
                )
                return ToolResultPayload(toolCallID: call.id, content: "Email sent to \(to.joined(separator: ", "))")
            } catch {
                return ToolResultPayload(toolCallID: call.id, content: "Outlook send error: \(error.localizedDescription)", isError: true)
            }
        }

        let smtp = SMTPClient(host: config.smtpHost, port: UInt16(config.smtpPort), useTLS: config.useTLS)
        do {
            try await smtp.connect()
            try await smtp.ehlo()
            try await smtp.authLogin(username: config.username, password: password)
            try await smtp.sendEmail(from: config.username, to: to, subject: subject, body: body, cc: cc, bcc: bcc)
            await smtp.quit()
            return ToolResultPayload(toolCallID: call.id, content: "Email sent to \(to.joined(separator: ", "))")
        } catch {
            await smtp.quit()
            return ToolResultPayload(toolCallID: call.id, content: "SMTP error: \(error.localizedDescription)", isError: true)
        }
    }

    private func executeReply(_ call: ToolCall, password: String) async -> ToolResultPayload {
        guard let seq = call.arguments["messageSeq"]?.stringValue,
              let replyBody = call.arguments["body"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'messageSeq' or 'body'", isError: true)
        }

        // Fetch original to get sender address
        let folder = call.arguments["folder"]?.stringValue ?? "INBOX"
        let fetchResult = await withIMAPClient(password, folder: folder) { client in
            try await client.fetchHeaders(range: seq)
        }

        guard case .success(let headers) = fetchResult else {
            return ToolResultPayload(toolCallID: call.id, content: "Failed to fetch original message", isError: true)
        }

        // Extract sender from ENVELOPE (simplified — real implementation would parse ENVELOPE structure)
        let replyTo = extractEmailFromHeaders(headers) ?? "unknown@example.com"

        if config.smtpPort == 587 {
            return ToolResultPayload(toolCallID: call.id, content: "SMTP error: port 587 (STARTTLS) is not yet supported. Outlook/Office365 users — please switch to a provider that supports SMTPS on port 465 (Gmail, Yahoo, or iCloud) in Settings → Email Account.", isError: true)
        }
        let smtp = SMTPClient(host: config.smtpHost, port: UInt16(config.smtpPort), useTLS: config.useTLS)
        do {
            try await smtp.connect()
            try await smtp.ehlo()
            try await smtp.authLogin(username: config.username, password: password)
            try await smtp.sendEmail(from: config.username, to: [replyTo], subject: "Re: (reply)", body: replyBody)
            await smtp.quit()
            return ToolResultPayload(toolCallID: call.id, content: "Reply sent to \(replyTo)")
        } catch {
            await smtp.quit()
            return ToolResultPayload(toolCallID: call.id, content: "SMTP error: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Outlook / STARTTLS support via curl

    /// True when the configured SMTP host is an Outlook or Office 365 server.
    /// These require STARTTLS on port 587, which NWConnection can't do mid-stream,
    /// so we delegate to /usr/bin/curl which handles it natively.
    private var isOutlookHost: Bool {
        let h = config.smtpHost.lowercased()
        return h.contains("outlook.com") || h.contains("office365.com") || h.contains("hotmail.com")
    }

    /// Send via `/usr/bin/curl` with `--ssl-reqd` (STARTTLS on 587).
    /// curl is bundled with every macOS release and transparently upgrades the
    /// plain TCP connection to TLS, which NWConnection cannot do after connect time.
    private func sendViaOutlookCurl(
        from: String, to: [String], subject: String,
        body: String, cc: [String], bcc: [String], password: String
    ) async throws {
        // Build a minimal RFC 2822 message
        var message = "From: \(from)\r\n"
        message += "To: \(to.joined(separator: ", "))\r\n"
        if !cc.isEmpty { message += "Cc: \(cc.joined(separator: ", "))\r\n" }
        message += "Subject: \(subject)\r\n"
        message += "MIME-Version: 1.0\r\n"
        message += "Content-Type: text/plain; charset=utf-8\r\n"
        message += "\r\n"
        message += body

        guard let messageData = message.data(using: .utf8) else {
            throw SMTPClient.SMTPError.sendFailed("Failed to encode message as UTF-8")
        }

        // Build curl arguments — reads message from stdin via "--upload-file -"
        var args = [
            "--url",   "smtp://\(config.smtpHost):\(config.smtpPort)",
            "--ssl-reqd",           // upgrades plain TCP → TLS (STARTTLS)
            "--user",  "\(from):\(password)",
            "--mail-from", from,
            "--upload-file", "-",   // message body from stdin
            "--silent",
            "--show-error"
        ]
        for recipient in to + cc + bcc {
            args += ["--mail-rcpt", recipient]
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = args

            let stdin  = Pipe()
            let stderr = Pipe()
            process.standardInput  = stdin
            process.standardOutput = Pipe()   // discard stdout
            process.standardError  = stderr

            // Drain stderr concurrently — if curl produces verbose errors and we wait until
            // termination to read, the stderr pipe buffer can fill up and curl blocks on write,
            // which means the process never exits and terminationHandler never fires (hang).
            // Cap at 8 KB so a runaway logger can't pin memory.
            let stderrBuffer = StderrBuffer()
            stderr.fileHandleForReading.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    return
                }
                stderrBuffer.append(chunk)
            }

            // terminationHandler fires exactly once — no double-resume risk
            process.terminationHandler = { proc in
                // Stop draining once the process has exited
                stderr.fileHandleForReading.readabilityHandler = nil
                if proc.terminationStatus == 0 {
                    cont.resume()
                } else {
                    let errMsg = stderrBuffer.string()
                    cont.resume(throwing: SMTPClient.SMTPError.sendFailed(errMsg.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }

            do {
                try process.run()
                // FileHandle.write can throw an NSException if the pipe is closed.
                // The terminationHandler will still fire and resume the continuation,
                // so we only resume here if process.run() itself fails.
                let writeHandle = stdin.fileHandleForWriting
                if #available(macOS 10.15.4, *) {
                    try writeHandle.write(contentsOf: messageData)
                } else {
                    writeHandle.write(messageData)
                }
                try? writeHandle.close()
            } catch {
                process.terminationHandler = nil
                cont.resume(throwing: error)
            }
        }
    }

    private func extractEmailFromHeaders(_ headers: String) -> String? {
        // Simple regex to find email in ENVELOPE response
        let pattern = #"<([^>]+@[^>]+)>"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: headers, range: NSRange(headers.startIndex..., in: headers)),
              let range = Range(match.range(at: 1), in: headers) else { return nil }
        return String(headers[range])
    }
}

/// Thread-safe bounded buffer used to drain stderr from the curl subprocess concurrently with
/// the process running, preventing pipe-fill hangs on verbose error output.
private final class StderrBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    private let cap = 8192

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        if data.count >= cap { return }
        let room = cap - data.count
        data.append(chunk.prefix(room))
    }

    func string() -> String {
        lock.lock(); defer { lock.unlock() }
        return String(data: data, encoding: .utf8) ?? "unknown error"
    }
}
