// IDELSPURIMapper.swift — Path <-> LSP URI conversion, with workspace
// containment enforced on every outbound conversion.
// Location: Sources/Biscuits/v2/IDE/
//
// EVERY path the agent supplies MUST pass through `toURI(_:workspace:)` so
// the `WorkspaceHandle.resolveSubpath` check runs before a URI leaves the
// host. The resolve step canonicalises the path, rejects `..` traversal,
// and guarantees the resolved URL sits under the workspace root. If the
// check fails, the mapper throws `LSPError.pathEscape` which the caller
// converts into a tool error.
//
// On macOS, LSP URIs look like `file:///Users/you/Workspace/foo/bar.py`.
// On Windows (future Cookie builds) they look like `file:///C:/Users/you/...`
// — drive letter capitalised, forward slashes only. The mapper is the one
// place that branches on `#if os(...)` so no other code needs to know.

import Foundation

enum IDELSPURIMapper {

    // MARK: - Path → URI

    /// Resolve a workspace-relative path through `WorkspaceHandle`, then
    /// convert the canonical URL to an LSP `file://` URI string. Throws
    /// `LSPError.pathEscape` if the path escapes the workspace, or
    /// `LSPError.workspaceNotOpen` if no workspace handle is available.
    @MainActor
    static func toURI(_ relativePath: String, workspace: WorkspaceHandle?) throws -> String {
        guard let workspace else { throw LSPError.workspaceNotOpen }

        let resolved: URL
        do {
            resolved = try workspace.resolveSubpath(relativePath)
        } catch {
            // Collapse all FilesystemError cases to `pathEscape` for the LSP
            // layer — the LSP consumer (IDE tool + editor) doesn't need the
            // full containment taxonomy, just "this path isn't usable".
            throw LSPError.pathEscape(relativePath)
        }

        return uri(from: resolved)
    }

    /// Convert a canonical host URL to an LSP `file://` URI string. Does not
    /// run any containment check — callers must hand in a URL that has
    /// already cleared `resolveSubpath`. Exposed separately so the language
    /// server client can round-trip the URIs it received from the server
    /// (e.g. on `definition` responses) back to paths for UI navigation.
    static func uri(from url: URL) -> String {
        // `URL.absoluteString` for file URLs already produces the correct
        // `file:///…` form on macOS. On Windows we'd want to uppercase the
        // drive letter; handle that in a future branch when Cookie lands.
        #if os(macOS)
        return url.absoluteString
        #else
        // Belt-and-braces fallback: build the URI manually. Never reached in
        // a Biscuits build, but keeps the branch table tidy.
        let path = url.path
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return "file://\(encoded)"
        #endif
    }

    // MARK: - URI → path

    /// Parse an LSP URI string into a host URL. Returns nil if the URI isn't
    /// a well-formed `file://` URL. Does NOT enforce workspace containment —
    /// callers that receive URIs from a server (e.g. `definition` pointing
    /// outside the workspace to a system library) need the raw URL to decide
    /// how to render it.
    static func url(fromURI uri: String) -> URL? {
        guard let url = URL(string: uri) else { return nil }
        guard url.isFileURL else { return nil }
        return url
    }

    /// Parse a URI and confirm it sits inside the workspace. Returns the
    /// resolved workspace-relative path (e.g. `"Files/report.md"`) when the
    /// URI is safe, nil otherwise. Useful for rendering definition results
    /// in the editor without letting an out-of-workspace URI sneak into a
    /// navigation action.
    @MainActor
    static func workspaceRelativePath(fromURI uri: String, workspace: WorkspaceHandle?) -> String? {
        guard let workspace else { return nil }
        guard let url = url(fromURI: uri) else { return nil }

        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        let rootComponents = workspace.rootURL.pathComponents
        let urlComponents = canonical.pathComponents

        guard urlComponents.starts(with: rootComponents) else { return nil }
        let suffix = urlComponents.dropFirst(rootComponents.count)
        return suffix.joined(separator: "/")
    }
}
