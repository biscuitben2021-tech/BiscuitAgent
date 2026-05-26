// ContainmentMode.swift — Containment rule selector for workspace-scoped paths.
// Location: Sources/Biscuits/v2/Workspace/
//
// Every filesystem entry point takes a `ContainmentMode` so the caller states
// which subset of the workspace it is allowed to touch. Credentials/ is
// denied by default — only `credentials_*` tools, which explicitly pass
// `.credentialsOnly`, can access it, and only after the CredentialsLock is
// unlocked.

import Foundation

/// Which subset of the workspace a given filesystem op is allowed to reach.
enum ContainmentMode: Equatable {
    /// Anywhere inside the workspace root, including `Credentials/`. Only
    /// used by internal maintenance code (migration, backups). Agent-facing
    /// tools must never use this.
    case workspaceOnly

    /// Inside the workspace root but NOT inside `Credentials/`. This is the
    /// default for every agent-facing file tool.
    case workspaceExcludingCreds

    /// Inside `Credentials/` only. Callers additionally need the
    /// `CredentialsLock` to be in an `.unlocked` state at the time of the
    /// operation — `WorkspaceHandle.resolveSubpath` enforces this.
    case credentialsOnly
}
