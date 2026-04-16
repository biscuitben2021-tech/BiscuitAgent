import XCTest
@testable import Biscuits

/// Tests for StreamParser — tool argument serialization/deserialization.
final class StreamParserTests: XCTestCase {

    // MARK: - serialize / deserialize Round-Trip

    func testSerializeDeserializeString() {
        let args: [String: ToolValue] = ["name": .string("hello")]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        XCTAssertEqual(back["name"], .string("hello"))
    }

    func testSerializeDeserializeNumber() {
        let args: [String: ToolValue] = ["count": .number(42)]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        XCTAssertEqual(back["count"], .number(42))
    }

    func testSerializeDeserializeBoolean() {
        let args: [String: ToolValue] = ["active": .boolean(true)]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        XCTAssertEqual(back["active"], .boolean(true))
    }

    func testSerializeDeserializeNull() {
        let args: [String: ToolValue] = ["missing": .null]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        XCTAssertEqual(back["missing"], .null)
    }

    func testSerializeDeserializeArray() {
        let args: [String: ToolValue] = ["items": .array([.string("a"), .number(1), .boolean(false)])]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        if case .array(let arr) = back["items"] {
            XCTAssertEqual(arr.count, 3)
            XCTAssertEqual(arr[0], .string("a"))
        } else {
            XCTFail("Expected array")
        }
    }

    func testSerializeDeserializeNestedObject() {
        let inner: [String: ToolValue] = ["key": .string("value")]
        let args: [String: ToolValue] = ["nested": .object(inner)]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        if case .object(let obj) = back["nested"] {
            XCTAssertEqual(obj["key"], .string("value"))
        } else {
            XCTFail("Expected object")
        }
    }

    func testSerializeDeserializeMultipleKeys() {
        let args: [String: ToolValue] = [
            "city": .string("Paris"),
            "temp": .number(22.5),
            "rainy": .boolean(false)
        ]
        let json = StreamParser.serialize(args)
        let back = StreamParser.deserialize(json)
        XCTAssertEqual(back.count, 3)
        XCTAssertEqual(back["city"], .string("Paris"))
        XCTAssertEqual(back["temp"], .number(22.5))
        XCTAssertEqual(back["rainy"], .boolean(false))
    }

    // MARK: - deserialize Edge Cases

    func testDeserializeMalformedJSONReturnsEmpty() {
        let back = StreamParser.deserialize("not json at all")
        XCTAssertTrue(back.isEmpty)
    }

    func testDeserializeEmptyStringReturnsEmpty() {
        let back = StreamParser.deserialize("")
        XCTAssertTrue(back.isEmpty)
    }

    func testDeserializeArrayJSONReturnsEmpty() {
        // deserialize expects a dict, not an array
        let back = StreamParser.deserialize("[1,2,3]")
        XCTAssertTrue(back.isEmpty)
    }

    func testSerializeEmptyDictReturnsEmptyJSON() {
        let json = StreamParser.serialize([:])
        let back = StreamParser.deserialize(json)
        XCTAssertTrue(back.isEmpty)
    }
}
