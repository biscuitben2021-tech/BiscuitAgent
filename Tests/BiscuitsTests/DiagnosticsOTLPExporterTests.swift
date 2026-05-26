import XCTest
@testable import Biscuits

/// Tests for `OTLPExporter.encode(spans:conversationID:turnID:)` — the
/// Views/Diagnostics export pipeline that converts an in-memory
/// `[TraceSpan]` to OTLP/JSON for Jaeger or Tempo consumption.
///
/// The exporter has subtle invariants that survive a roundtrip:
///   - 16-byte trace id (32 hex chars), XOR'd from conversationID + turnID
///   - 8-byte span id (16 hex chars), derived from event id
///   - Stable across re-exports of the same trace (Jaeger linking)
final class DiagnosticsOTLPExporterTests: XCTestCase {

    // MARK: - Test helpers

    private func makeSpan(
        eventID: String = UUID().uuidString,
        kind: AgentEventType = .toolCall,
        toolName: String? = "files_read",
        durationMs: Double = 12.5
    ) -> TraceSpan? {
        let event = AgentEvent(
            type: kind,
            level: .debug,
            toolName: toolName,
            outputStatus: true,
            durationMs: durationMs,
            tokensUsed: 100,
            cost: 0.001,
            errorCode: nil,
            metadata: [
                "depth": "1",
                "inputBytes": "256",
                "outputBytes": "1024",
                "startEpochMs": "1000",
                "endEpochMs": "1012",
                "model": "claude-opus-4-7",
                "provider": "anthropic"
            ],
            conversationID: nil,
            messageID: nil
        )
        return TraceSpan(event: event)
    }

    // MARK: - Empty input

    func testEncodeEmptySpansProducesValidJSON() {
        let data = OTLPExporter.encode(
            spans: [],
            conversationID: UUID(),
            turnID: UUID()
        )
        XCTAssertFalse(data.isEmpty, "encoder must always produce non-empty JSON envelope")
        let json = try? JSONSerialization.jsonObject(with: data, options: [])
        XCTAssertNotNil(json, "encoder output must be valid JSON")
    }

    // MARK: - Span content

    func testEncodeIncludesSpanFields() throws {
        guard let span = makeSpan() else {
            return XCTFail("TraceSpan(event:) must produce a span for a toolCall event")
        }
        let convID = UUID()
        let turnID = UUID()
        let data = OTLPExporter.encode(spans: [span], conversationID: convID, turnID: turnID)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rs = obj["resourceSpans"] as? [[String: Any]],
              let firstRS = rs.first,
              let scope = firstRS["scopeSpans"] as? [[String: Any]],
              let firstScope = scope.first,
              let spans = firstScope["spans"] as? [[String: Any]],
              let firstSpan = spans.first else {
            return XCTFail("OTLP envelope shape regressed")
        }
        XCTAssertEqual(spans.count, 1, "single input span must produce single output span")
        XCTAssertNotNil(firstSpan["traceId"])
        XCTAssertNotNil(firstSpan["spanId"])
        XCTAssertNotNil(firstSpan["name"])
        XCTAssertEqual(firstSpan["kind"] as? Int, 1, "kind must be SPAN_KIND_INTERNAL (1)")
    }

    // MARK: - Trace id derivation
    //
    // 16-byte trace id is XOR'd from conversationID + turnID. Re-exporting
    // the same turn must produce the SAME trace id (Jaeger linking). Two
    // different turns must produce different trace ids.

    func testTraceIDIsStableAcrossReExports() throws {
        guard let span = makeSpan() else { return XCTFail() }
        let convID = UUID()
        let turnID = UUID()
        let data1 = OTLPExporter.encode(spans: [span], conversationID: convID, turnID: turnID)
        let data2 = OTLPExporter.encode(spans: [span], conversationID: convID, turnID: turnID)
        let trace1 = try traceID(from: data1)
        let trace2 = try traceID(from: data2)
        XCTAssertEqual(trace1, trace2,
                       "same conversationID + turnID must produce identical trace id across exports")
    }

    func testTraceIDDiffersForDifferentTurns() throws {
        guard let span = makeSpan() else { return XCTFail() }
        let convID = UUID()
        let data1 = OTLPExporter.encode(spans: [span], conversationID: convID, turnID: UUID())
        let data2 = OTLPExporter.encode(spans: [span], conversationID: convID, turnID: UUID())
        let trace1 = try traceID(from: data1)
        let trace2 = try traceID(from: data2)
        XCTAssertNotEqual(trace1, trace2,
                          "different turn ids must produce different trace ids")
    }

    func testTraceIDIs32HexChars() throws {
        guard let span = makeSpan() else { return XCTFail() }
        let data = OTLPExporter.encode(spans: [span], conversationID: UUID(), turnID: UUID())
        let trace = try traceID(from: data)
        XCTAssertEqual(trace.count, 32,
                       "OTLP requires 16-byte trace ids encoded as 32 hex chars; got \(trace.count)")
        XCTAssertTrue(trace.allSatisfy { $0.isHexDigit },
                      "trace id must be all hex digits; got \(trace)")
    }

    // MARK: - Span id

    func testSpanIDIs16HexChars() throws {
        guard let span = makeSpan() else { return XCTFail() }
        let data = OTLPExporter.encode(spans: [span], conversationID: UUID(), turnID: UUID())
        let spanID = try firstSpanID(from: data)
        XCTAssertEqual(spanID.count, 16,
                       "OTLP requires 8-byte span ids encoded as 16 hex chars; got \(spanID.count)")
        XCTAssertTrue(spanID.allSatisfy { $0.isHexDigit },
                      "span id must be all hex digits; got \(spanID)")
    }

    // MARK: - Resource attributes

    func testResourceAttributesIncludeServiceNameAndIds() throws {
        let convID = UUID()
        let turnID = UUID()
        let data = OTLPExporter.encode(spans: [], conversationID: convID, turnID: turnID)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rs = obj["resourceSpans"] as? [[String: Any]],
              let resource = rs.first?["resource"] as? [String: Any],
              let attrs = resource["attributes"] as? [[String: Any]] else {
            return XCTFail("resource attributes shape regressed")
        }
        let keys = attrs.compactMap { $0["key"] as? String }
        XCTAssertTrue(keys.contains("service.name"))
        XCTAssertTrue(keys.contains("biscuits.conversation.id"))
        XCTAssertTrue(keys.contains("biscuits.turn.id"))
    }

    // MARK: - Helpers

    private func traceID(from data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rs = obj["resourceSpans"] as? [[String: Any]],
              let scope = rs.first?["scopeSpans"] as? [[String: Any]],
              let spans = scope.first?["spans"] as? [[String: Any]],
              let traceID = spans.first?["traceId"] as? String else {
            throw NSError(domain: "test", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "no traceId in envelope"])
        }
        return traceID
    }

    private func firstSpanID(from data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rs = obj["resourceSpans"] as? [[String: Any]],
              let scope = rs.first?["scopeSpans"] as? [[String: Any]],
              let spans = scope.first?["spans"] as? [[String: Any]],
              let spanID = spans.first?["spanId"] as? String else {
            throw NSError(domain: "test", code: 0,
                          userInfo: [NSLocalizedDescriptionKey: "no spanId in envelope"])
        }
        return spanID
    }
}
