import Foundation
import Network

/// Lightweight IMAP client using Network.framework (NWConnection with TLS).
actor IMAPClient {
    private var connection: NWConnection?
    private var tagCounter = 0
    private let host: String
    private let port: UInt16
    private let useTLS: Bool

    enum IMAPError: LocalizedError {
        case notConnected, authFailed, commandFailed(String), timeout
        var errorDescription: String? {
            switch self {
            case .notConnected: return "Not connected to IMAP server"
            case .authFailed: return "IMAP authentication failed"
            case .commandFailed(let m): return "IMAP error: \(m)"
            case .timeout: return "IMAP connection timed out"
            }
        }
    }

    init(host: String, port: UInt16 = 993, useTLS: Bool = true) {
        self.host = host; self.port = port; self.useTLS = useTLS
    }

    func connect() async throws {
        // BUG FIX: set a TCP connect timeout. Without this, a tarpit server
        // or network dropping return packets will park the `await` at the
        // system TCP default (~75s initial SYN retry, longer with retransmits).
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = 30
        let params: NWParameters
        if useTLS {
            params = NWParameters(tls: NWProtocolTLS.Options(), tcp: tcpOptions)
        } else {
            params = NWParameters(tls: nil, tcp: tcpOptions)
        }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw IMAPError.commandFailed("Invalid port number: \(port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

        EgressLog.shared.recordConnection(
            host: host,
            port: Int(port),
            scheme: useTLS ? "imaps" : "imap",
            method: "IMAP-CONNECT",
            tool: "email_read",
            conversationID: nil,
            risk: .email
        )

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = OnceResumeContinuation(cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume()
                case .failed(let err): once.resume(throwing: err)
                // .cancelled can fire after .ready when logout() cancels the connection;
                // the once guard turns this into a no-op instead of a fatal double-resume.
                case .cancelled: once.resume(throwing: IMAPError.notConnected)
                default: break
                }
            }
            conn.start(queue: .global())
        }

        // Read server greeting
        _ = try await readResponse()
    }

    func login(username: String, password: String) async throws {
        // RFC 3501 requires LOGIN arguments to be quoted strings so that
        // special characters (spaces, quotes, backslashes) are transmitted
        // correctly. Without quoting, a password containing a space or
        // double-quote could cause a protocol-level parse error or,
        // worse, be misinterpreted as a separate IMAP command fragment.
        let quotedUser = try imapQuote(username)
        let quotedPass = try imapQuote(password)
        // Peek at the tag that sendCommand will use, so we can check the
        // tagged status line accurately.
        let expectedTag = "A\(tagCounter + 1)"
        let resp = try await sendCommand("LOGIN \(quotedUser) \(quotedPass)")
        // BUG FIX: check for the TAGGED success, not a loose substring
        // match. The old `resp.contains("OK")` would match untagged lines
        // like `* OK [CAPABILITY ...]` even when login actually failed.
        let okMarker = "\(expectedTag) OK"
        guard resp.hasPrefix(okMarker)
                || resp.contains("\r\n\(okMarker)")
                || resp.contains("\n\(okMarker)") else {
            throw IMAPError.authFailed
        }
    }

    /// Quote a string for safe use as an IMAP atom/string argument per RFC 3501.
    /// Backslashes and double-quotes inside the value are escaped with a preceding
    /// backslash, and the whole value is wrapped in double-quotes.
    ///
    /// BUG FIX: reject CR, LF, and NUL. RFC 3501 forbids these inside
    /// quoted-string form; without this check, an LLM-supplied folder name
    /// containing "\r\n" could inject arbitrary IMAP commands via CRLF
    /// injection (e.g. `selectMailbox("INBOX\r\nA999 DELETE \"INBOX\"")`).
    private func imapQuote(_ s: String) throws -> String {
        if s.contains("\r") || s.contains("\n") || s.contains("\0") {
            throw IMAPError.commandFailed("Invalid character (CR/LF/NUL) in IMAP argument")
        }
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    func selectMailbox(_ name: String) async throws -> String {
        try await sendCommand("SELECT \(try imapQuote(name))")
    }

    func fetchHeaders(range: String = "1:20") async throws -> String {
        // Range is a sequence-set (digits, colons, commas, asterisks).
        // Validate to prevent IMAP command injection via CRLF.
        let sanitizedRange = Self.sanitizeIMAPSequenceSet(range)
        return try await sendCommand("FETCH \(sanitizedRange) (FLAGS ENVELOPE)")
    }

    func fetchBody(messageSeq: String) async throws -> String {
        let sanitizedSeq = Self.sanitizeIMAPSequenceSet(messageSeq)
        return try await sendCommand("FETCH \(sanitizedSeq) BODY[TEXT]")
    }

    func search(criteria: String) async throws -> String {
        // Strip CRLF from criteria to prevent command injection.
        let sanitized = criteria
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: " ")
        return try await sendCommand("SEARCH \(sanitized)")
    }

    /// Validate and sanitize an IMAP sequence-set string. Only allows
    /// digits, colons, commas, and asterisks (per RFC 3501 sequence-set grammar).
    /// Strips everything else to prevent CRLF injection.
    private static func sanitizeIMAPSequenceSet(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "0123456789:,*")
        return String(s.unicodeScalars.filter { allowed.contains($0) })
    }

    func listMailboxes() async throws -> String {
        try await sendCommand("LIST \"\" \"*\"")
    }

    func logout() async {
        _ = try? await sendCommand("LOGOUT")
        connection?.cancel()
        connection = nil
    }

    // MARK: - Private

    private func nextTag() -> String {
        tagCounter += 1
        return "A\(tagCounter)"
    }

    private func sendCommand(_ command: String) async throws -> String {
        guard let conn = connection else { throw IMAPError.notConnected }
        let tag = nextTag()
        let line = "\(tag) \(command)\r\n"

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(line.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume() }
            })
        }

        // Read until we get the tagged response. Bound the loop so a misbehaving
        // server can't lock us in an infinite read — historically this would freeze
        // a tool execution thread until the system tore down the connection.
        var fullResponse = ""
        var iterations = 0
        let maxIterations = 100
        let deadline = Date().addingTimeInterval(60) // 60-second wall-clock timeout
        while true {
            iterations += 1
            if iterations > maxIterations {
                throw IMAPError.commandFailed("\(tag) read loop exceeded \(maxIterations) chunks without a tagged response — aborting")
            }
            if Date() > deadline {
                throw IMAPError.timeout
            }
            let chunk = try await readResponse()
            fullResponse += chunk
            // Check the accumulated buffer — not just the latest chunk —
            // because the tagged completion line can straddle TCP segments
            // (e.g., `"A001 "` at end of chunk N, `"OK Completed"` at start
            // of chunk N+1). Anchor against CRLF or start-of-string so the
            // literal tag appearing in a header doesn't false-positive.
            // (Fix for H3.)
            let okMarker = "\(tag) OK"
            let noMarker = "\(tag) NO"
            let badMarker = "\(tag) BAD"
            let contains: (String) -> Bool = { marker in
                fullResponse.hasPrefix(marker)
                    || fullResponse.contains("\r\n\(marker)")
                    || fullResponse.contains("\n\(marker)")
            }
            if contains(okMarker) || contains(noMarker) || contains(badMarker) {
                break
            }
        }
        return fullResponse
    }

    private func readResponse() async throws -> String {
        guard let conn = connection else { throw IMAPError.notConnected }

        return try await withCheckedThrowingContinuation { cont in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, err in
                if let err { cont.resume(throwing: err); return }
                if let data, !data.isEmpty {
                    // BUG FIX: try UTF-8 first, then fall back to ISO Latin 1.
                    // IMAP protocol lines are 7-bit ASCII but message bodies
                    // can be any charset. Also, a TCP boundary can split a
                    // multi-byte UTF-8 codepoint across chunks, causing
                    // strict UTF-8 decode to fail even on valid UTF-8 streams.
                    // ISO Latin 1 round-trips arbitrary bytes losslessly and
                    // lets the read loop keep running; charset-aware decoding
                    // is pushed up to the caller for body content.
                    if let str = String(data: data, encoding: .utf8) {
                        cont.resume(returning: str)
                    } else if let str = String(data: data, encoding: .isoLatin1) {
                        cont.resume(returning: str)
                    } else {
                        cont.resume(throwing: IMAPError.commandFailed(
                            "Server sent \(data.count) bytes of undecodable data"
                        ))
                    }
                } else {
                    cont.resume(throwing: IMAPError.commandFailed(
                        "Server sent empty response"
                    ))
                }
            }
        }
    }
}
