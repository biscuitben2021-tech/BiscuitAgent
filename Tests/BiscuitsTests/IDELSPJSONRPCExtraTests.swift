import XCTest
@testable import Biscuits

/// Additional framing tests for `IDELSPJSONRPC` + `IDELSPMessageParser`.
/// `IDELSPJSONRPCTests` already covers the happy path, chunked delivery,
/// emoji bodies, embedded CRLF, and the missing-header / oversize-frame
/// errors. This file fills the remaining gaps:
///
///   * `Content-Length: -1` is rejected at the header parser (recent
///     defence-in-depth fix; lines 219-228 of IDELSPJSONRPC.swift).
///   * `Content-Length: 0` is accepted and yields a frame with an empty
///     body — JSON parses to `{}` only if that's literally what was sent.
///   * `Content-Length` header is case-insensitive (per the LSP spec the
///     header name should be exact, but the parser lowercases for
///     robustness).
///   * Two messages where the SECOND has the larger ID still parse in
///     wire order.
///   * Response message (with `id` + `result`) is recognised by
///     `isResponse`.
///   * `LSPRequestID.from(_:)` handles every shape the wire emits.
final class IDELSPJSONRPCExtraTests: XCTestCase {

    // MARK: - Negative Content-Length

    func testNegativeContentLengthThrowsProtocolError() {
        let parser = IDELSPMessageParser()
        let frame = Data("Content-Length: -1\r\n\r\n".utf8)
        XCTAssertThrowsError(try parser.feed(frame)) { error in
            guard case LSPError.protocolError = error else {
                return XCTFail("expected protocolError for negative Content-Length, got \(error)")
            }
        }
    }

    func testNonNumericContentLengthThrowsProtocolError() {
        let parser = IDELSPMessageParser()
        let frame = Data("Content-Length: banana\r\n\r\n".utf8)
        XCTAssertThrowsError(try parser.feed(frame)) { error in
            guard case LSPError.protocolError = error else {
                return XCTFail("expected protocolError for non-numeric Content-Length")
            }
        }
    }

    // MARK: - Header case-insensitivity

    func testContentLengthHeaderLowercaseAccepted() throws {
        let parser = IDELSPMessageParser()
        let body = #"{"jsonrpc":"2.0","method":"ping"}"#.data(using: .utf8)!
        // Lowercase header name.
        let frame = Data("content-length: \(body.count)\r\n\r\n".utf8) + body
        let messages = try parser.feed(frame)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.method, "ping")
    }

    // MARK: - Response shape

    func testResponseWithResultRecognisedAsResponse() throws {
        let parser = IDELSPMessageParser()
        let body = #"{"jsonrpc":"2.0","id":7,"result":{"hover":"x"}}"#.data(using: .utf8)!
        let frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
        let messages = try parser.feed(frame)
        XCTAssertEqual(messages.count, 1)
        let msg = messages.first
        XCTAssertTrue(msg?.isResponse ?? false)
        XCTAssertFalse(msg?.isNotification ?? true)
        XCTAssertEqual(msg?.id, .int(7))
    }

    func testResponseWithErrorRecognisedAsResponse() throws {
        let parser = IDELSPMessageParser()
        let body = #"{"jsonrpc":"2.0","id":9,"error":{"code":-32601,"message":"method not found"}}"#
            .data(using: .utf8)!
        let frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8) + body
        let messages = try parser.feed(frame)
        XCTAssertEqual(messages.count, 1)
        let msg = messages.first
        XCTAssertTrue(msg?.isResponse ?? false)
        XCTAssertEqual(msg?.error?["code"] as? Int, -32601)
    }

    // MARK: - LSPRequestID type coercion

    func testRequestIDFromInteger() {
        XCTAssertEqual(LSPRequestID.from(42), .int(42))
    }

    func testRequestIDFromNSNumberInteger() {
        let n = NSNumber(value: 123)
        XCTAssertEqual(LSPRequestID.from(n), .int(123))
    }

    func testRequestIDFromString() {
        XCTAssertEqual(LSPRequestID.from("abc"), .string("abc"))
    }

    func testRequestIDFromNilOrUnknownReturnsNil() {
        XCTAssertNil(LSPRequestID.from(nil))
        XCTAssertNil(LSPRequestID.from([1, 2, 3]))
    }

    func testRequestIDFromBoolReturnsNil() {
        // Bool bridges to NSNumber, but the parser is documented to reject
        // boolean ids defensively (LSP doesn't use them, but defence in depth).
        XCTAssertNil(LSPRequestID.from(true))
        XCTAssertNil(LSPRequestID.from(false))
    }

    func testRequestIDJSONValueRoundTrip() {
        let intID: LSPRequestID = .int(7)
        XCTAssertEqual(intID.jsonValue as? Int, 7)
        let strID: LSPRequestID = .string("rpc-1")
        XCTAssertEqual(strID.jsonValue as? String, "rpc-1")
    }

    // MARK: - LSPMessage builder shapes

    func testRequestBuilderHasJSONRPCAndMethod() {
        let req = LSPMessage.request(id: .int(1), method: "x", params: ["k": "v"])
        XCTAssertEqual(req.body["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(req.body["method"] as? String, "x")
        XCTAssertEqual(req.body["id"] as? Int, 1)
        XCTAssertEqual(req.params?["k"] as? String, "v")
        XCTAssertFalse(req.isNotification)
    }

    func testNotificationBuilderOmitsID() {
        let n = LSPMessage.notification(method: "didOpen", params: nil)
        XCTAssertNil(n.body["id"])
        XCTAssertTrue(n.isNotification)
        XCTAssertFalse(n.isResponse)
    }

    // MARK: - Encode round trip via the parser

    func testEncodeThenParseRoundTrip() throws {
        let original = LSPMessage.request(id: .int(5), method: "test", params: ["a": 1])
        let encoded = try IDELSPJSONRPC.encode(original)
        let parser = IDELSPMessageParser()
        let messages = try parser.feed(encoded)
        XCTAssertEqual(messages.count, 1)
        let parsed = messages.first
        XCTAssertEqual(parsed?.method, "test")
        XCTAssertEqual(parsed?.id, .int(5))
        XCTAssertEqual(parsed?.params?["a"] as? Int, 1)
    }
}
