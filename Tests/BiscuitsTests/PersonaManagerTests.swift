import XCTest
@testable import Biscuits

/// Tests for `PersonaManager` — built-in persona availability, activation /
/// deactivation lifecycle, auto-detection heuristics, explicit switch
/// patterns, system-prompt injection, and tool-definition filtering.
@MainActor
final class PersonaManagerTests: XCTestCase {

    // MARK: - Manifest / built-in catalog

    func testAllBuiltInPersonasAreAvailableOnInit() {
        let manager = PersonaManager()
        // 12 built-in personas per `ExpertPersona.allBuiltIn`.
        XCTAssertEqual(manager.availablePersonas.count, ExpertPersona.allBuiltIn.count)
        XCTAssertGreaterThanOrEqual(manager.availablePersonas.count, 12)

        // Each domain in the spec must appear exactly once in the built-in set.
        let domains = manager.availablePersonas.map(\.domain)
        XCTAssertEqual(domains.count, Set(domains).count,
                       "Built-in personas must not share a domain.")
    }

    func testEveryBuiltInPersonaHasAtLeastOneGuardrail() {
        // Manifest schema validation: every built-in persona ships with
        // guardrails so the system prompt always carries the disclaimer
        // language. A built-in shipped without guardrails would silently
        // strip the legal/medical/etc. warnings.
        for persona in ExpertPersona.allBuiltIn {
            XCTAssertFalse(persona.guardrails.isEmpty,
                           "Persona \(persona.name) (\(persona.domain.rawValue)) must have at least one guardrail.")
        }
    }

    func testEveryBuiltInPersonaIsMarkedBuiltIn() {
        for persona in ExpertPersona.allBuiltIn {
            XCTAssertTrue(persona.isBuiltIn,
                          "\(persona.name) ships in allBuiltIn but isBuiltIn flag is false.")
        }
    }

    // MARK: - Activation lifecycle

    func testActivateAndDeactivate() {
        let manager = PersonaManager()
        XCTAssertNil(manager.activePersona)

        manager.activate(.legal)
        XCTAssertEqual(manager.activePersona?.domain, .legal)

        manager.deactivate()
        XCTAssertNil(manager.activePersona)
    }

    func testActivateByIDAndByDomain() {
        let manager = PersonaManager()

        manager.activate(byID: "persona-financial")
        XCTAssertEqual(manager.activePersona?.domain, .financial)

        manager.activate(byDomain: .security)
        XCTAssertEqual(manager.activePersona?.domain, .security)
    }

    func testActivateByIDIgnoresUnknownID() {
        let manager = PersonaManager()
        manager.activate(byID: "persona-nonexistent")
        XCTAssertNil(manager.activePersona)
    }

    // MARK: - Auto-detection

    func testAutoDetectRequiresAtLeastTwoKeywordMatches() {
        let manager = PersonaManager()

        // One keyword from the legal list → not enough.
        XCTAssertNil(manager.autoDetect(message: "tell me about copyright"))

        // Two keywords → fires legal persona.
        let detected = manager.autoDetect(message: "I need help with a contract and a copyright issue")
        XCTAssertEqual(detected?.domain, .legal)
    }

    func testAutoDetectReturnsNilForUnrelatedMessages() {
        let manager = PersonaManager()
        XCTAssertNil(manager.autoDetect(message: "what's the weather like today?"))
        XCTAssertNil(manager.autoDetect(message: "hello"))
    }

    func testAutoDetectChoosesHighestKeywordCount() {
        let manager = PersonaManager()
        // Message mixes financial (tax, deduction) and medical (health),
        // but financial has more matches.
        let detected = manager.autoDetect(message: "I want to optimize my tax deduction and review my budget")
        XCTAssertEqual(detected?.domain, .financial)
    }

    // MARK: - Explicit switch detection

    func testExplicitSwitchByPhrase() {
        let manager = PersonaManager()

        XCTAssertEqual(manager.detectExplicitSwitch(message: "ask my lawyer about this")?.domain, .legal)
        XCTAssertEqual(manager.detectExplicitSwitch(message: "as a doctor, what do you think?")?.domain, .medical)
        XCTAssertEqual(manager.detectExplicitSwitch(message: "give me security review notes")?.domain, .security)
    }

    func testExplicitSwitchByPersonaName() {
        let manager = PersonaManager()
        // "switch to" prefix + a persona name should resolve.
        let detected = manager.detectExplicitSwitch(message: "switch to Legal Advisor")
        XCTAssertNotNil(detected)
        XCTAssertEqual(detected?.domain, .legal)
    }

    func testExplicitSwitchReturnsNilOnGenericMessage() {
        let manager = PersonaManager()
        XCTAssertNil(manager.detectExplicitSwitch(message: "hello there"))
    }

    // MARK: - System prompt injection

    func testBuildSystemPromptAdditionsIsEmptyWhenNoPersonaActive() {
        let manager = PersonaManager()
        XCTAssertEqual(manager.buildSystemPromptAdditions(), "")
    }

    func testBuildSystemPromptAdditionsIncludesPersonaNameDomainAndGuardrails() {
        let manager = PersonaManager()
        manager.activate(.legal)
        let prompt = manager.buildSystemPromptAdditions()

        XCTAssertTrue(prompt.contains("<active_persona"), "Must wrap in <active_persona> tag.")
        XCTAssertTrue(prompt.contains("name=\"Legal Advisor\""))
        XCTAssertTrue(prompt.contains("domain=\"legal\""))
        XCTAssertTrue(prompt.contains("Guardrails:"))
        XCTAssertTrue(prompt.contains("</active_persona>"))
    }

    // MARK: - Tool filtering — restriction (deny-list)

    func testFilterToolDefinitionsRespectsRestrictions() {
        let manager = PersonaManager()
        manager.activate(.legal)  // Legal restricts payment_* and order_*.

        // Tools formatted in Anthropic style ({ name, description, ... }).
        let tools: [[String: Any]] = [
            ["name": "files_read"],
            ["name": "payment_charge"],
            ["name": "order_place"],
            ["name": "web_search"],
        ]

        let filtered = manager.filterToolDefinitions(tools)
        let names = filtered.compactMap { $0["name"] as? String }
        XCTAssertEqual(Set(names), ["files_read", "web_search"],
                       "payment_* and order_* must be filtered out for the legal persona.")
    }

    func testFilterToolDefinitionsAllowsAllWhenNoPersonaActive() {
        let manager = PersonaManager()
        let tools: [[String: Any]] = [
            ["name": "files_read"],
            ["name": "payment_charge"],
        ]
        let filtered = manager.filterToolDefinitions(tools)
        XCTAssertEqual(filtered.count, 2)
    }

    func testFilterToolDefinitionsHandlesOpenAIFormat() {
        let manager = PersonaManager()
        manager.activate(.legal)

        // OpenAI nests name under function.name.
        let tools: [[String: Any]] = [
            ["function": ["name": "files_read"]],
            ["function": ["name": "payment_charge"]],
        ]
        let filtered = manager.filterToolDefinitions(tools)
        let names = filtered.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        XCTAssertEqual(names, ["files_read"])
    }

    // MARK: - Custom personas

    func testAddAndRemoveCustomPersona() {
        let manager = PersonaManager()
        let baseline = manager.availablePersonas.count

        let custom = ExpertPersona(
            id: "persona-custom-1",
            name: "Test Persona",
            domain: .custom,
            systemPromptAdditions: "Custom additions",
            toolAccess: [],
            toolRestrictions: [],
            memoryScopes: [],
            guardrails: ["Test guardrail"],
            knowledgeBasePath: nil,
            isBuiltIn: false
        )
        manager.addCustomPersona(custom)
        XCTAssertEqual(manager.availablePersonas.count, baseline + 1)

        manager.removeCustomPersona(id: "persona-custom-1")
        XCTAssertEqual(manager.availablePersonas.count, baseline)
    }

    func testRemoveCustomPersonaDoesNotRemoveBuiltIn() {
        let manager = PersonaManager()
        let baseline = manager.availablePersonas.count
        // Built-in IDs must be protected against removal.
        manager.removeCustomPersona(id: "persona-legal")
        XCTAssertEqual(manager.availablePersonas.count, baseline,
                       "Built-in personas must not be removable via removeCustomPersona.")
    }
}
