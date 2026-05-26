// IDELSPJSONRPC.swift — Minimal JSON-RPC 2.0 framing for LSP traffic.
// Location: Sources/Biscuits/v2/IDE/
//
// LSP messages on the wire use the `Content-Length: N\r\n\r\n<body>` framing
// from the LSP spec, where `<body>` is valid JSON-RPC 2.0. This file owns
// the encode/decode paths for that framing.
//
// Scope:
//   * Pure value types and a single framer/parser. No I/O, no actors, no
//     process spawning — those live in `IDELSPServerProcess`.
//   * The framer writes a complete frame (headers + body) as `Data`.
//   * The parser is stateful: it accumulates bytes from a stdout stream and
//     yields complete frames as they land, so partial reads don't drop data.

import Foundation

// MARK: - Message model

/// A JSON-RPC 2.0 message. One of four variants on the wire:
///   * Request:      has `id` and `method` and optional `params`.
///   * Notification: has `method` and optional `params`, no `id`.
///   * Response OK:  has `id` and `result`.
///   * Response err: has `id` and `error`.
/// We carry the raw-ish payload as `[String: Any]` because the LSP schema
/// is too heterogeneous to model as a fixed Codable — each `method` has its
/// own params shape and we want to stay method-agnostic at this layer.
struct LSPMessage {
    /// JSON-RPC id. String or Int per the spec; we store as `LSPRequestID?`.
    let id: LSPRequestID?
    /// The raw JSON body, kept as a dictionary so callers can probe specific
    /// fields without re-decoding.
    let body: [String: Any]

    /// Convenience: the `method` field, if present.
    var method: String? { body["method"] as? String }

    /// Convenience: the `params` field, if present.
    var params: [String: Any]? { body["params"] as? [String: Any] }

    /// Convenience: the `result` field, if present.
    var result: Any? { body["result"] }

    /// Convenience: the `error` field, if present (as a dict with `code` and
    /// `message` per the JSON-RPC spec).
    var error: [String: Any]? { body["error"] as? [String: Any] }

    /// True iff the message is a notification (no `id`).
    var isNotification: Bool { body["id"] == nil && (body["method"] != nil) }

    /// True iff the message is a response (has `id` and either `result` or
    /// `error`).
    var isResponse: Bool { id != nil && (body["result"] != nil || body["error"] != nil) }

    init(id: LSPRequestID?, body: [String: Any]) {
        self.id = id
        self.body = body
    }

    // MARK: - Builders

    static func request(id: LSPRequestID, method: String, params: [String: Any]?) -> LSPMessage {
        var body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id.jsonValue,
            "method": method
        ]
        if let params { body["params"] = params }
        return LSPMessage(id: id, body: body)
    }

    static func notification(method: String, params: [String: Any]?) -> LSPMessage {
        var body: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method
        ]
        if let params { body["params"] = params }
        return LSPMessage(id: nil, body: body)
    }
}

/// JSON-RPC id. The spec allows string or integer; LSP servers in the wild
/// use both, so we model both and project either form back onto the wire.
enum LSPRequestID: Hashable, Equatable {
    case int(Int)
    case string(String)

    /// Value suitable for a JSON body dictionary — `NSNumber`-compatible.
    var jsonValue: Any {
        switch self {
        case .int(let v): return v
        case .string(let v): return v
        }
    }

    /// Parse an `id` value out of a decoded message body. Returns nil if the
    /// field is absent or an unsupported type (e.g. null).
    static func from(_ value: Any?) -> LSPRequestID? {
        if let v = value as? Int { return .int(v) }
        // JSONSerialization decodes JSON numbers as `NSNumber` — treat any
        // integer-valued NSNumber as `.int`.
        if let n = value as? NSNumber {
            // Disambiguate bool (Bool also bridges to NSNumber) — LSP doesn't
            // use boolean ids but be defensive.
            if CFGetTypeID(n) != CFBooleanGetTypeID() {
                return .int(n.intValue)
            }
        }
        if let v = value as? String { return .string(v) }
        return nil
    }
}

// MARK: - Encoding

enum IDELSPJSONRPC {

    /// Serialise a message into wire format (headers + body). Throws if the
    /// body isn't JSON-serialisable (which would indicate a programmer error
    /// upstream). Charset is UTF-8 per LSP spec.
    static func encode(_ message: LSPMessage) throws -> Data {
        let json = try JSONSerialization.data(
            withJSONObject: message.body,
            options: [.sortedKeys]
        )
        let header = "Content-Length: \(json.count)\r\n\r\n"
        guard let headerData = header.data(using: .utf8) else {
            throw LSPError.protocolError("Failed to UTF-8 encode Content-Length header")
        }
        var out = Data()
        out.reserveCapacity(headerData.count + json.count)
        out.append(headerData)
        out.append(json)
        return out
    }
}

// MARK: - Streaming parser

/// Stateful parser that consumes bytes as they arrive from a subprocess
/// stdout stream and yields complete LSP frames. One instance per
/// bidirectional channel.
///
/// Thread-unsafe by itself — callers ensure serial access (the ServerProcess
/// actor already does this).
final class IDELSPMessageParser {

    /// Accumulated bytes not yet consumed into a message. Grows until a
    /// full frame has arrived, then shrinks by the frame size.
    private var buffer: Data = Data()
    /// Read cursor into `buffer`. Bytes before `readIndex` are spent; we
    /// only collapse the buffer (via `buffer.removeSubrange(0..<readIndex)`)
    /// when `readIndex` exceeds half the buffer size, avoiding O(n²) cost
    /// when many frames arrive in one feed. See BUG FIX in `feed`.
    private var readIndex: Int = 0

    /// Parsed Content-Length for the frame currently in flight. Nil when
    /// we're still reading headers.
    private var pendingContentLength: Int? = nil

    /// Hard ceiling on a single LSP frame. The LSP spec doesn't define a
    /// limit, but workspace-symbol responses on large monorepos have been
    /// observed to hit a few MB. 16 MB is a safe upper bound; anything
    /// bigger is almost certainly a runaway server.
    private let maxFrameBytes: Int = 16 * 1024 * 1024

    /// Feed new bytes into the parser and return any complete messages that
    /// can be decoded from the buffer. Throws on oversize frames (the server
    /// has likely crashed into a bad state) or malformed headers.
    ///
    /// BUG FIX (O(n²) drain): the previous implementation called
    /// `buffer.removeSubrange(0..<n)` after every frame, which shifts every
    /// remaining byte forward — for M frames of size S in one feed total
    /// cost was O(M² × S). Hot path on a server that emits 100+ diagnostics
    /// in one TCP buffer flush. We now keep a `readIndex` cursor and only
    /// collapse the buffer when the dead-prefix exceeds half its size,
    /// amortising the shift cost to O(N).
    func feed(_ chunk: Data) throws -> [LSPMessage] {
        buffer.append(chunk)
        var messages: [LSPMessage] = []

        while true {
            // Step 1 — read headers if we don't already have a content length.
            if pendingContentLength == nil {
                // Find the header/body delimiter from the current read
                // cursor onward. LSP uses CRLF line endings.
                guard readIndex <= buffer.count else { return messages }
                let searchRange = readIndex..<buffer.count
                guard let delimiter = buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A]), in: searchRange) else {
                    // Not enough bytes for a full header block yet.
                    return messages
                }
                let headerData = buffer.subdata(in: readIndex..<delimiter.lowerBound)
                guard let headerString = String(data: headerData, encoding: .utf8) else {
                    throw LSPError.protocolError("Non-UTF-8 header block")
                }
                let contentLength = try parseContentLength(headerString)
                guard contentLength <= maxFrameBytes else {
                    throw LSPError.responseTooLarge(bytes: contentLength)
                }
                pendingContentLength = contentLength
                readIndex = delimiter.upperBound
            }

            // Step 2 — if we have a content length, see if the full body is here.
            if let n = pendingContentLength {
                let needed = readIndex + n
                guard buffer.count >= needed else { return messages }
                let bodyData = buffer.subdata(in: readIndex..<needed)
                readIndex = needed
                pendingContentLength = nil

                // Parse JSON body.
                guard let obj = try JSONSerialization.jsonObject(with: bodyData) as? [String: Any] else {
                    throw LSPError.protocolError("Body is not a JSON object")
                }
                let id = LSPRequestID.from(obj["id"])
                messages.append(LSPMessage(id: id, body: obj))

                // Collapse the buffer when the dead prefix is large
                // (over half of the buffer's size) so the prefix doesn't
                // grow unboundedly across long sessions. The `&& buffer.count > 64*1024`
                // gate avoids collapsing tiny buffers where the shift cost
                // is irrelevant.
                if readIndex > buffer.count / 2 && buffer.count > 64 * 1024 {
                    buffer.removeSubrange(0..<readIndex)
                    readIndex = 0
                }
            } else {
                return messages
            }
        }
    }

    // MARK: - Header helpers

    /// Parse the header block into a `Content-Length`. Ignores other headers
    /// (LSP permits `Content-Type` but only one value is specified).
    private func parseContentLength(_ headers: String) throws -> Int {
        for line in headers.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                // Reject negative values: `Int("-1")` succeeds and returns -1, which
                // would pass the upstream `<= maxFrameBytes` check, satisfy
                // `buffer.count >= n` trivially, then trap in `subdata(in: 0..<n)`.
                // A malicious or buggy LSP server (rust-analyzer, pyright, tsserver,
                // etc — installed by the user from npm/pip/cargo/homebrew via
                // IDELSPServerRegistry) could crash the host Biscuits process by
                // emitting `Content-Length: -1`. Same trust-the-subprocess defense
                // posture as the LSP server's stdout drain (audit #19 fix #75).
                guard let n = Int(value), n >= 0 else {
                    throw LSPError.protocolError("Invalid Content-Length: \(value)")
                }
                return n
            }
        }
        throw LSPError.protocolError("Missing Content-Length header")
    }
}
