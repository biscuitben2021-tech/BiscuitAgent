import XCTest
@testable import Biscuits

/// Tests for PersonaTypes — built-in persona integrity and safety guardrails.
final class PersonaTypesTests: XCTestCase {

    // MARK: - Built-In Count

    func testAllBuiltInCount() {
        XCTAssertEqual(ExpertPersona.allBuiltIn.count, 12)
    }

    // MARK: - Unique IDs

    func testAllBuiltInHaveUniqueIDs() {
        let ids = ExpertPersona.allBuiltIn.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "All persona IDs must be unique")
    }

    // MARK: - Guardrails Present

    func testAllPersonasHaveGuardrails() {
        for persona in ExpertPersona.allBuiltIn {
            XCTAssertFalse(persona.guardrails.isEmpty, "\(persona.name) must have guardrails")
        }
    }

    // MARK: - Safety-Critical Personas

    func testLegalGuardrailContainsDisclaimer() {
        let legal = ExpertPersona.legal
        XCTAssertTrue(legal.guardrails.contains { $0.contains("NOT legal advice") },
                       "Legal persona must disclaim it's not legal advice")
    }

    func testFinancialGuardrailContainsDisclaimer() {
        let financial = ExpertPersona.financial
        XCTAssertTrue(financial.guardrails.contains { $0.contains("NOT professional financial advice") },
                       "Financial persona must disclaim it's not financial advice")
    }

    func testMedicalGuardrailContainsDisclaimer() {
        let medical = ExpertPersona.medical
        XCTAssertTrue(medical.guardrails.contains { $0.contains("NOT medical advice") },
                       "Medical persona must disclaim it's not medical advice")
    }

    func testSecurityGuardrailContainsDisclaimer() {
        let security = ExpertPersona.securityAdvisor
        XCTAssertTrue(security.guardrails.contains { $0.contains("NOT a substitute for professional") },
                       "Security persona must disclaim it's not a substitute for professional audit")
    }

    // MARK: - Tool Restrictions

    func testMedicalPersonaRestrictsPaymentTools() {
        let medical = ExpertPersona.medical
        XCTAssertTrue(medical.toolRestrictions.contains("payment_*"))
        XCTAssertTrue(medical.toolRestrictions.contains("email_*"))
    }

    func testLegalPersonaRestrictsPaymentTools() {
        let legal = ExpertPersona.legal
        XCTAssertTrue(legal.toolRestrictions.contains("payment_*"))
    }

    // MARK: - All Are Built-In

    func testAllMarkedAsBuiltIn() {
        for persona in ExpertPersona.allBuiltIn {
            XCTAssertTrue(persona.isBuiltIn, "\(persona.name) should be marked as built-in")
        }
    }

    // MARK: - Codable

    func testPersonaCodableRoundTrip() throws {
        let persona = ExpertPersona.legal
        let data = try JSONEncoder().encode(persona)
        let decoded = try JSONDecoder().decode(ExpertPersona.self, from: data)
        XCTAssertEqual(persona, decoded)
    }

    // MARK: - Domains

    func testAllDomainsRepresented() {
        let domains = Set(ExpertPersona.allBuiltIn.map(\.domain))
        // All 12 non-custom domains should be covered
        let expected: Set<PersonaDomain> = [.legal, .financial, .medical, .technical, .marketing,
                                             .hr, .product, .data, .executive, .creative, .operations, .security]
        XCTAssertEqual(domains, expected)
    }
}
