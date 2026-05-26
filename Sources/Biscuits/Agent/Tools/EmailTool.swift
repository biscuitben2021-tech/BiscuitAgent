import Foundation

/// Email account configuration.
///
/// BUG FIX (C2-5, CRITICAL): custom `init(from:)` protects against
/// `keyNotFound` when new fields are added. Without it, adding any non-Optional
/// field throws during `BiscuitsSettings` decode, triggers the corrupt-file
/// salvage path, and dumps users back into the first-run wizard.
struct EmailAccountConfig: Codable, Equatable {
    var imapHost: String = ""
    var imapPort: Int = 993
    var smtpHost: String = ""
    var smtpPort: Int = 587
    var username: String = ""
    var useTLS: Bool = true
    var isConfigured: Bool { !imapHost.isEmpty && !smtpHost.isEmpty && !username.isEmpty }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        imapHost = try c.decodeIfPresent(String.self, forKey: .imapHost) ?? ""
        imapPort = try c.decodeIfPresent(Int.self, forKey: .imapPort) ?? 993
        smtpHost = try c.decodeIfPresent(String.self, forKey: .smtpHost) ?? ""
        smtpPort = try c.decodeIfPresent(Int.self, forKey: .smtpPort) ?? 587
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        useTLS = try c.decodeIfPresent(Bool.self, forKey: .useTLS) ?? true
    }

    init(
        imapHost: String = "",
        imapPort: Int = 993,
        smtpHost: String = "",
        smtpPort: Int = 587,
        username: String = "",
        useTLS: Bool = true
    ) {
        self.imapHost = imapHost
        self.imapPort = imapPort
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
        self.username = username
        self.useTLS = useTLS
    }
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

    /// BUG FIX (MEDIUM #9): truncate by UTF-8 byte count, not grapheme
    /// clusters. `String.prefix(N)` counts graphemes — a Japanese or RTL
    /// IMAP response can be 4× the intended cap once it lands in
    /// `ToolResultPayload.content`. Mirrors the SSHTool / DockerTool /
    /// ShortcutsTool byte-cap idiom.
    private static func capByBytes(_ s: String, _ cap: Int) -> String {
        guard s.utf8.count > cap else { return s }
        let idx = s.utf8.index(s.utf8.startIndex, offsetBy: cap, limitedBy: s.utf8.endIndex) ?? s.utf8.endIndex
        let head = String(s.utf8[s.utf8.startIndex..<idx]) ?? String(s.prefix(cap / 4))
        return head + "\n[truncated]"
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

        guard let password = CredentialStore.shared.loadAPIKey(for: "email_\(config.username)"),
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
        // BUG FIX: `UInt16(Int)` traps on out-of-range. The user-supplied
        // imapPort is loaded straight from settings/JSON without bounds
        // checking; clamp into the valid 1…65535 range so a bad value
        // (negative / above 65535) returns an explicit failure instead of
        // crashing the process.
        guard let imapPort = UInt16(exactly: config.imapPort), imapPort > 0 else {
            return .failure(NSError(domain: "EmailTool", code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: "Invalid IMAP port \(config.imapPort) (must be 1..65535)."]))
        }
        let client = IMAPClient(host: config.imapHost, port: imapPort, useTLS: config.useTLS)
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
        // Clamp in floating-point domain before converting to Int to avoid
        // a fatal trap on out-of-range Double values (Int(Double) traps on
        // NaN, Inf, and values outside Int.min...Int.max).
        let rawLimit = call.arguments["limit"]?.doubleValue ?? 20
        let limit = Int(max(1, min(rawLimit.isFinite ? rawLimit : 20, 1000)))

        let result = await withIMAPClient(password, folder: folder) { client in
            try await client.fetchHeaders(range: "1:\(limit)")
        }

        switch result {
        case .success(let raw):
            return ToolResultPayload(toolCallID: call.id, content: Self.capByBytes(raw, 4000))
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
            return ToolResultPayload(toolCallID: call.id, content: Self.capByBytes(raw, 8000))
        case .failure(let err):
            return ToolResultPayload(toolCallID: call.id, content: "IMAP error: \(err.localizedDescription)", isError: true)
        }
    }

    private func executeSearch(_ call: ToolCall, password: String) async -> ToolResultPayload {
        guard let query = call.arguments["query"]?.stringValue else {
            return ToolResultPayload(toolCallID: call.id, content: "Missing 'query'", isError: true)
        }
        let folder = call.arguments["folder"]?.stringValue ?? "INBOX"

        // Reject CRLF injection immediately — a newline in the query would let
        // the caller inject arbitrary IMAP commands onto the server.
        if query.contains("\r") || query.contains("\n") {
            return ToolResultPayload(
                toolCallID: call.id,
                content: "IMAP error: query must not contain newline characters",
                isError: true
            )
        }

        // RFC 3501 astring: wrap query in quoted-string form with backslash
        // and double-quote escaped. Prevents broken-command / injection from
        // attacker-controlled text.
        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let result = await withIMAPClient(password, folder: folder) { client in
            try await client.search(criteria: "TEXT \"\(escaped)\"")
        }

        switch result {
        case .success(let raw):
            return ToolResultPayload(toolCallID: call.id, content: Self.capByBytes(raw, 4000))
        case .failure(let err):
            return ToolResultPayload(toolCallID: call.id, content: "IMAP error: \(err.localizedDescription)", isError: true)
        }
    }

    private func executeFolders(_ call: ToolCall, password: String) async -> ToolResultPayload {
        // BUG FIX: same UInt16 trap-safety as withIMAPClient.
        guard let imapPort = UInt16(exactly: config.imapPort), imapPort > 0 else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Invalid IMAP port \(config.imapPort) (must be 1..65535).",
                                     isError: true)
        }
        let client = IMAPClient(host: config.imapHost, port: imapPort, useTLS: config.useTLS)
        do {
            try await client.connect()
            try await client.login(username: config.username, password: password)
            let folders = try await client.listMailboxes()
            await client.logout()
            return ToolResultPayload(toolCallID: call.id, content: Self.capByBytes(folders, 4000))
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

        // BUG FIX: UInt16(Int) traps on negative / >65535 values. Validate
        // explicitly so a misconfigured smtpPort returns an actionable error
        // instead of crashing the host process.
        guard let smtpPort = UInt16(exactly: config.smtpPort), smtpPort > 0 else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Invalid SMTP port \(config.smtpPort) (must be 1..65535).",
                                     isError: true)
        }
        let smtp = SMTPClient(host: config.smtpHost, port: smtpPort, useTLS: config.useTLS)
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

        // Parse the sender from IMAP ENVELOPE structure.
        // ENVELOPE contains parenthesized address tuples like
        //   (("Name" NIL "mailbox" "host.com"))
        // We try the structured parser first, then fall back to the regex.
        let replyAddr = extractSenderFromEnvelope(headers)
            ?? extractEmailFromHeaders(headers)
        guard let replyTo = replyAddr, !replyTo.isEmpty else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Could not extract sender address from the original message. Cannot reply.",
                                     isError: true)
        }

        // Outlook/Office365 requires STARTTLS on port 587 — route through curl
        // (same as executeSend does).
        if isOutlookHost {
            do {
                try await sendViaOutlookCurl(
                    from: config.username, to: [replyTo], subject: "Re: (reply)",
                    body: replyBody, cc: [], bcc: [], password: password
                )
                return ToolResultPayload(toolCallID: call.id, content: "Reply sent to \(replyTo)")
            } catch {
                return ToolResultPayload(toolCallID: call.id, content: "SMTP error (Outlook curl): \(error.localizedDescription)", isError: true)
            }
        }

        if config.smtpPort == 587 {
            return ToolResultPayload(toolCallID: call.id, content: "SMTP error: port 587 (STARTTLS) is not yet supported for non-Outlook hosts. Please use port 465 (SMTPS) or switch provider.", isError: true)
        }
        // BUG FIX: same UInt16 trap-safety as the executeSend / withIMAPClient
        // sites. A bad stored port value would crash the host process.
        guard let smtpPort = UInt16(exactly: config.smtpPort), smtpPort > 0 else {
            return ToolResultPayload(toolCallID: call.id,
                                     content: "Invalid SMTP port \(config.smtpPort) (must be 1..65535).",
                                     isError: true)
        }
        let smtp = SMTPClient(host: config.smtpHost, port: smtpPort, useTLS: config.useTLS)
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
        // BUG FIX (HIGH #5): mirror the validation surface of the actor-based
        // SMTPClient send path. Previously this curl path validated only
        // host/from/password for CRLF — recipients flowed straight to
        // `--mail-rcpt` argv without the envelope-injection / `<>` /
        // leading-`-` defense. Reject anything `SMTPClient.validateEmailAddress`
        // would reject AND anything starting with `-` (curl would treat such
        // a value as a flag rather than the operand of `--mail-rcpt`).
        let allAddresses = [from] + to + cc + bcc
        for addr in allAddresses {
            let trimmed = addr.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("-") {
                throw SMTPClient.SMTPError.sendFailed("Email address may not start with '-': \(trimmed)")
            }
            try SMTPClient.validateEmailAddress(trimmed)
        }

        // Sanitize subject to prevent header injection — strip CR/LF so an
        // LLM-controlled subject like "Hello\r\nBcc: attacker@evil.com" cannot
        // smuggle extra headers. Mirrors SMTPClient.sanitizeHeaderValue.
        let safeSubject = subject
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        // Normalize body line endings to CRLF for RFC 5321 compliance.
        let safeBody = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")

        // Build a minimal RFC 2822 message
        var message = "From: \(from)\r\n"
        message += "To: \(to.joined(separator: ", "))\r\n"
        if !cc.isEmpty { message += "Cc: \(cc.joined(separator: ", "))\r\n" }
        message += "Subject: \(safeSubject)\r\n"
        message += "MIME-Version: 1.0\r\n"
        message += "Content-Type: text/plain; charset=utf-8\r\n"
        message += "\r\n"
        message += safeBody

        guard let messageData = message.data(using: .utf8) else {
            throw SMTPClient.SMTPError.sendFailed("Failed to encode message as UTF-8")
        }

        // Write a 0600 netrc file into a short-lived temp location so the
        // password is NOT visible in `ps aux` / `proc_listpids` argv. The
        // `--user user:pass` form leaks the password into argv for the life
        // of the curl process; --netrc-file keeps it in a file readable only
        // by the current user.
        let netrcURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("biscuits-email-\(UUID().uuidString).netrc")
        // Register cleanup BEFORE the write so the file is scrubbed on
        // every exit path — including a failed `setAttributes` mid-write,
        // a curl spawn failure, a curl non-zero exit, or any later throw.
        // `removeItem` on a non-existent path is a no-op, so the defer is
        // safe even if the write itself failed before producing a file.
        defer { try? FileManager.default.removeItem(at: netrcURL) }
        // RFC-format netrc. host/from/password land on a single line; we
        // refuse values containing CR/LF because those would break out of
        // the netrc record and let an attacker add machine/login/password
        // tokens for a different host.
        let host = config.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        for field in [host, from, password] {
            if field.contains("\n") || field.contains("\r") {
                throw SMTPClient.SMTPError.sendFailed("SMTP credential contains CR/LF")
            }
        }
        let netrcBody = "machine \(host) login \(from) password \(password)\n"
        do {
            // TOCTOU defense: the atomic write creates the temp at the
            // process umask (typically 0022 -> 0644) BEFORE setAttributes
            // narrows to 0600. netrc lives in the system tmp dir which is
            // broader-visibility than Application Support, so even a
            // microsecond plaintext-password window is unacceptable. Drop
            // umask to 0077 so the file is 0600 from birth. Mirrors fixes
            // #91/#103/#104.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try netrcBody.write(to: netrcURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: netrcURL.path
            )
        } catch {
            throw SMTPClient.SMTPError.sendFailed("Could not stage netrc: \(error.localizedDescription)")
        }

        // Build curl arguments — reads message from stdin via "--upload-file -"
        var args = [
            "--url",   "smtp://\(host):\(config.smtpPort)",
            "--ssl-reqd",           // upgrades plain TCP → TLS (STARTTLS)
            "--netrc-file", netrcURL.path,
            "--mail-from", from,
            "--upload-file", "-",   // message body from stdin
            "--silent",
            "--show-error"
        ]
        for recipient in to + cc + bcc {
            args += ["--mail-rcpt", recipient]
        }

        // BUG FIX (HIGH #4): route through ProcessRunner.runCapturing, the
        // canonical concurrent-drain implementation. The previous hand-rolled
        // Process + Pipe drain was the lone exception in this folder and
        // exactly the pattern the project guardrails mandates against (pipe-fill deadlock
        // landmine). The runner provides stdin support, concurrent stdout/
        // stderr drain, timeout enforcement, and a once-only continuation
        // resume — everything the manual block hand-rolled.
        let result: ProcessRunner.Result
        do {
            result = try await ProcessRunner.runCapturing(
                executable: "/usr/bin/curl",
                arguments: args,
                stdin: messageData,
                timeout: 60
            )
        } catch {
            throw SMTPClient.SMTPError.sendFailed("curl invocation failed: \(error.localizedDescription)")
        }
        if result.exitCode != 0 {
            let errMsg = result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            throw SMTPClient.SMTPError.sendFailed(errMsg)
        }
    }

    /// Parse the From address from an IMAP ENVELOPE response.
    /// ENVELOPE address tuples are structured as:
    ///   (("Display Name" NIL "mailbox" "host.com"))
    /// where the third element is the local part and the fourth is the domain.
    private func extractSenderFromEnvelope(_ envelope: String) -> String? {
        // Look for the pattern: "mailbox" "host" — two consecutive quoted
        // strings at the end of the first address tuple.
        let pattern = #"\(\("(?:[^"]*)" (?:NIL|"[^"]*") "([^"]+)" "([^"]+)"\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: envelope, range: NSRange(envelope.startIndex..., in: envelope)),
              let mailboxRange = Range(match.range(at: 1), in: envelope),
              let hostRange = Range(match.range(at: 2), in: envelope) else {
            return nil
        }
        let mailbox = String(envelope[mailboxRange])
        let host = String(envelope[hostRange])
        let addr = "\(mailbox)@\(host)"
        // Basic sanity check
        guard addr.contains("@"), !mailbox.isEmpty, !host.isEmpty else { return nil }
        return addr
    }

    private func extractEmailFromHeaders(_ headers: String) -> String? {
        // Fallback regex to find email in <...@...> form
        let pattern = #"<([^>]+@[^>]+)>"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: headers, range: NSRange(headers.startIndex..., in: headers)),
              let range = Range(match.range(at: 1), in: headers) else { return nil }
        return String(headers[range])
    }
}

// (StderrBuffer removed alongside HIGH #4 — ProcessRunner.runCapturing now
// owns the concurrent stderr drain.)
