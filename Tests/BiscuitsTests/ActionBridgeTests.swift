import XCTest
@testable import Biscuits

/// Tests for the `ActionBridge` family of `AgentToolProvider` adapters —
/// `ECommerceBridge`, `BookingBridge`, `SmartHomeBridge`, and `MailBridge`.
///
/// These bridges return SIMULATED responses (prefixed `[SIMULATED]`) so the
/// agent can develop / demo against them without making real-world spends,
/// reservations, mail drops, or device changes. We assert the simulation
/// envelope is present and that tool dispatch routes correctly to the
/// expected branch — we do NOT assert exact body content (which is partly
/// random, e.g. confirmation IDs).
@MainActor
final class ActionBridgeTests: XCTestCase {

    // MARK: - ECommerceBridge

    func testECommerceProductSearchReturnsSimulatedResults() async {
        let bridge = ECommerceBridge()
        XCTAssertEqual(bridge.appID, "bridge_ecommerce")
        XCTAssertEqual(Set(bridge.providedToolNames),
                       ["product_search", "price_compare", "place_order"])

        let input = AgentToolInput(
            toolName: "product_search",
            parameters: ["query": .string("laptop"), "max_results": .number(3)],
            context: .empty
        )
        let output = await bridge.executeStandard(input)

        XCTAssertTrue(output.success)
        XCTAssertTrue(output.data.asText.contains("[SIMULATED]"),
                      "Simulated path must tag output for clarity.")
        XCTAssertTrue(output.data.asText.contains("laptop"),
                      "Query must echo into the simulated result.")
    }

    func testECommercePlaceOrderRequestsConfirmation() async {
        let bridge = ECommerceBridge()
        let input = AgentToolInput(
            toolName: "place_order",
            parameters: ["product_id": .string("p123"), "quantity": .number(2)],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertTrue(output.success)
        XCTAssertTrue(output.data.asText.contains("confirmation_required"),
                      "place_order must surface confirmation_required.")
        XCTAssertTrue(output.data.asText.contains("p123"))
    }

    func testECommerceUnknownToolReturnsFailure() async {
        let bridge = ECommerceBridge()
        let input = AgentToolInput(
            toolName: "unknown_ecom_tool",
            parameters: [:],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertFalse(output.success)
        XCTAssertEqual(output.error?.code, "NOT_FOUND")
    }

    func testECommerceIsReadOnlyOnlyForSearchAndCompare() {
        let bridge = ECommerceBridge()
        XCTAssertTrue(bridge.isReadOnly("product_search"))
        XCTAssertTrue(bridge.isReadOnly("price_compare"))
        XCTAssertFalse(bridge.isReadOnly("place_order"),
                       "place_order mutates external state — must NOT be marked read-only.")
    }

    // MARK: - BookingBridge

    func testBookingRestaurantReserveSimulated() async {
        let bridge = BookingBridge()
        XCTAssertEqual(bridge.appID, "bridge_bookings")

        let input = AgentToolInput(
            toolName: "restaurant_reserve",
            parameters: [
                "restaurant": .string("Test Bistro"),
                "date": .string("2026-12-15"),
                "time": .string("19:30"),
                "party_size": .number(4),
            ],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertTrue(output.success)
        let body = output.data.asText
        XCTAssertTrue(body.contains("[SIMULATED]"))
        XCTAssertTrue(body.contains("Test Bistro"))
        XCTAssertTrue(body.contains("confirmation_id"))
    }

    func testBookingAppointmentBookHasDefaultProvider() async {
        let bridge = BookingBridge()
        let input = AgentToolInput(
            toolName: "appointment_book",
            parameters: ["service": .string("dentist"), "date": .string("2026-10-01")],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertTrue(output.success)
        XCTAssertTrue(output.data.asText.contains("dentist"))
        XCTAssertTrue(output.data.asText.contains("First Available"),
                      "Missing provider should fall back to 'First Available'.")
    }

    func testBookingTravelSearchRoutesByType() async {
        let bridge = BookingBridge()
        for (type, expectedSubstring) in [
            ("hotel", "Grand Hotel"),
            ("car", "Hertz"),
            ("flight", "United"),
        ] {
            let input = AgentToolInput(
                toolName: "travel_search",
                parameters: [
                    "type": .string(type),
                    "to": .string("NYC"),
                    "date": .string("2026-04-15"),
                ],
                context: .empty
            )
            let output = await bridge.executeStandard(input)
            XCTAssertTrue(output.success, "travel_search type=\(type) should succeed.")
            XCTAssertTrue(output.data.asText.contains(expectedSubstring),
                          "travel_search type=\(type) should branch to \(expectedSubstring).")
        }
    }

    func testBookingIsNeverReadOnly() {
        let bridge = BookingBridge()
        // Every booking action commits to a third party — none should be
        // marked read-only.
        XCTAssertFalse(bridge.isReadOnly("restaurant_reserve"))
        XCTAssertFalse(bridge.isReadOnly("appointment_book"))
        XCTAssertFalse(bridge.isReadOnly("travel_search"))
    }

    // MARK: - SmartHomeBridge

    func testSmartHomeDeviceControl() async {
        let bridge = SmartHomeBridge()
        XCTAssertEqual(bridge.appID, "bridge_smarthome")

        let input = AgentToolInput(
            toolName: "device_control",
            parameters: [
                "device": .string("living room lamp"),
                "action": .string("on"),
            ],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertTrue(output.success)
        XCTAssertTrue(output.data.asText.contains("living room lamp"))
        XCTAssertTrue(output.data.asText.contains("[SIMULATED]"))
    }

    func testSmartHomeSensorReadBranchesByMetric() async {
        let bridge = SmartHomeBridge()
        for (metric, expectedSubstring) in [
            ("humidity", "\"%\""),
            ("motion", "detected"),
            ("energy", "kWh"),
            ("temperature", "°F"),
        ] {
            let input = AgentToolInput(
                toolName: "sensor_read",
                parameters: ["sensor": .string("room"), "metric": .string(metric)],
                context: .empty
            )
            let output = await bridge.executeStandard(input)
            XCTAssertTrue(output.success)
            XCTAssertTrue(output.data.asText.contains(expectedSubstring),
                          "sensor_read metric=\(metric) should include \(expectedSubstring)")
        }
    }

    func testSmartHomeSensorReadIsReadOnlyButControlIsNot() {
        let bridge = SmartHomeBridge()
        XCTAssertTrue(bridge.isReadOnly("sensor_read"))
        XCTAssertFalse(bridge.isReadOnly("device_control"))
        XCTAssertFalse(bridge.isReadOnly("scene_activate"))
    }

    // MARK: - MailBridge

    func testMailLetterGenerateProducesDraft() async {
        let bridge = MailBridge()
        XCTAssertEqual(bridge.appID, "bridge_mail")

        let input = AgentToolInput(
            toolName: "letter_generate",
            parameters: [
                "content": .string("Dear Sir or Madam,"),
                "format": .string("letter"),
                "recipient_name": .string("Alice"),
                "recipient_address": .string("1 Test Way"),
            ],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertTrue(output.success)
        let body = output.data.asText
        XCTAssertTrue(body.contains("letter_id"))
        XCTAssertTrue(body.contains("Alice"))
        XCTAssertTrue(body.contains("\"status\": \"draft\""))
    }

    func testMailPhysicalSendRequestsConfirmation() async {
        let bridge = MailBridge()
        let input = AgentToolInput(
            toolName: "physical_mail_send",
            parameters: ["letter_id": .string("LTR-123456")],
            context: .empty
        )
        let output = await bridge.executeStandard(input)
        XCTAssertTrue(output.success)
        XCTAssertTrue(output.data.asText.contains("confirmation_required"),
                      "Physical mail send must surface confirmation_required.")
        XCTAssertTrue(output.data.asText.contains("LTR-123456"))
    }

    func testMailLetterGenerateIsReadOnlyAndSendIsNot() {
        let bridge = MailBridge()
        XCTAssertTrue(bridge.isReadOnly("letter_generate"))
        XCTAssertFalse(bridge.isReadOnly("physical_mail_send"))
    }

    // MARK: - Tool definitions

    func testAllBridgesPublishTheirToolDefinitions() {
        let bridges: [any AgentToolProvider] = [
            ECommerceBridge(),
            BookingBridge(),
            SmartHomeBridge(),
            MailBridge(),
        ]
        for bridge in bridges {
            let anthDefs = bridge.toolDefinitions(format: .anthropic)
            let oaiDefs = bridge.toolDefinitions(format: .openAI)
            XCTAssertEqual(anthDefs.count, bridge.providedToolNames.count,
                           "\(bridge.appID): anthropic tool definitions count must match providedToolNames.")
            XCTAssertEqual(oaiDefs.count, bridge.providedToolNames.count,
                           "\(bridge.appID): openAI tool definitions count must match providedToolNames.")
        }
    }
}
