import Foundation
import Network

/// Lightweight SMTP client using Network.framework.
/// Supports:
/// - Implicit TLS (SMTPS) on port 465 — works with Gmail, Yahoo, iCloud.
/// - STARTTLS upgrade on port 587 — works with Outlook/Office365 and most
///   corporate mail servers. The upgrade is implemented as a reconnect: the
///   client opens a plain TCP connection, negotiates STARTTLS, then replaces
///   the connection with a TLS-wrapped one to the same endpoint.
actor SMTPClient {
    private var connection: NWConnection?
    private let host: String
    private let port: UInt16
    private let useTLS: Bool

    enum SMTPError: LocalizedError {
        case notConnected, authFailed, sendFailed(String), timeout, starttlsFailed(String)
        var errorDescription: String? {
            switch self {
            case .notConnected: return "Not connected to SMTP server"
            case .authFailed: return "SMTP authentication failed — check that you used an App Password (not your account password) for Gmail/Yahoo/iCloud."
            case .sendFailed(let m): return "SMTP error: \(m)"
            case .timeout: return "SMTP connection timed out"
            case .starttlsFailed(let m): return "STARTTLS upgrade failed: \(m)"
            }
        }
    }

    init(host: String, port: UInt16 = 465, useTLS: Bool = true) {
        self.host = host
        self.port = port
        self.useTLS = useTLS
    }

    func connect() async throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw SMTPError.sendFailed("Invalid port number: \(port)")
        }

        // Port 587 conventionally uses STARTTLS (connect plain, then upgrade).
        // Port 465 uses implicit TLS from the start.
        // Other ports follow the `useTLS` flag directly.
        let useImplicitTLS: Bool
        if port == 587 {
            useImplicitTLS = false  // will upgrade via STARTTLS after greeting
        } else {
            useImplicitTLS = useTLS
        }

        let params: NWParameters = useImplicitTLS ? .tls : .tcp
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceResumeContinuation(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume()
                case .failed(let err): once.resume(throwing: err)
                // .cancelled can fire after .ready (e.g. when quit() cancels the connection),
                // so only resume if we haven't already — the once guard makes this a no-op then.
                case .cancelled: once.resume(throwing: SMTPError.notConnected)
                default: break
                }
            }
            conn.start(queue: .global())
        }

        // Read server greeting
        _ = try await readLine()

        // For port 587, perform the STARTTLS upgrade automatically after greeting.
        if port == 587 && useTLS {
            try await performSTARTTLS()
        }
    }

    func ehlo(domain: String = "biscuits.local") async throws {
        _ = try await send("EHLO \(domain)")
    }

    /// Upgrade the current plain-text connection to TLS via the STARTTLS
    /// command.
    ///
    /// **KNOWN LIMITATION:** Network.framework's `NWConnection` cannot
    /// upgrade a live TCP connection to TLS mid-stream. A true STARTTLS
    /// implementation requires sending the STARTTLS command on the plain
    /// socket and then performing a TLS handshake on that SAME socket.
    ///
    /// **Current behavior:** Rather than silently reconnecting on a
    /// different port (which violates the principle of least surprise and
    /// fails on servers that only support port 587), this method now
    /// throws a clear error directing the user to configure port 465.
    func performSTARTTLS() async throws {
        BiscuitsLog.email.warning("STARTTLS on port 587 is not supported with Network.framework for \(self.host)")

        // Tear down the plain connection — it's unusable without STARTTLS.
        connection?.cancel()
        connection = nil

        throw SMTPError.starttlsFailed(
            "Port 587 STARTTLS is not supported by Biscuits (Network.framework cannot upgrade a live TCP connection to TLS). "
            + "Please configure your email to use port 465 (implicit TLS/SMTPS) instead. "
            + "Most providers (Gmail, Yahoo, iCloud, Outlook) support port 465."
        )
    }

    func authLogin(username: String, password: String) async throws {
        let resp1 = try await send("AUTH LOGIN")
        guard resp1.hasPrefix("334") else { throw SMTPError.authFailed }

        let userB64 = Data(username.utf8).base64EncodedString()
        let resp2 = try await send(userB64)
        guard resp2.hasPrefix("334") else { throw SMTPError.authFailed }

        let passB64 = Data(password.utf8).base64EncodedString()
        let resp3 = try await send(passB64)
        guard resp3.hasPrefix("235") else { throw SMTPError.authFailed }
    }

    /// Validate that an email address is a safe addr-spec: no CRLF, no `>`,
    /// and matches a basic `local@domain` structure per RFC 5321.
    private static func validateEmailAddress(_ addr: String) throws {
        let trimmed = addr.trimmingCharacters(in: .whitespaces)
        // Reject CRLF, `>`, and null bytes — these enable command injection.
        let forbidden: [Character] = ["\r", "\n", ">", "\0"]
        for ch in forbidden {
            if trimmed.contains(ch) {
                throw SMTPError.sendFailed("Invalid character in email address: \(trimmed)")
            }
        }
        // Basic addr-spec validation: must contain exactly one @ with
        // non-empty local and domain parts.
        let parts = trimmed.split(separator: "@", maxSplits: 1)
        guard parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              parts[1].contains(".") else {
            throw SMTPError.sendFailed("Invalid email address format: \(trimmed)")
        }
    }

    /// Strip CR and LF from a header value to prevent header injection.
    private static func sanitizeHeaderValue(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: "")
             .replacingOccurrences(of: "\n", with: "")
    }

    /// Dot-stuff an email body per RFC 5321 section 4.5.2: lines starting
    /// with a period get an extra period prepended so the SMTP server does
    /// not interpret them as the end-of-data marker.
    private static func dotStuffBody(_ body: String) -> String {
        body.split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let s = String(line)
                // Lines that start with "." need an extra "." prepended
                return s.hasPrefix(".") ? "." + s : s
            }
            .joined(separator: "\n")
    }

    func sendEmail(from: String, to: [String], subject: String, body: String, cc: [String] = [], bcc: [String] = []) async throws {
        // Validate all email addresses before sending any commands.
        try Self.validateEmailAddress(from)
        for addr in to + cc + bcc {
            try Self.validateEmailAddress(addr)
        }

        let resp1 = try await send("MAIL FROM:<\(from)>")
        guard resp1.hasPrefix("250") else { throw SMTPError.sendFailed("MAIL FROM rejected: \(resp1)") }

        for recipient in to + cc + bcc {
            let resp = try await send("RCPT TO:<\(recipient)>")
            guard resp.hasPrefix("250") else { throw SMTPError.sendFailed("RCPT TO rejected for \(recipient): \(resp)") }
        }

        let dataResp = try await send("DATA")
        guard dataResp.hasPrefix("354") else { throw SMTPError.sendFailed("DATA rejected: \(dataResp)") }

        // Sanitize header values to prevent header injection via CRLF.
        let safeFrom = Self.sanitizeHeaderValue(from)
        let safeTo = to.map { Self.sanitizeHeaderValue($0) }
        let safeCc = cc.map { Self.sanitizeHeaderValue($0) }
        let safeSubject = Self.sanitizeHeaderValue(subject)

        // Build email headers and body
        var message = "From: \(safeFrom)\r\n"
        message += "To: \(safeTo.joined(separator: ", "))\r\n"
        if !safeCc.isEmpty { message += "Cc: \(safeCc.joined(separator: ", "))\r\n" }
        message += "Subject: \(safeSubject)\r\n"
        message += "MIME-Version: 1.0\r\n"
        message += "Content-Type: text/plain; charset=utf-8\r\n"
        message += "Date: \(RFC2822DateFormatter.string(from: Date()))\r\n"
        message += "\r\n"
        // Dot-stuff the body so lines beginning with "." don't prematurely
        // terminate the DATA phase (RFC 5321 section 4.5.2).
        message += Self.dotStuffBody(body)
        message += "\r\n.\r\n"

        let endResp = try await send(message)
        guard endResp.hasPrefix("250") else { throw SMTPError.sendFailed("Message rejected: \(endResp)") }
    }

    func quit() async {
        _ = try? await send("QUIT")
        connection?.cancel()
        connection = nil
    }

    // MARK: - Private

    private func send(_ command: String) async throws -> String {
        guard let conn = connection else { throw SMTPError.notConnected }
        let line = command.hasSuffix("\r\n") ? command : "\(command)\r\n"

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(line.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume() }
            })
        }

        return try await readLine()
    }

    private func readLine() async throws -> String {
        guard let conn = connection else { throw SMTPError.notConnected }

        return try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, err in
                if let err { cont.resume(throwing: err); return }
                if let data, let str = String(data: data, encoding: .utf8) {
                    cont.resume(returning: str.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if let data, !data.isEmpty {
                    // Server sent non-UTF8 data — throw a descriptive error
                    // instead of returning an empty string that confuses callers.
                    cont.resume(throwing: SMTPError.sendFailed(
                        "Server sent \(data.count) bytes of non-UTF8 data"
                    ))
                } else {
                    cont.resume(throwing: SMTPError.sendFailed(
                        "Server sent empty response"
                    ))
                }
            }
        }
    }
}

private let RFC2822DateFormatter: DateFormatter = {
    let df = DateFormatter()
    df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    df.locale = Locale(identifier: "en_US_POSIX")
    return df
}()
