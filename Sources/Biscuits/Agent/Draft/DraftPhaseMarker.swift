import Foundation

/// Shared name + argument keys for the out-of-band phase-boundary signal the
/// agent emits during a Draft Mode turn. The marker is invoked using the same
/// JSON shape as a real tool call, but `AssistantToolRouter` intercepts it
/// before any provider dispatch — no provider conforms to `VMAppToolProvider`
/// with this name. Centralised here so the router, the coordinator, and the
/// system prompt block reference the same string.
enum DraftPhaseMarker {
    /// Tool name the agent invokes to open a new phase.
    static let toolName: String = "draft_phase_marker"

    /// Argument key carrying the short phase name (e.g. "Scan home screen").
    static let nameKey: String = "name"

    /// Argument key carrying a 1-2 line phase description.
    static let summaryKey: String = "summary"
}
