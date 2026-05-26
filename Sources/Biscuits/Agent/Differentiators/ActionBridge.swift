import Foundation

// MARK: - Action Bridge
// Framework for real-world actions. Each bridge provides tool definitions
// and returns simulated responses when no API key is configured, or routes
// through real APIs when configured.

enum ActionBridgeCategory: String, Codable {
    case ecommerce, bookings, smartHome, physicalMail
}

// MARK: - E-Commerce Bridge

final class ECommerceBridge: AgentToolProvider {
    let appID = "bridge_ecommerce"
    let providedToolNames = ["product_search", "price_compare", "place_order"]
    let toolVersion = "1.0.0"

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(name: "product_search", description: "Search for products across connected e-commerce platforms. Returns product names, prices, ratings, and availability.",
                              schema: MCPToolHelper.schema(properties: ["query": MCPToolHelper.stringProp("Product search query"), "max_results": MCPToolHelper.intProp("Max results (1-20)")], required: ["query"]), format: format),
            MCPToolHelper.tool(name: "price_compare", description: "Compare prices for a product across multiple platforms.",
                              schema: MCPToolHelper.schema(properties: ["product": MCPToolHelper.stringProp("Product name or URL")], required: ["product"]), format: format),
            MCPToolHelper.tool(name: "place_order", description: "Place an order on a connected e-commerce platform. REQUIRES USER CONFIRMATION before completing purchase.",
                              schema: MCPToolHelper.schema(properties: ["product_id": MCPToolHelper.stringProp("Product ID"), "quantity": MCPToolHelper.intProp("Quantity")], required: ["product_id"]), format: format),
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        switch input.toolName {
        case "product_search":
            let query = input.parameters["query"]?.stringValue ?? "item"
            let maxResults = input.parameters["max_results"]?.intValue ?? 5
            let clampedResults = max(1, min(maxResults, 20))
            let products: [[String: Any]] = (1...clampedResults).map { i in
                [
                    "id": "prod_\(i)",
                    "name": "\(query) - Option \(i)",
                    "price": 19.99 + Double(i) * 10,
                    "rating": 4.0 + Double(i) * 0.1,
                    "in_stock": true,
                    "seller": "Store \(i)"
                ] as [String : Any]
            }
            let response: [String: Any] = ["results": products, "total": clampedResults]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        case "price_compare":
            let product = input.parameters["product"]?.stringValue ?? "item"
            let response: [String: Any] = [
                "product": product,
                "prices": [
                    ["platform": "Amazon", "price": 29.99, "shipping": "Free"],
                    ["platform": "eBay", "price": 27.50, "shipping": 4.99],
                    ["platform": "Walmart", "price": 31.00, "shipping": "Free"]
                ],
                "best_deal": "eBay"
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"), metadata: .measured(start: start, toolVersion: toolVersion))

        case "place_order":
            let productID = input.parameters["product_id"]?.stringValue ?? "unknown"
            let quantity = input.parameters["quantity"]?.intValue ?? 1
            let response: [String: Any] = [
                "status": "confirmation_required",
                "order_summary": [
                    "product_id": productID,
                    "quantity": quantity,
                    "estimated_total": 39.99,
                    "estimated_delivery": "3-5 business days"
                ] as [String : Any],
                "message": "Please confirm this order before it is placed."
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        default:
            return .failure(.notFound("Unknown e-commerce tool: \(input.toolName)"), metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String { "E-commerce: \(call.name)" }
    func isReadOnly(_ toolName: String) -> Bool { toolName != "place_order" }
}

// MARK: - Booking Bridge

final class BookingBridge: AgentToolProvider {
    let appID = "bridge_bookings"
    let providedToolNames = ["restaurant_reserve", "appointment_book", "travel_search"]
    let toolVersion = "1.0.0"

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(name: "restaurant_reserve", description: "Make a restaurant reservation via OpenTable/Resy.",
                              schema: MCPToolHelper.schema(properties: ["restaurant": MCPToolHelper.stringProp("Restaurant name or cuisine"), "date": MCPToolHelper.stringProp("Date (YYYY-MM-DD)"), "time": MCPToolHelper.stringProp("Time (HH:MM)"), "party_size": MCPToolHelper.intProp("Number of guests")], required: ["restaurant", "date", "party_size"]), format: format),
            MCPToolHelper.tool(name: "appointment_book", description: "Schedule an appointment (medical, salon, etc.).",
                              schema: MCPToolHelper.schema(properties: ["service": MCPToolHelper.stringProp("Type of appointment"), "date": MCPToolHelper.stringProp("Preferred date"), "provider": MCPToolHelper.stringProp("Preferred provider (optional)")], required: ["service", "date"]), format: format),
            MCPToolHelper.tool(name: "travel_search", description: "Search for flights, hotels, or car rentals.",
                              schema: MCPToolHelper.schema(properties: ["type": MCPToolHelper.stringProp("flight, hotel, or car"), "from": MCPToolHelper.stringProp("Origin"), "to": MCPToolHelper.stringProp("Destination"), "date": MCPToolHelper.stringProp("Date")], required: ["type", "to", "date"]), format: format),
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        switch input.toolName {
        case "restaurant_reserve":
            let restaurant = input.parameters["restaurant"]?.stringValue ?? "restaurant"
            let date = input.parameters["date"]?.stringValue ?? "2026-04-10"
            let time = input.parameters["time"]?.stringValue ?? "19:00"
            let partySize = input.parameters["party_size"]?.intValue ?? 2
            let response: [String: Any] = [
                "status": "confirmed",
                "reservation": [
                    "restaurant": restaurant,
                    "date": date,
                    "time": time,
                    "party_size": partySize,
                    "confirmation_id": "RES-\(Int.random(in: 10000...99999))"
                ] as [String : Any]
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        case "appointment_book":
            let service = input.parameters["service"]?.stringValue ?? "appointment"
            let date = input.parameters["date"]?.stringValue ?? "2026-04-10"
            let provider = input.parameters["provider"]?.stringValue ?? "First Available"
            let response: [String: Any] = [
                "status": "booked",
                "appointment": [
                    "service": service,
                    "date": date,
                    "provider": provider,
                    "time": "10:30 AM",
                    "confirmation_id": "APT-\(Int.random(in: 10000...99999))"
                ] as [String : Any]
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        case "travel_search":
            let type = input.parameters["type"]?.stringValue ?? "flight"
            let from = input.parameters["from"]?.stringValue ?? "SFO"
            let to = input.parameters["to"]?.stringValue ?? "NYC"
            let date = input.parameters["date"]?.stringValue ?? "2026-04-15"
            let results: String
            switch type {
            case "hotel":
                results = "[SIMULATED] {\"results\": [{\"name\": \"Grand Hotel\", \"location\": \"\(to)\", \"price_per_night\": 189, \"rating\": 4.5}, {\"name\": \"City Inn\", \"location\": \"\(to)\", \"price_per_night\": 129, \"rating\": 4.2}]}"
            case "car":
                results = "[SIMULATED] {\"results\": [{\"company\": \"Hertz\", \"car_type\": \"Sedan\", \"price_per_day\": 45}, {\"company\": \"Enterprise\", \"car_type\": \"SUV\", \"price_per_day\": 65}]}"
            default:
                results = "[SIMULATED] {\"results\": [{\"airline\": \"United\", \"from\": \"\(from)\", \"to\": \"\(to)\", \"date\": \"\(date)\", \"price\": 299, \"departure\": \"08:00\", \"arrival\": \"16:30\"}, {\"airline\": \"Delta\", \"from\": \"\(from)\", \"to\": \"\(to)\", \"date\": \"\(date)\", \"price\": 349, \"departure\": \"10:15\", \"arrival\": \"18:45\"}]}"
            }
            return .success(.text(results), metadata: .measured(start: start, toolVersion: toolVersion))

        default:
            return .failure(.notFound("Unknown booking tool: \(input.toolName)"), metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String { "Booking: \(call.name)" }
    func isReadOnly(_ toolName: String) -> Bool { false }
}

// MARK: - Smart Home Bridge

final class SmartHomeBridge: AgentToolProvider {
    let appID = "bridge_smarthome"
    let providedToolNames = ["device_control", "scene_activate", "sensor_read"]
    let toolVersion = "1.0.0"

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(name: "device_control", description: "Control a smart home device (lights, thermostat, locks, etc.).",
                              schema: MCPToolHelper.schema(properties: ["device": MCPToolHelper.stringProp("Device name"), "action": MCPToolHelper.stringProp("on, off, set, toggle"), "value": MCPToolHelper.stringProp("Value for set actions (e.g., temperature)")], required: ["device", "action"]), format: format),
            MCPToolHelper.tool(name: "scene_activate", description: "Activate a smart home scene (e.g., 'movie mode', 'goodnight').",
                              schema: MCPToolHelper.schema(properties: ["scene": MCPToolHelper.stringProp("Scene name")], required: ["scene"]), format: format),
            MCPToolHelper.tool(name: "sensor_read", description: "Read sensor data (temperature, humidity, motion, energy usage).",
                              schema: MCPToolHelper.schema(properties: ["sensor": MCPToolHelper.stringProp("Sensor name or room"), "metric": MCPToolHelper.stringProp("What to read: temperature, humidity, motion, energy")], required: ["sensor"]), format: format),
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        switch input.toolName {
        case "device_control":
            let device = input.parameters["device"]?.stringValue ?? "device"
            let action = input.parameters["action"]?.stringValue ?? "toggle"
            let value = input.parameters["value"]?.stringValue
            let state = value.map { "\(action) to \($0)" } ?? action
            let response: [String: Any] = [
                "device": device,
                "action": action,
                "new_state": state,
                "success": true
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        case "scene_activate":
            let scene = input.parameters["scene"]?.stringValue ?? "default"
            let response: [String: Any] = ["scene": scene, "activated": true, "devices_affected": 4]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        case "sensor_read":
            let sensor = input.parameters["sensor"]?.stringValue ?? "living room"
            let metric = input.parameters["metric"]?.stringValue ?? "temperature"
            let reading: [String: Any]
            switch metric {
            case "humidity": reading = ["value": 45, "unit": "%"]
            case "motion": reading = ["detected": false, "last_motion": "2 hours ago"]
            case "energy": reading = ["value": 1.2, "unit": "kWh", "period": "today"]
            default: reading = ["value": 72.0, "unit": "°F"]
            }
            let response: [String: Any] = ["sensor": sensor, "metric": metric, "reading": reading]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        default:
            return .failure(.notFound("Unknown smart home tool: \(input.toolName)"), metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String { "Smart Home: \(call.name)" }
    func isReadOnly(_ toolName: String) -> Bool { toolName == "sensor_read" }
}

// MARK: - Physical Mail Bridge

final class MailBridge: AgentToolProvider {
    let appID = "bridge_mail"
    let providedToolNames = ["letter_generate", "physical_mail_send"]
    let toolVersion = "1.0.0"

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        [
            MCPToolHelper.tool(name: "letter_generate", description: "Generate a formatted letter or postcard.",
                              schema: MCPToolHelper.schema(properties: ["content": MCPToolHelper.stringProp("Letter content"), "format": MCPToolHelper.stringProp("letter or postcard"), "recipient_name": MCPToolHelper.stringProp("Recipient name"), "recipient_address": MCPToolHelper.stringProp("Recipient mailing address")], required: ["content", "format"]), format: format),
            MCPToolHelper.tool(name: "physical_mail_send", description: "Send a physical letter/postcard via print-mail service. REQUIRES USER CONFIRMATION.",
                              schema: MCPToolHelper.schema(properties: ["letter_id": MCPToolHelper.stringProp("ID of the generated letter"), "return_address": MCPToolHelper.stringProp("Return address")], required: ["letter_id"]), format: format),
        ]
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        switch input.toolName {
        case "letter_generate":
            let content = input.parameters["content"]?.stringValue ?? ""
            let format = input.parameters["format"]?.stringValue ?? "letter"
            let recipientName = input.parameters["recipient_name"]?.stringValue ?? "Recipient"
            let letterID = "LTR-\(Int.random(in: 100000...999999))"
            let preview = content.count > 100 ? String(content.prefix(100)) + "..." : content
            let response: [String: Any] = [
                "letter_id": letterID,
                "format": format,
                "recipient": recipientName,
                "pages": 1,
                "preview": preview,
                "status": "draft"
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        case "physical_mail_send":
            let letterID = input.parameters["letter_id"]?.stringValue ?? "unknown"
            let response: [String: Any] = [
                "status": "confirmation_required",
                "letter_id": letterID,
                "estimated_delivery": "5-7 business days",
                "cost": 1.50,
                "message": "Please confirm before sending."
            ]
            let json = (try? JSONSerialization.data(withJSONObject: response))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            return .success(.text("[SIMULATED] \(json)"),
                           metadata: .measured(start: start, toolVersion: toolVersion))

        default:
            return .failure(.notFound("Unknown mail tool: \(input.toolName)"), metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String { "Mail: \(call.name)" }
    func isReadOnly(_ toolName: String) -> Bool { toolName == "letter_generate" }
}
