import XCTest
@testable import Biscuits

/// Tests for CustomToolManifest validation — user-supplied tool manifests must be
/// validated to prevent injection and malformed endpoints.
final class CustomToolManifestTests: XCTestCase {

    private func makeValid() -> CustomToolManifest {
        CustomToolManifest(
            id: "weather-api",
            name: "Weather API",
            description: "Get weather data",
            endpoint: "https://api.weather.com",
            tools: [
                CustomToolAction(name: "get_forecast", description: "Get forecast for a city")
            ]
        )
    }

    // MARK: - validate

    func testValidManifestReturnsNil() {
        XCTAssertNil(CustomToolManifest.validate(makeValid()))
    }

    func testEmptyIDFails() {
        var m = makeValid(); m.id = ""
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testEmptyNameFails() {
        var m = makeValid(); m.name = ""
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testInvalidEndpointFails() {
        var m = makeValid(); m.endpoint = ""
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testEmptyToolsFails() {
        var m = makeValid(); m.tools = []
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testToolWithEmptyNameFails() {
        var m = makeValid()
        m.tools = [CustomToolAction(name: "", description: "desc")]
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testToolNameWithSpacesFails() {
        var m = makeValid()
        m.tools = [CustomToolAction(name: "bad name", description: "desc")]
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testToolWithEmptyDescriptionFails() {
        var m = makeValid()
        m.tools = [CustomToolAction(name: "valid_name", description: "")]
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testManifestIDWithSpacesFails() {
        var m = makeValid(); m.id = "bad id"
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testAPIKeyAuthWithoutHeaderFails() {
        var m = makeValid()
        m.auth = CustomToolAuth(type: .apiKey, header: "")
        XCTAssertNotNil(CustomToolManifest.validate(m))
    }

    func testAPIKeyAuthWithHeaderPasses() {
        var m = makeValid()
        m.auth = CustomToolAuth(type: .apiKey, header: "X-API-Key")
        XCTAssertNil(CustomToolManifest.validate(m))
    }

    func testBearerAuthPassesWithoutHeader() {
        var m = makeValid()
        m.auth = CustomToolAuth(type: .bearer)
        XCTAssertNil(CustomToolManifest.validate(m))
    }

    func testIDWithDashesAndUnderscoresValid() {
        var m = makeValid(); m.id = "my-tool_v2"
        XCTAssertNil(CustomToolManifest.validate(m))
    }

    // MARK: - qualifiedName

    func testQualifiedName() {
        let name = CustomToolManifest.qualifiedName(manifestID: "weather", actionName: "get_forecast")
        XCTAssertEqual(name, "custom__weather__get_forecast")
    }

    // MARK: - Codable

    func testCodableRoundTrip() throws {
        let manifest = makeValid()
        let data = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(CustomToolManifest.self, from: data)
        XCTAssertEqual(manifest, decoded)
    }
}
