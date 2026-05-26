import XCTest
@testable import Biscuits

/// Tests for the action registry's name-keyed storage. The registry is a
/// simple `[String: RegisteredAction]` keyed dictionary — these tests pin
/// down register / lookup / ordering invariants so any future refactor that
/// reorders or de-duplicates entries surfaces here first.
@MainActor
final class BrowserUseActionRegistryTests: XCTestCase {

    private func sampleAction(name: String, isMutating: Bool = false) -> RegisteredAction {
        RegisteredAction(
            name: name,
            description: "sample",
            parameterSchema: [:],
            isMutating: isMutating,
            handler: { _ in "ok" }
        )
    }

    func testRegisterAndLookup() {
        let registry = BrowserUseActionRegistry()
        registry.register(sampleAction(name: "alpha"))
        XCTAssertNotNil(registry.action(named: "alpha"))
        XCTAssertEqual(registry.action(named: "alpha")?.name, "alpha")
    }

    func testActionLookupReturnsNilForUnknownName() {
        let registry = BrowserUseActionRegistry()
        XCTAssertNil(registry.action(named: "missing"))
    }

    func testActionNamesIsSorted() {
        let registry = BrowserUseActionRegistry()
        registry.register(sampleAction(name: "charlie"))
        registry.register(sampleAction(name: "alpha"))
        registry.register(sampleAction(name: "bravo"))
        XCTAssertEqual(registry.actionNames, ["alpha", "bravo", "charlie"])
    }

    func testRegisterReplacesPriorEntryWithSameName() {
        let registry = BrowserUseActionRegistry()
        registry.register(sampleAction(name: "foo", isMutating: false))
        registry.register(sampleAction(name: "foo", isMutating: true))
        XCTAssertEqual(registry.actions.count, 1)
        XCTAssertTrue(registry.action(named: "foo")?.isMutating ?? false)
    }

    func testAllActionsRespectsSortedNames() {
        let registry = BrowserUseActionRegistry()
        registry.register(sampleAction(name: "zulu"))
        registry.register(sampleAction(name: "alpha"))
        let names = registry.allActions.map(\.name)
        XCTAssertEqual(names, ["alpha", "zulu"])
    }

    func testRegisteredActionRetainsHandler() async throws {
        let registry = BrowserUseActionRegistry()
        registry.register(RegisteredAction(
            name: "echo",
            description: "",
            parameterSchema: [:],
            isMutating: false,
            handler: { args in
                if let v = args["msg"]?.stringValue { return "echo:\(v)" }
                return "echo:<missing>"
            }
        ))
        let action = try XCTUnwrap(registry.action(named: "echo"))
        let result = try await action.handler(["msg": .string("hi")])
        XCTAssertEqual(result, "echo:hi")
    }
}
