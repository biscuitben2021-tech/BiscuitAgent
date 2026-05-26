// FilesystemError.swift — Error surface for the workspace-scoped filesystem.
// Location: Sources/Biscuits/v2/Workspace/
//
// These errors are thrown by `WorkspaceHandle.resolveSubpath` and the
// hardened `AgentOSFilesystem` APIs. Each case describes a distinct failure
// mode the agent (or calling code) can react to.
//
// Distinguishing `pathTraversal` from `outsideWorkspace` lets the UI show
// the user a precise reason when the agent attempted to escape — both are
// hard denials, but the forensic trail differs.

import Foundation

/// Errors raised by workspace-scoped filesystem operations. Prefer these
/// over generic `LinuxBridgeError.vmNotReady` when the root cause is a
/// boundary violation rather than an I/O or bridge-state problem.
enum FilesystemError: LocalizedError, Equatable {
    /// Path contained a `..` traversal component.
    case pathTraversal(String)
    /// Resolved path landed outside `WorkspaceHandle.rootURL`.
    case outsideWorkspace(String)
    /// Path targets `Credentials/` while the caller is in
    /// `.workspaceExcludingCreds` mode (or the lock is engaged).
    case credentialsLocked(String)
    /// Caller requested `.credentialsOnly` but the resolved path was not
    /// inside `Credentials/`.
    case outsideCredentials(String)
    /// The resolved path is (or traverses) a symbolic link — refused because
    /// every open uses `O_NOFOLLOW` as belt-and-braces against TOCTOU swaps.
    case symlinkRefused(String)
    /// Workspace root is missing or unreadable at the time of the operation.
    case workspaceUnavailable
    /// Path string was empty after trimming.
    case emptyPath

    var errorDescription: String? {
        switch self {
        case .pathTraversal(let p):
            return "Path traversal refused: \(p)"
        case .outsideWorkspace(let p):
            return "Path escapes the workspace: \(p)"
        case .credentialsLocked(let p):
            return "Credentials are locked; cannot access: \(p)"
        case .outsideCredentials(let p):
            return "Path is not inside Credentials/: \(p)"
        case .symlinkRefused(let p):
            return "Refusing to follow symbolic link: \(p)"
        case .workspaceUnavailable:
            return "No workspace has been provisioned yet."
        case .emptyPath:
            return "Empty path."
        }
    }
}
