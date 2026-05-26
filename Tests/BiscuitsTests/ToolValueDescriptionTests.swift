import XCTest
@testable import Biscuits

/// Tests for `ToolValue.description` — the stringification used by
/// `SelfLearningCoordinator.extractToolCalls` when packing tool arguments
/// for the reflection LLM.
///
/// Recent fix: previously `extractToolCalls` mapped each arg with
/// `pair.value.stringValue ?? ""`, which only succeeded for `.string` and
/// silently collapsed every other case to "". The fix switched to
/// `pair.value.description`, which handles every case — numbers, booleans,
/// arrays, objects, and nil. These tests pin the behaviour of `.description`
/// case-by-case so the reflection LLM keeps seeing real argument values.
final class ToolValueDescriptionTests: XCTestCase {

    func testStringCaseRoundtrips() {
        let v: ToolValue = .string("hello")
        XCTAssertEqual(v.description, "hello")
    }

    func testIntegralNumberRendersWithoutDecimal() {
        // Whole numbers must render as their integer form so an arg like
        // `top_k=5` doesn't become "5.0" in the prompt.
        let v: ToolValue = .number(5)
        XCTAssertEqual(v.description, "5")
    }

    func testFractionalNumberRendersWithDecimal() {
        let v: ToolValue = .number(3.14)
        XCTAssertEqual(v.description, "3.14")
    }

    func testBooleanCaseRendersAsLowercase() {
        XCTAssertEqual(ToolValue.boolean(true).description, "true")
        XCTAssertEqual(ToolValue.boolean(false).description, "false")
    }

    func testNullRendersAsLiteralNull() {
        XCTAssertEqual(ToolValue.null.description, "null")
    }

    func testArrayRendersBracketedAndCommaSeparated() {
        let v: ToolValue = .array([.number(1), .string("two"), .boolean(true)])
        XCTAssertEqual(v.description, "[1, two, true]")
    }

    func testEmptyArrayRendersAsBareBrackets() {
        let v: ToolValue = .array([])
        XCTAssertEqual(v.description, "[]")
    }

    func testObjectRendersInSortedKeyOrder() {
        // Sorted-key order makes the rendering deterministic across runs
        // (Swift `Dictionary` iteration order is not stable otherwise).
        let v: ToolValue = .object([
            "z": .number(2),
            "a": .string("first"),
            "m": .boolean(false),
        ])
        XCTAssertEqual(v.description, "{a: first, m: false, z: 2}")
    }

    func testNestedArrayOfObjects() {
        // Mirrors a `headers=[{name: ..., value: ...}]`-style call argument.
        let v: ToolValue = .array([
            .object(["name": .string("X-Test"), "value": .string("1")]),
            .object(["name": .string("Accept"), "value": .string("json")]),
        ])
        XCTAssertEqual(v.description, "[{name: X-Test, value: 1}, {name: Accept, value: json}]")
    }

    func testStringValueAccessorOnlySucceedsForString() {
        // Confirms the OLD behaviour we deliberately moved away from:
        // `stringValue` would have collapsed `.number(5)` to nil, then
        // `?? ""` would have rendered it as the empty string. The new
        // `.description` path is the correct one for prompt construction.
        XCTAssertEqual(ToolValue.string("x").stringValue, "x")
        XCTAssertNil(ToolValue.number(5).stringValue)
        XCTAssertNil(ToolValue.boolean(true).stringValue)
        XCTAssertNil(ToolValue.array([.string("y")]).stringValue)
        XCTAssertNil(ToolValue.object(["k": .string("v")]).stringValue)
        XCTAssertNil(ToolValue.null.stringValue)
    }
}
