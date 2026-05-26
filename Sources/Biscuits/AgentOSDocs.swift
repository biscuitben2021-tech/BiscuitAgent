// AgentOSDocs.swift — Marker file. Keep this around so tooling that scans
// for the AgentOS subsystem finds a predictable anchor point.
// Location: Sources/Biscuits/v2/
//
// Module status:
//   Phase 1  — scaffolding, feature-flagged off (useAgentOSBackend)
//   Phase 2  — parallel boot path added to WorkspaceBootstrap
//   Phase 3  — typealias LinuxBridge = AgentOSBridge; path prefix migration
//   Phase 4  — Linux VM + OS.swift + VMFirewall + VMPackageManagerApp deleted
//   Phase 5  — OS/linux-master/ removed; typealias removed
//
// Reference design: OS/agentos-v2-final/Apple/buttermilk.py
// (design-only — Biscuits does not execute Python at runtime)

import Foundation

enum AgentOSModule {
    static let version = "0.1.0-phase1"
}
