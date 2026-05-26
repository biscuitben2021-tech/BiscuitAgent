import XCTest
@testable import Biscuits

/// Tests for the LSP JSON-RPC framing layer (IDELSPJSONRPC.swift +
/// IDELSPMessageParser). Covers:
///   - Encoding: Content-Length header is present and accurate
///   - Parsing: single complete frame
///   - Parsing: chunked delivery (header and body arrive in separate writes)
///   - Parsing: multiple messages in a single chunk
///   - UTF-8 correctness: emoji + CRLF inside string bodies
///   - Error paths: missing Content-Length, oversize frame
final class IDELSPJSONRPCTests: XCTestCase {

    // MARK: - Encode

    func testEncodeRequestHasContentLengthHeader() throws {
        let request = LSPMessage.request(
            id: .int(42),
            method: "textDocument/hover",
            params: [
                "textDocument": ["uri": "file:///tmp/a.py"],
                "position": ["line": 1, "character": 2]
            ]
        )
        let encoded = try IDELSPJSONRPC.encode(request)

        // Split into header block + body.
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let delimRange = encoded.range(of: delimiter) else {
            return XCTFail("encoded message missing CRLF CRLF delimiter")
        }
        let headerData = encoded.subdata(in: 0..<delimRange.lowerBound)
        let bodyData = encoded.subdata(in: delimRange.upperBound..<encoded.count)

        let headerString = String(data: headerData, encoding: .utf8) ?? ""
        XCTAssertTrue(headerString.contains("Content-Length: \(bodyData.count)"),
                      "header must declare actual body length: \(headerString)")
    }

    // MARK: - Parse single / chunked

    func testParseSingleCompleteFrame() throws {
        let parser = IDELSPMessageParser()
        let body = #"{"jsonrpc":"2.0","id":1,"method":"hello"}"#.data(using: .utf8)!
        let frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body

        let messages = try parser.feed(frame)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.method, "hello")
        XCTAssertEqual(messages.first?.id, .int(1))
    }

    func testParseChunkedDelivery() throws {
        let parser = IDELSPMessageParser()
        let body = #"{"jsonrpc":"2.0","method":"ping"}"#.data(using: .utf8)!
        let header = Data("Content-Length: \(body.count)\r\n\r\n".utf8)

        // Split the frame in three chunks: partial header, rest of header,
        // body byte-by-byte. The parser must yield exactly one message once
        // the whole body has been delivered.
        var messages: [LSPMessage] = []
        messages.append(contentsOf: try parser.feed(header.prefix(10)))
        messages.append(contentsOf: try parser.feed(header.suffix(from: 10)))
        for byte in body {
            messages.append(contentsOf: try parser.feed(Data([byte])))
        }
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.method, "ping")
        XCTAssertTrue(messages.first?.isNotification ?? false)
    }

    func testParseMultipleMessagesInSingleChunk() throws {
        let parser = IDELSPMessageParser()

        let body1 = #"{"jsonrpc":"2.0","id":1,"method":"a"}"#.data(using: .utf8)!
        let body2 = #"{"jsonrpc":"2.0","id":2,"method":"b"}"#.data(using: .utf8)!
        let frame1 = Data("Content-Length: \(body1.count)\r\n\r\n".utf8) + body1
        let frame2 = Data("Content-Length: \(body2.count)\r\n\r\n".utf8) + body2

        let messages = try parser.feed(frame1 + frame2)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0].id, .int(1))
        XCTAssertEqual(messages[1].id, .int(2))
    }

    // MARK: - UTF-8 edge cases

    func testParseUTF8EmojiInBody() throws {
        let parser = IDELSPMessageParser()
        // JSON-safe emoji inside a string value. The frame is measured in
        // bytes, not code points, so the Content-Length must match the
        // UTF-8 byte count.
        let value = "hello 🎉 world"
        let body = try JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "id": 3, "method": "emoji", "params": ["text": value]]
        )
        let frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body

        let messages = try parser.feed(frame)
        XCTAssertEqual(messages.count, 1)
        let params = messages.first?.params
        XCTAssertEqual(params?["text"] as? String, value)
    }

    func testParseCRLFInsideJSONString() throws {
        let parser = IDELSPMessageParser()
        // Embedded CRLF inside a JSON string value is allowed as an escape
        // sequence (`\r\n`). The frame body contains the literal bytes
        // `\r\n`, which MUST NOT be interpreted as a header terminator
        // because the content-length framer counted them as body bytes.
        let value = "line1\r\nline2"
        let body = try JSONSerialization.data(
            withJSONObject: ["jsonrpc": "2.0", "method": "n", "params": ["body": value]]
        )
        let frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body

        let messages = try parser.feed(frame)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.params?["body"] as? String, value)
    }

    // MARK: - Error paths

    func testParseMissingContentLengthHeaderThrows() {
        let parser = IDELSPMessageParser()
        let frame = Data("Content-Type: application/json\r\n\r\n{}".utf8)
        XCTAssertThrowsError(try parser.feed(frame)) { error in
            guard case LSPError.protocolError = error else {
                return XCTFail("expected LSPError.protocolError, got \(error)")
            }
        }
    }

    func testParseOversizeFrameThrows() {
        let parser = IDELSPMessageParser()
        // 17 MB declared length exceeds the 16 MB guard.
        let frame = Data("Content-Length: \(17 * 1024 * 1024)\r\n\r\n".utf8)
        XCTAssertThrowsError(try parser.feed(frame)) { error in
            guard case LSPError.responseTooLarge = error else {
                return XCTFail("expected LSPError.responseTooLarge, got \(error)")
            }
        }
    }
}
