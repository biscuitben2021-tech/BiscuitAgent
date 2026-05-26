// WeatherStockTool.swift — Tier 3 weather + stock (tooladd4-22-4:16plan.md §Tier 3).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Two MCP tools:
//   weather_now   — current conditions via Apple's WeatherKit. Requires the
//                   `com.apple.developer.weatherkit` entitlement; if absent,
//                   returns an actionable error pointing at Xcode's
//                   Capabilities pane. Accepts a free-form address OR "lat,lon".
//   stock_quote   — current quote via Finnhub (or any Finnhub-compatible
//                   provider). The user supplies an API key in the Credentials
//                   vault at key "finnhub" (via `credentials_write`). If the key
//                   is missing, the tool returns an actionable error.
//
// Privacy:
//   - No location permission is taken by `weather_now` — the caller supplies
//     either an address (forward-geocoded via CLGeocoder) or a literal
//     "lat,lon" coordinate pair.
//   - `stock_quote` hits the Finnhub public API; the only thing that leaves
//     the device is the user-supplied symbol. The API key itself rides in
//     the `X-Finnhub-Token` header.

import Foundation
import CoreLocation
#if canImport(WeatherKit)
import WeatherKit
#endif

@MainActor
final class WeatherStockTool: AgentToolProvider {
    let appID = "agent_weather_stock"
    let providedToolNames = ["weather_now", "stock_quote"]
    let toolVersion = "1.0.0"

    /// Timeout for the stock-quote HTTP call. WeatherKit manages its own.
    static let stockTimeoutSeconds: TimeInterval = 12

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "weather_now",
                   description: "Return current weather conditions (temperature, description, wind, humidity) for a location. Location can be a street address OR a 'lat,lon' coordinate pair. Requires the WeatherKit entitlement.",
                   schema: h.schema(properties: [
                       "location": h.stringProp("Address text or 'lat,lon' (e.g. '37.7749,-122.4194').")
                   ], required: ["location"]), format: format),
            h.tool(name: "stock_quote",
                   description: "Return the current quote (last price, day change %, high/low) for a stock ticker via Finnhub. Requires a Finnhub API key stored in the credentials vault under key 'finnhub'.",
                   schema: h.schema(properties: [
                       "symbol": h.stringProp("Ticker symbol (e.g. 'AAPL').")
                   ], required: ["symbol"]), format: format),
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "weather_now":
            return "Weather: \(call.arguments["location"]?.stringValue ?? "?")"
        case "stock_quote":
            return "Quote: \(call.arguments["symbol"]?.stringValue ?? "?")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        switch input.toolName {
        case "weather_now":  return await executeWeatherNow(input, metadata: metadata)
        case "stock_quote":  return await executeStockQuote(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - weather_now

    private func executeWeatherNow(_ input: AgentToolInput,
                                   metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let location = input.parameters["location"]?.stringValue else {
            return .failure(.permanent("Missing 'location'"), metadata: metadata())
        }
        // Resolve coordinate. Either "lat,lon" or an address that we
        // forward-geocode.
        let coord: CLLocationCoordinate2D
        if let parsed = Self.parseLatLon(location) {
            coord = parsed
        } else {
            let geocoder = CLGeocoder()
            do {
                let placemarks = try await geocoder.geocodeAddressString(location)
                guard let loc = placemarks.first?.location?.coordinate else {
                    return .failure(.permanent("No location found for '\(location)'."),
                                    metadata: metadata())
                }
                coord = loc
            } catch {
                return .failure(.permanent("Geocoding failed: \(error.localizedDescription)"),
                                metadata: metadata())
            }
        }
#if canImport(WeatherKit)
        do {
            let service = WeatherService.shared
            let weather = try await service.weather(for:
                CLLocation(latitude: coord.latitude, longitude: coord.longitude))
            let current = weather.currentWeather
            let tempC = current.temperature.converted(to: .celsius).value
            let tempF = current.temperature.converted(to: .fahrenheit).value
            let windKph = current.wind.speed.converted(to: .kilometersPerHour).value
            let humidityPct = current.humidity * 100
            let desc = current.condition.description
            let summary = """
            \(desc) — \(Int(tempC.rounded()))°C / \(Int(tempF.rounded()))°F
            Wind: \(Int(windKph.rounded())) km/h
            Humidity: \(Int(humidityPct.rounded()))%
            UV index: \(current.uvIndex.value)
            Location: \(coord.latitude), \(coord.longitude)
            """
            return .success(.text(summary), metadata: metadata())
        } catch {
            let raw = error.localizedDescription
            // Tease out the common entitlement-missing case so the error is
            // actionable for the user.
            if raw.contains("not entitled") || raw.contains("entitlement") || raw.contains("403") {
                return .failure(.permanent(
                    "WeatherKit entitlement is missing. Enable `com.apple.developer.weatherkit` in the app's Xcode capabilities pane to use weather_now."
                ), metadata: metadata())
            }
            return .failure(.transient("WeatherKit lookup failed: \(raw)"), metadata: metadata())
        }
#else
        return .failure(.permanent(
            "WeatherKit is not available on this build (missing framework). Rebuild with the WeatherKit entitlement and the `WeatherKit` framework linked."
        ), metadata: metadata())
#endif
    }

    /// Accept "lat,lon" pairs (with optional whitespace and sign). Returns
    /// nil when the string isn't a coordinate.
    static func parseLatLon(_ s: String) -> CLLocationCoordinate2D? {
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2,
              let lat = Double(parts[0]), let lon = Double(parts[1]),
              (-90...90).contains(lat), (-180...180).contains(lon) else {
            return nil
        }
        return CLLocationCoordinate2D(latitude: lat, longitude: lon)
    }

    // MARK: - stock_quote

    private func executeStockQuote(_ input: AgentToolInput,
                                   metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let rawSymbol = input.parameters["symbol"]?.stringValue,
              !rawSymbol.isEmpty else {
            return .failure(.permanent("Missing 'symbol'"), metadata: metadata())
        }
        // Sanity-check ticker grammar. Public tickers are almost always
        // uppercase alphanumerics + `.` / `-` (BRK.B, RY-PR).
        let symbol = rawSymbol.uppercased()
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard symbol.count <= 12,
              symbol.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            return .failure(.permanent("Invalid ticker symbol: '\(rawSymbol)'"),
                            metadata: metadata())
        }
        // Look up the Finnhub API key in the credentials vault.
        guard let apiKey = CredentialStore.shared.loadAPIKey(for: "finnhub"),
              !apiKey.isEmpty else {
            return .failure(.permanent(
                "No Finnhub API key configured. Store one via the Credentials vault (key 'finnhub') in Settings."
            ), metadata: metadata())
        }
        // https://finnhub.io/docs/api/quote
        var comps = URLComponents(string: "https://finnhub.io/api/v1/quote")!
        comps.queryItems = [URLQueryItem(name: "symbol", value: symbol)]
        guard let url = comps.url else {
            return .failure(.permanent("Failed to build Finnhub URL."), metadata: metadata())
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = Self.stockTimeoutSeconds
        req.setValue(apiKey, forHTTPHeaderField: "X-Finnhub-Token")
        do {
            // SSRF: hardcoded host (finnhub.io); LLM controls only the
            // `symbol` query param. See audit table in SSRFGuardedFetcher.swift.
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 401 || http.statusCode == 403 {
                    return .failure(.permanent(
                        "Finnhub rejected the API key (HTTP \(http.statusCode)). Verify the key in Credentials."
                    ), metadata: metadata())
                }
                if http.statusCode == 429 {
                    return .failure(.rateLimited("Finnhub rate limit hit. Wait and retry."),
                                    metadata: metadata())
                }
                if http.statusCode >= 400 {
                    let body = String(data: data.prefix(512), encoding: .utf8) ?? ""
                    return .failure(.transient("Finnhub HTTP \(http.statusCode): \(body)"),
                                    metadata: metadata())
                }
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(.transient("Finnhub returned non-JSON payload."),
                                metadata: metadata())
            }
            // Finnhub's quote response keys: c (current), h (high), l (low),
            // o (open), pc (previous close), d (change), dp (change %), t (ts).
            let c = (obj["c"] as? Double) ?? 0
            if c == 0 {
                // Finnhub returns zeros for unknown symbols.
                return .failure(.notFound("No quote for symbol '\(symbol)'."),
                                metadata: metadata())
            }
            let high = (obj["h"] as? Double) ?? 0
            let low = (obj["l"] as? Double) ?? 0
            let prevClose = (obj["pc"] as? Double) ?? 0
            let change = (obj["d"] as? Double) ?? 0
            let changePct = (obj["dp"] as? Double) ?? 0
            let fmt = NumberFormatter()
            fmt.numberStyle = .decimal
            fmt.maximumFractionDigits = 2
            func fN(_ d: Double) -> String { fmt.string(from: NSNumber(value: d)) ?? String(d) }
            let summary = """
            \(symbol): \(fN(c))  (\(change >= 0 ? "+" : "")\(fN(change)) / \(fN(changePct))%)
            Day high \(fN(high)) • low \(fN(low)) • prev close \(fN(prevClose))
            """
            return .success(.text(summary), metadata: metadata())
        } catch {
            return .failure(.transient("Finnhub request failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }
}
