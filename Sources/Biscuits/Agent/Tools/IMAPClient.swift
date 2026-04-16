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
        let params: NWParameters = useTLS ? .tls : .tcp
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw IMAPError.commandFailed("Invalid port number: \(port)")
        }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
        self.connection = conn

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
        let quotedUser = imapQuote(username)
        let quotedPass = imapQuote(password)
        let resp = try await sendCommand("LOGIN \(quotedUser) \(quotedPass)")
        guard resp.contains("OK") else { throw IMAPError.authFailed }
    }

    /// Quote a string for safe use as an IMAP atom/string argument per RFC 3501.
    /// Backslashes and double-quotes inside the value are escaped with a preceding
    /// backslash, and the whole value is wrapped in double-quotes.
    private func imapQuote(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    func selectMailbox(_ name: String) async throws -> String {
        try await sendCommand("SELECT \(imapQuote(name))")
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
            if chunk.contains("\(tag) OK") || chunk.contains("\(tag) NO") || chunk.contains("\(tag) BAD") {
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
                if let data, let str = String(data: data, encoding: .utf8) {
                    cont.resume(returning: str)
                } else if let data, !data.isEmpty {
                    // Server sent non-UTF8 data — throw a descriptive error
                    // instead of returning an empty string that causes the
                    // sendCommand loop to spin until the iteration/deadline
                    // limit. Matches the SMTP client's handling.
                    cont.resume(throwing: IMAPError.commandFailed(
                        "Server sent \(data.count) bytes of non-UTF8 data"
                    ))
                } else {
                    cont.resume(throwing: IMAPError.commandFailed(
                        "Server sent empty response"
                    ))
                }
            }
        }
    }
}
