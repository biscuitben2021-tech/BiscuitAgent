// MapsTool.swift — Maps / geocoding / directions (Tier 2 §2.11).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 5 MCP tools backed by MapKit + CoreLocation:
//   maps_geocode:          text address → lat/lon
//   maps_reverse_geocode:  lat/lon → address
//   maps_search:           query (+ optional near) → places
//   maps_directions:       from + to + mode → route summary + ETA
//   maps_distance:         from + to + mode → distance + duration
//
// All .auto. No secrets leave the device; Apple's services are
// rate-limited server-side. Location services TCC is NOT required for
// forward geocoding / place search.

import Foundation
import MapKit
import CoreLocation

@MainActor
final class MapsTool: AgentToolProvider {
    let appID = "agent_maps"
    let providedToolNames = [
        "maps_geocode",
        "maps_reverse_geocode",
        "maps_search",
        "maps_directions",
        "maps_distance"
    ]
    let toolVersion = "1.0.0"

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "maps_geocode",
                   description: "Convert a street address into latitude/longitude via CLGeocoder.",
                   schema: h.schema(properties: [
                       "address": h.stringProp("Free-form address text.")
                   ], required: ["address"]), format: format),
            h.tool(name: "maps_reverse_geocode",
                   description: "Convert latitude/longitude into a postal address.",
                   schema: h.schema(properties: [
                       "lat": ["type": "number", "description": "Latitude."],
                       "lon": ["type": "number", "description": "Longitude."]
                   ], required: ["lat", "lon"]), format: format),
            h.tool(name: "maps_search",
                   description: "Search for places matching a query, optionally biased to a location (`near`).",
                   schema: h.schema(properties: [
                       "query": h.stringProp("Search text, e.g. 'coffee shops'."),
                       "near": h.stringProp("Optional biasing location string (address or place name).")
                   ], required: ["query"]), format: format),
            h.tool(name: "maps_directions",
                   description: "Compute a route between two locations. Returns summary + ETA in minutes.",
                   schema: h.schema(properties: [
                       "from": h.stringProp("Origin (address or place)."),
                       "to": h.stringProp("Destination (address or place)."),
                       "mode": h.stringProp("'driving' (default) / 'walking' / 'transit'.")
                   ], required: ["from", "to"]), format: format),
            h.tool(name: "maps_distance",
                   description: "Compute distance (meters) and duration (seconds) between two locations.",
                   schema: h.schema(properties: [
                       "from": h.stringProp("Origin (address or place)."),
                       "to": h.stringProp("Destination (address or place)."),
                       "mode": h.stringProp("'driving' (default) / 'walking' / 'transit'.")
                   ], required: ["from", "to"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "maps_geocode":
            return "Geocode: \(call.arguments["address"]?.stringValue ?? "")"
        case "maps_reverse_geocode":
            let lat = call.arguments["lat"]?.doubleValue ?? 0
            let lon = call.arguments["lon"]?.doubleValue ?? 0
            return "Reverse-geocode \(lat),\(lon)"
        case "maps_search":
            return "Maps search: \(call.arguments["query"]?.stringValue ?? "")"
        case "maps_directions":
            return "Directions to \(call.arguments["to"]?.stringValue ?? "")"
        case "maps_distance":
            return "Distance to \(call.arguments["to"]?.stringValue ?? "")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "maps_geocode":            return await executeGeocode(input, metadata: metadata)
        case "maps_reverse_geocode":    return await executeReverseGeocode(input, metadata: metadata)
        case "maps_search":             return await executeSearch(input, metadata: metadata)
        case "maps_directions":         return await executeRoute(input, includeSteps: true, metadata: metadata)
        case "maps_distance":           return await executeRoute(input, includeSteps: false, metadata: metadata)
        default:
            return .failure(.permanent("Unknown maps tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeGeocode(_ input: AgentToolInput,
                                metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let addr = (input.parameters["address"]?.stringValue ?? "").trimmedBiscuitsValue
        guard !addr.isEmpty, addr.count <= 1024 else {
            return .failure(.permanent("Missing or oversized 'address'"), metadata: metadata())
        }
        let geocoder = CLGeocoder()
        do {
            let placemarks = try await geocoder.geocodeAddressString(addr)
            guard let first = placemarks.first, let loc = first.location else {
                return .failure(.notFound("Address not geocoded."), metadata: metadata())
            }
            let name = first.name ?? ""
            let body = """
            lat: \(loc.coordinate.latitude)
            lon: \(loc.coordinate.longitude)
            name: \(name)
            city: \(first.locality ?? "")
            region: \(first.administrativeArea ?? "")
            country: \(first.country ?? "")
            """
            return .success(.text(body), metadata: metadata())
        } catch {
            return .failure(.transient("Geocode failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeReverseGeocode(_ input: AgentToolInput,
                                       metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let lat = input.parameters["lat"]?.doubleValue,
              let lon = input.parameters["lon"]?.doubleValue,
              (-90...90).contains(lat), (-180...180).contains(lon) else {
            return .failure(.permanent("Missing or out-of-range lat/lon."), metadata: metadata())
        }
        let coord = CLLocation(latitude: lat, longitude: lon)
        do {
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(coord)
            guard let p = placemarks.first else {
                return .failure(.notFound("No placemark."), metadata: metadata())
            }
            var parts: [String] = []
            if let n = p.name, !n.isEmpty { parts.append("Name: \(n)") }
            if let s = p.thoroughfare, !s.isEmpty { parts.append("Street: \(s)") }
            if let c = p.locality { parts.append("City: \(c)") }
            if let r = p.administrativeArea { parts.append("Region: \(r)") }
            if let z = p.postalCode { parts.append("Postal: \(z)") }
            if let co = p.country { parts.append("Country: \(co)") }
            return .success(.text(parts.joined(separator: "\n")), metadata: metadata())
        } catch {
            return .failure(.transient("Reverse geocode failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeSearch(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let q = (input.parameters["query"]?.stringValue ?? "").trimmedBiscuitsValue
        guard !q.isEmpty, q.count <= 256 else {
            return .failure(.permanent("Missing or oversized 'query'"), metadata: metadata())
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = q

        // Optional biasing to a starting region.
        let near = (input.parameters["near"]?.stringValue ?? "").trimmedBiscuitsValue
        if !near.isEmpty {
            if let loc = try? await CLGeocoder().geocodeAddressString(near).first?.location {
                let center = loc.coordinate
                request.region = MKCoordinateRegion(
                    center: center,
                    span: MKCoordinateSpan(latitudeDelta: 0.2, longitudeDelta: 0.2)
                )
            }
        }
        let search = MKLocalSearch(request: request)
        do {
            let response = try await search.start()
            if response.mapItems.isEmpty {
                return .success(.text("No places found."), metadata: metadata())
            }
            let lines = response.mapItems.prefix(20).map { item -> String in
                let loc = item.placemark.coordinate
                let name = item.name ?? "(unnamed)"
                return "- \(name) @ \(loc.latitude),\(loc.longitude)"
            }
            return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
        } catch {
            return .failure(.transient("Maps search failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeRoute(_ input: AgentToolInput,
                              includeSteps: Bool,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let from = (input.parameters["from"]?.stringValue ?? "").trimmedBiscuitsValue
        let to = (input.parameters["to"]?.stringValue ?? "").trimmedBiscuitsValue
        guard !from.isEmpty, !to.isEmpty else {
            return .failure(.permanent("Missing 'from' or 'to'"), metadata: metadata())
        }
        // BUG FIX: cap endpoint length so an LLM can't fire a multi-megabyte
        // geocode request at CLGeocoder (which is rate-limited globally per
        // Apple ID — exhausting the quota silently breaks every subsequent
        // map call in the app).
        guard from.count <= 1024, to.count <= 1024 else {
            return .failure(.permanent("'from' / 'to' too long (max 1024 chars each)."),
                            metadata: metadata())
        }
        let mode = input.parameters["mode"]?.stringValue ?? "driving"
        let transportType: MKDirectionsTransportType
        switch mode {
        case "walking": transportType = .walking
        case "transit": transportType = .transit
        default: transportType = .automobile
        }
        let geocoder = CLGeocoder()
        do {
            let fromPM = try await geocoder.geocodeAddressString(from).first
            let toPM = try await geocoder.geocodeAddressString(to).first
            guard let fromLoc = fromPM?.location, let toLoc = toPM?.location else {
                return .failure(.notFound("Could not geocode one of the endpoints."), metadata: metadata())
            }
            let fromItem = MKMapItem(placemark: MKPlacemark(coordinate: fromLoc.coordinate))
            let toItem = MKMapItem(placemark: MKPlacemark(coordinate: toLoc.coordinate))
            let req = MKDirections.Request()
            req.source = fromItem
            req.destination = toItem
            req.transportType = transportType
            let directions = MKDirections(request: req)
            let response = try await directions.calculate()
            guard let route = response.routes.first else {
                return .failure(.notFound("No route found."), metadata: metadata())
            }
            let meters = route.distance
            let seconds = route.expectedTravelTime
            var body = """
            Distance: \(Int(meters)) m (\(String(format: "%.2f", meters / 1000.0)) km)
            Duration: \(Int(seconds / 60.0)) min
            Mode: \(mode)
            """
            if includeSteps {
                let summary = route.steps.prefix(25).compactMap { step -> String? in
                    step.instructions.isEmpty ? nil
                        : "- \(step.instructions) (\(Int(step.distance)) m)"
                }.joined(separator: "\n")
                if !summary.isEmpty {
                    body += "\n\nSteps:\n\(summary)"
                }
            }
            return .success(.text(body), metadata: metadata())
        } catch {
            return .failure(.transient("Directions failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }
}
