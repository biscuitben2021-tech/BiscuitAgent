import XCTest
@testable import Biscuits

@MainActor
final class UtilityToolsTests: XCTestCase {
    private var tool: UtilityTools!

    override func setUp() async throws {
        try await super.setUp()
        tool = UtilityTools()
    }

    override func tearDown() async throws {
        tool = nil
        try await super.tearDown()
    }

    func testRegexTestReportsMatchesAndCaptureGroups() async {
        let output = await tool.executeStandard(input(
            "regex_test",
            [
                "pattern": .string(#"(\w+)=(\d+)"#),
                "text": .string("a=1 b=22"),
            ]
        ))

        XCTAssertTrue(output.success)
        XCTAssertTrue(output.data.asText.contains("Matches (2):"))
        XCTAssertTrue(output.data.asText.contains(#"g1="a""#))
        XCTAssertTrue(output.data.asText.contains(#"g2="1""#))
    }

    func testRegexTestRejectsUnsupportedFlags() async {
        let output = await tool.executeStandard(input(
            "regex_test",
            [
                "pattern": .string("a"),
                "text": .string("a"),
                "flags": .string("z"),
            ]
        ))

        XCTAssertFalse(output.success)
        XCTAssertEqual(output.error?.code, "PERMANENT")
        XCTAssertTrue(output.error?.message.contains("Unsupported flag") == true)
    }

    func testHashComputeForLiteralInput() async {
        let output = await tool.executeStandard(input(
            "hash_compute",
            [
                "algo": .string("sha256"),
                "input": .string("hello"),
            ]
        ))

        XCTAssertTrue(output.success)
        XCTAssertEqual(output.data.asText, "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824")
    }

    func testUnitConvertHandlesTemperatureAndRejectsCrossDimension() async {
        let fahrenheit = await tool.executeStandard(input(
            "unit_convert",
            [
                "value": .string("0"),
                "from": .string("celsius"),
                "to": .string("fahrenheit"),
            ]
        ))
        XCTAssertTrue(fahrenheit.success)
        XCTAssertEqual(fahrenheit.data.asText, "32 °F")

        let invalid = await tool.executeStandard(input(
            "unit_convert",
            [
                "value": .string("1"),
                "from": .string("meter"),
                "to": .string("second"),
            ]
        ))
        XCTAssertFalse(invalid.success)
        XCTAssertTrue(invalid.error?.message.contains("Cannot convert") == true)
    }

    func testPasswordGenerateBoundsAndCharsetValidation() async {
        let tooShort = await tool.executeStandard(input(
            "password_generate",
            ["length": .number(7)]
        ))
        XCTAssertFalse(tooShort.success)
        XCTAssertTrue(tooShort.error?.message.contains("8..128") == true)

        let noCharset = await tool.executeStandard(input(
            "password_generate",
            [
                "length": .number(12),
                "upper": .boolean(false),
                "lower": .boolean(false),
                "digit": .boolean(false),
                "symbol": .boolean(false),
            ]
        ))
        XCTAssertFalse(noCharset.success)
        XCTAssertTrue(noCharset.error?.message.contains("At least one") == true)

        let ok = await tool.executeStandard(input(
            "password_generate",
            [
                "length": .number(16),
                "upper": .boolean(false),
                "lower": .boolean(true),
                "digit": .boolean(false),
                "symbol": .boolean(false),
            ]
        ))
        XCTAssertTrue(ok.success)
        XCTAssertEqual(ok.data.asText.count, 16)
        XCTAssertNotNil(ok.data.asText.range(of: "^[a-z]{16}$", options: .regularExpression))
    }

    func testUUIDGenerateRejectsUnknownVersion() async {
        let output = await tool.executeStandard(input(
            "uuid_generate",
            ["version": .string("v9")]
        ))

        XCTAssertFalse(output.success)
        XCTAssertTrue(output.error?.message.contains("Unsupported version") == true)
    }

    private func input(_ toolName: String, _ parameters: [String: ToolValue]) -> AgentToolInput {
        AgentToolInput(toolName: toolName, parameters: parameters, context: .empty)
    }
}
