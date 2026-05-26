// AutonomyResolver.swift — Resolves the effective AutonomyLevel from the
// three-layer storage stack (snapshot > project override > global default)
// and applies it to a tool call.
//
// The resolver does NOT mutate any state — it's a pure function over the
// (settings, project, conversation) tuple. The router calls it once per tool
// dispatch.
//
// Audit: every decision is reported through `AutonomyAuditEntry` so callers
// can write one structured event into the existing AgentEventStore. The
// resolver itself does not log; the router does (so the existing event-row
// shape stays consistent).

import Foundation

// MARK: - Audit entry

/// Structured record of one autonomy-driven decision. Wired into
/// `AgentEventStore` via `metadata` keys so the activity panel can filter
/// on them.
struct AutonomyAuditEntry: Equatable {
    enum Outcome: String { case autoApproved, userApproved, denied, blocked }

    let toolName: String
    let level: AutonomyLevel
    let baseTier: PermissionLevel
    let risk: AutonomyRiskLevel
    let outcome: Outcome
    let reason: String

    /// Compact key/value representation for `AgentEvent.metadata`.
    func metadataDictionary() -> [String: String] {
        [
            "autonomy_level": level.rawValue,
            "matrix_tier": baseTier.rawValue,
            "risk": risk.rawValue,
            "outcome": outcome.rawValue,
            "reason": reason
        ]
    }
}

// MARK: - Resolver

enum AutonomyResolver {
    /// Compute the effective autonomy level for a conversation.
    ///
    /// Order of precedence (most-specific first):
    ///   1. `Conversation.recordedAutonomyLevel` (snapshot from first turn)
    ///   2. `Project.autonomyOverride`           (per-project override)
    ///   3. `BiscuitsSettings.autonomyLevel`     (global default)
    ///
    /// Snapshots win so a mid-flight global change cannot retroactively
    /// loosen permission for in-flight tool calls.
    static func resolve(conversation: Conversation?,
                        project: Project?,
                        settings: BiscuitsSettings) -> AutonomyLevel {
        if let recorded = conversation?.recordedAutonomyLevel {
            return recorded
        }
        if let projectOverride = project?.autonomyOverride {
            return projectOverride
        }
        return settings.autonomyLevel
    }

    /// Compose the autonomy decision with the matrix's per-tool tier. The
    /// matrix is the FLOOR — autonomy can ratchet up but never down.
    /// `restricted` and `blocked` tiers are preserved exactly.
    static func decide(toolName: String,
                       level: AutonomyLevel,
                       matrixTier: PermissionLevel) -> AutonomyPolicyDecision {
        let facts = AutonomyToolClassifier.facts(for: toolName)
        return level.policyDecision(toolName: toolName, baseTier: matrixTier, facts: facts)
    }

    /// Convenience: turn an `AutonomyPolicyDecision` plus context into the
    /// audit entry the router will hand to `AgentEventStore`.
    static func auditEntry(toolName: String,
                           level: AutonomyLevel,
                           matrixTier: PermissionLevel,
                           decision: AutonomyPolicyDecision,
                           userApproved: Bool? = nil) -> AutonomyAuditEntry {
        let facts = AutonomyToolClassifier.facts(for: toolName)
        let risk = AutonomyToolClassifier.risk(toolName: toolName,
                                               baseTier: matrixTier, facts: facts)
        let outcome: AutonomyAuditEntry.Outcome
        let reason: String
        switch decision {
        case .autoAllow:
            outcome = .autoApproved
            reason = "Auto-approved at \(level.displayName) (matrix=\(matrixTier.rawValue))"
        case .requireApproval(let r):
            switch userApproved {
            case .some(true):  outcome = .userApproved; reason = r
            case .some(false): outcome = .denied;       reason = r
            case .none:        outcome = .denied;       reason = r // not yet decided — fail-closed
            }
        case .block(let r):
            outcome = .blocked
            reason = r
        }
        return AutonomyAuditEntry(
            toolName: toolName,
            level: level,
            baseTier: matrixTier,
            risk: risk,
            outcome: outcome,
            reason: reason
        )
    }
}
