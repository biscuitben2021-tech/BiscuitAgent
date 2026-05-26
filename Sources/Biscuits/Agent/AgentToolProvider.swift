import Foundation

// MARK: - Agent Tool Provider Protocol

/// Extended tool protocol that adds the standard ToolInput/ToolOutput interface
/// on top of the existing VMAppToolProvider. New tools should conform to this protocol.
/// Existing VM apps are wrapped via VMAppToolProviderAdapter.
protocol AgentToolProvider: VMAppToolProvider {
    /// Execute using the standard agent interface with rich context and structured output.
    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput

    /// Semantic version of this tool implementation.
    var toolVersion: String { get }

    /// Caching policy for a specific tool name owned by this provider. Returning
    /// `.none` (the default) opts the tool out of `ToolResultCache` entirely.
    /// Conformers should only return non-`.none` for read-only tools whose
    /// output is a pure function of their arguments — anything with side effects
    /// or hidden state will leak stale data on a cache hit.
    func cachePolicy(for toolName: String) -> ToolCachePolicy
}

// MARK: - Default Bridge (AgentToolProvider -> VMAppToolProvider)

/// Provides a default `execute(_:)` implementation so that AgentToolProvider conformers
/// automatically work with the existing AssistantToolRouter.
extension AgentToolProvider {
    /// Default: opt out of result caching. Individual providers override this
    /// for read-only, side-effect-free tools.
    func cachePolicy(for toolName: String) -> ToolCachePolicy { .none }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let input = AgentToolInput(
            toolName: call.name,
            parameters: call.arguments,
            context: .empty
        )
        let output = await executeStandard(input)

        if output.success {
            return ToolResultPayload(toolCallID: call.id, content: output.data.asText, isError: false)
        } else {
            let msg = output.error?.message ?? "Unknown error"
            return ToolResultPayload(toolCallID: call.id, content: msg, isError: true)
        }
    }
}

// MARK: - Adapter for Existing VM Apps

/// Wraps an existing VMAppToolProvider (like VMFilesApp, VMBrowserApp, etc.)
/// to produce AgentToolOutput with metadata, without modifying the original app.
final class VMAppToolProviderAdapter: AgentToolProvider {
    private let wrapped: any VMAppToolProvider

    var appID: String { wrapped.appID }
    var providedToolNames: [String] { wrapped.providedToolNames }
    var toolVersion: String { "1.0.0" }

    init(wrapping provider: any VMAppToolProvider) {
        self.wrapped = provider
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        wrapped.toolDefinitions(format: format)
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await wrapped.execute(call)

        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)

        if result.isError {
            return .failure(
                AgentToolError(
                    code: "TOOL_ERROR",
                    message: result.content,
                    retryable: false,
                    suggestedFix: nil
                ),
                metadata: metadata
            )
        } else {
            return .success(.text(result.content), metadata: metadata)
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        await wrapped.execute(call)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        wrapped.describeToolCall(call)
    }

    func isReadOnly(_ toolName: String) -> Bool {
        wrapped.isReadOnly(toolName)
    }

    func reportsAuthoritativeMutationStatus(for toolName: String) -> Bool {
        wrapped.reportsAuthoritativeMutationStatus(for: toolName)
    }
}
