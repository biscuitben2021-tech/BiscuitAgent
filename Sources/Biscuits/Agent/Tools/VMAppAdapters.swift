import Foundation

// MARK: - VM App Adapter Registry
// Wraps all existing VM apps through the standard AgentToolProvider interface.
// Each adapter adds timing metadata, structured error classification, and
// event logging without modifying the original VM app code.

/// Creates adapters for all registered VM apps and provides metadata enrichment.
@MainActor
final class VMAppAdapterRegistry {
    private(set) var adapters: [String: VMAppToolProviderAdapter] = [:]

    /// Wrap an existing VM app tool provider and track it.
    @discardableResult
    func adapt(_ provider: any VMAppToolProvider) -> VMAppToolProviderAdapter {
        let adapter = VMAppToolProviderAdapter(wrapping: provider)
        adapters[adapter.appID] = adapter
        return adapter
    }

    /// Get the adapter for a specific app.
    func adapter(for appID: String) -> VMAppToolProviderAdapter? {
        adapters[appID]
    }

    /// Get all adapters.
    var all: [VMAppToolProviderAdapter] {
        Array(adapters.values)
    }
}

// MARK: - Enhanced Adapter with Error Classification

/// Extended adapter that classifies errors from VM app results into the
/// structured AgentToolError categories used by the self-healing system.
final class ClassifyingVMAppAdapter: AgentToolProvider {
    private let wrapped: any VMAppToolProvider
    private let eventStore: AgentEventStore?

    var appID: String { wrapped.appID }
    var providedToolNames: [String] { wrapped.providedToolNames }
    var toolVersion: String { "1.0.0" }

    init(wrapping provider: any VMAppToolProvider, eventStore: AgentEventStore? = nil) {
        self.wrapped = provider
        self.eventStore = eventStore
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        wrapped.toolDefinitions(format: format)
    }

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let call = ToolCall(name: input.toolName, arguments: input.parameters)
        let result = await wrapped.execute(call)
        let metadata = AgentToolMetadata.measured(start: start, toolVersion: toolVersion)

        let output: AgentToolOutput
        if result.isError {
            let error = classifyError(result.content, toolName: input.toolName)
            output = .failure(error, metadata: metadata)
        } else {
            output = .success(.text(result.content), metadata: metadata)
        }

        // Log to event store
        eventStore?.logToolCall(toolName: input.toolName, output: output, level: .userFacing)

        return output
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

    // MARK: - Error Classification

    /// Classify a raw error string from a VM app into a structured AgentToolError.
    private func classifyError(_ message: String, toolName: String) -> AgentToolError {
        let lower = message.lowercased()

        // File/path errors
        if lower.contains("not found") || lower.contains("no such file") || lower.contains("does not exist") {
            return .notFound(message)
        }

        // Permission errors
        if lower.contains("permission denied") || lower.contains("not allowed") || lower.contains("forbidden") {
            return AgentToolError(code: "PERMISSION_DENIED", message: message, retryable: false, suggestedFix: "Check file permissions")
        }

        // Missing parameter errors
        if lower.contains("missing") && (lower.contains("parameter") || lower.contains("argument") || lower.contains("required")) {
            return .permanent(message, fix: "Provide all required parameters")
        }

        // Timeout errors
        if lower.contains("timeout") || lower.contains("timed out") {
            return .transient(message)
        }

        // Network errors
        if lower.contains("network") || lower.contains("connection") || lower.contains("unreachable") {
            return .transient(message)
        }

        // VM not running
        if lower.contains("vm is not running") || lower.contains("not booted") || lower.contains("not started") {
            return AgentToolError(code: "VM_NOT_RUNNING", message: message, retryable: true, suggestedFix: "Boot the VM first")
        }

        // Default: non-retryable tool error
        return .permanent(message)
    }
}
