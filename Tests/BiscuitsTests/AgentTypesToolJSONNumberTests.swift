import XCTest
@testable import Biscuits

/// Tests for the NaN/Infinity safety fix in `ToolJSON.description`.
///
/// The recent fix replaced an unconditional `Int(n)` conversion — which
/// traps on NaN, ±Infinity, and values outside `Int`'s representable
/// range — with a guarded path. A malformed model response carrying
/// `.number(.nan)` (e.g. a provider returning `"NaN"` in a tool-result
/// number field) would otherwise crash the whole render path.
final class AgentTypesToolJSONNumberTests: XCTestCase {

    // MARK: - Crash-free NaN / Infinity rendering

    func testNaNDoesNotTrap() {
        let n = ToolJSON.number(.nan)
        // Just calling `.description` must not crash.
        let s = n.description
        XCTAssertFalse(s.isEmpty)
        // Swift's String(_:) for Double NaN is "nan" — anything finite-
        // looking would suggest the guard regressed.
        XCTAssertTrue(s.lowercased().contains("nan"),
                      "NaN must serialize via String(Double), got: \(s)")
    }

    func testPositiveInfinityDoesNotTrap() {
        let n = ToolJSON.number(.infinity)
        let s = n.description
        XCTAssertFalse(s.isEmpty)
        XCTAssertTrue(s.lowercased().contains("inf"),
                      "+Inf must serialize via String(Double), got: \(s)")
    }

    func testNegativeInfinityDoesNotTrap() {
        let n = ToolJSON.number(-.infinity)
        let s = n.description
        XCTAssertFalse(s.isEmpty)
        XCTAssertTrue(s.lowercased().contains("inf"),
                      "-Inf must serialize via String(Double), got: \(s)")
    }

    // MARK: - Out-of-Int-range still safe

    func testBeyondIntMaxDoesNotTrap() {
        // 2^63 is one more than Int64.max → Int(_:) would trap on this on
        // 64-bit platforms. The guard's range check must skip the Int
        // coercion path.
        let big = Double(Int.max) * 2
        let n = ToolJSON.number(big)
        let s = n.description
        XCTAssertFalse(s.isEmpty)
    }

    func testBeyondIntMinDoesNotTrap() {
        let small = Double(Int.min) * 2
        let n = ToolJSON.number(small)
        let s = n.description
        XCTAssertFalse(s.isEmpty)
    }

    // MARK: - Normal cases still render as before

    func testWholeNumberRendersAsInteger() {
        let n = ToolJSON.number(42)
        XCTAssertEqual(n.description, "42",
                       "finite whole numbers still serialize as Int")
    }

    func testNegativeWholeNumberRendersAsInteger() {
        let n = ToolJSON.number(-7)
        XCTAssertEqual(n.description, "-7")
    }

    func testFractionalRendersAsDouble() {
        let n = ToolJSON.number(3.14)
        XCTAssertEqual(n.description, "3.14")
    }

    func testZeroRendersAsInteger() {
        let n = ToolJSON.number(0)
        XCTAssertEqual(n.description, "0")
    }

    // MARK: - Other ToolJSON cases (sanity)

    func testStringDescription() {
        XCTAssertEqual(ToolJSON.string("hi").description, "\"hi\"")
    }

    func testBoolDescription() {
        XCTAssertEqual(ToolJSON.bool(true).description, "true")
        XCTAssertEqual(ToolJSON.bool(false).description, "false")
    }

    func testNullDescription() {
        XCTAssertEqual(ToolJSON.null.description, "null")
    }

    func testArrayDescription() {
        let a = ToolJSON.array([.number(1), .string("x"), .bool(false)])
        XCTAssertEqual(a.description, "[1, \"x\", false]")
    }

    func testObjectDescriptionSortsKeys() {
        // Sorted-keys serialization is load-bearing for cache-key /
        // canonicalization purposes elsewhere; make sure that doesn't
        // regress alongside the number fix.
        let o = ToolJSON.object(["b": .number(2), "a": .number(1)])
        XCTAssertEqual(o.description, "{\"a\": 1, \"b\": 2}")
    }

    // MARK: - foundationValue still works

    func testFoundationValueRoundTripDoesNotCrashOnNaN() {
        let n = ToolJSON.number(.nan)
        // foundationValue returns the raw Double; just make sure it doesn't
        // hit `Int(n)` and crash.
        let fv = n.foundationValue
        XCTAssertTrue(fv is Double)
    }
}
