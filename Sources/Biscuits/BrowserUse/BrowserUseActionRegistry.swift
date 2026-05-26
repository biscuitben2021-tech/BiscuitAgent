// SOURCE: browser_use/tools/registry/views.py
// SOURCE: browser_use/tools/registry/service.py
//
// Swift port of browser-use's action registry. Minimal subset — drops
// domains, sensitive-data substitution, TOTP, and pydantic-driven schema
// generation (we author JSON schemas via MCPToolHelper instead).
//
// NOTE: "Sequence-termination flags" (terminates_sequence) are not
// supported in this round because Biscuits' agent loop has its own
// completion / verify_completion flow.
//
// NOTE: `RegisteredAction` cannot literally be `Sendable` because
// `parameterSchema: [String: Any]` is heterogeneous JSON-schema shape and
// `handler` is `@MainActor`-isolated. We rely on `@MainActor` isolation
// across the whole registry — the `actions` map and every handler that
// reads it run on the main actor — so cross-isolation Sendable conformance
// is unnecessary.
import Foundation

@MainActor
struct RegisteredAction {
    let name: String
    let description: String
    /// JSON Schema dict suitable for MCPToolHelper.tool's `schema:` parameter.
    let parameterSchema: [String: Any]
    /// True when this action mutates remote / page state. Used to drive
    /// `VMAppToolProvider.isReadOnly(_:)` and the matching
    /// `reportsAuthoritativeMutationStatus` signal so the router escalates
    /// `.auto` matrix matches to `.confirm` for mutating actions.
    let isMutating: Bool
    let handler: @MainActor (_ args: [String: ToolValue]) async throws -> String
}

@MainActor
final class BrowserUseActionRegistry {
    private(set) var actions: [String: RegisteredAction] = [:]

    func register(_ action: RegisteredAction) {
        actions[action.name] = action
    }

    func action(named: String) -> RegisteredAction? {
        actions[named]
    }

    var actionNames: [String] {
        actions.keys.sorted()
    }

    var allActions: [RegisteredAction] {
        actionNames.compactMap { actions[$0] }
    }
}
