// PackageManagerTool.swift — brew / npm / pip / cargo (Tier 2 §2.10).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes package-manager tools across four ecosystems:
//   brew:  search / info / install / uninstall / outdated / upgrade
//   npm:   search / info / install (workspace-scoped) / uninstall / audit
//   pip:   search (via PyPI JSON) / info / install / uninstall
//   cargo: search / info / add / remove
//
// Security:
//   - Package names validated per ecosystem grammar.
//   - Version strings validated as semver or explicit 'latest'/'stable'.
//   - All invocations via argv Process, never via /bin/sh -c.
//   - Workspace-scoped installs where possible (`npm --prefix`, `pip --target`).
//   - Global installs are flagged and route through the .restricted tier
//     (enforced by PermissionMatrix).
//   - --ignore-scripts is NOT passed; user confirmation is load-bearing.

import Foundation

@MainActor
final class PackageManagerTool: AgentToolProvider {
    let appID = "agent_package_manager"
    let providedToolNames = [
        "brew_search", "brew_info", "brew_install", "brew_uninstall", "brew_outdated", "brew_upgrade",
        "npm_search", "npm_info", "npm_install", "npm_uninstall", "npm_audit",
        "pip_search", "pip_info", "pip_install", "pip_uninstall",
        "cargo_search", "cargo_info", "cargo_add", "cargo_remove"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    static let runTimeoutSeconds: TimeInterval = 300

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        let pkgProp = h.stringProp("Package name.")
        let verProp = h.stringProp("Optional version. Accepts a full semver (1.2.3, 1.2.3-beta.1, 1.2.3+build) or any npm/pip/cargo-compatible version constraint string (e.g. ^1.0.0, ~0.2, >=1.5), plus the literal 'latest' or 'stable'.")
        let workspaceDirProp = h.stringProp("Workspace-relative directory to install into. Optional; defaults to workspace root.")
        return [
            // brew
            h.tool(name: "brew_search",
                   description: "Search Homebrew for a formula or cask.",
                   schema: h.schema(properties: ["query": h.stringProp("Search term.")],
                                    required: ["query"]), format: format),
            h.tool(name: "brew_info",
                   description: "Show details about a Homebrew formula.",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            h.tool(name: "brew_install",
                   description: "Install a Homebrew formula. Global — affects all users of this Mac.",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            h.tool(name: "brew_uninstall",
                   description: "Uninstall a Homebrew formula.",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            h.tool(name: "brew_outdated",
                   description: "List outdated Homebrew formulae.",
                   schema: h.schema(properties: [:], required: []), format: format),
            h.tool(name: "brew_upgrade",
                   description: "Upgrade an outdated formula (or all).",
                   schema: h.schema(properties: ["name": h.stringProp("Optional formula name. Omit to upgrade all.")],
                                    required: []), format: format),
            // npm
            h.tool(name: "npm_search",
                   description: "Search the npm registry.",
                   schema: h.schema(properties: ["query": h.stringProp("Search term.")],
                                    required: ["query"]), format: format),
            h.tool(name: "npm_info",
                   description: "Show details about an npm package.",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            h.tool(name: "npm_install",
                   description: "Install an npm package into a workspace directory (uses --prefix).",
                   schema: h.schema(properties: [
                       "name": pkgProp, "version": verProp, "install_dir": workspaceDirProp
                   ], required: ["name"]), format: format),
            h.tool(name: "npm_uninstall",
                   description: "Uninstall an npm package from a workspace directory.",
                   schema: h.schema(properties: [
                       "name": pkgProp, "install_dir": workspaceDirProp
                   ], required: ["name"]), format: format),
            h.tool(name: "npm_audit",
                   description: "Run `npm audit` in a workspace directory. Returns vulnerability report.",
                   schema: h.schema(properties: [
                       "install_dir": workspaceDirProp
                   ], required: []), format: format),
            // pip
            h.tool(name: "pip_search",
                   description: "Search PyPI via the JSON API (pip search is disabled upstream).",
                   schema: h.schema(properties: ["query": h.stringProp("Search term.")],
                                    required: ["query"]), format: format),
            h.tool(name: "pip_info",
                   description: "Show details about a PyPI package.",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            h.tool(name: "pip_install",
                   description: "Install a Python package into a workspace directory via pip --target.",
                   schema: h.schema(properties: [
                       "name": pkgProp, "version": verProp, "install_dir": workspaceDirProp
                   ], required: ["name"]), format: format),
            h.tool(name: "pip_uninstall",
                   description: "Uninstall a Python package (user environment).",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            // cargo
            h.tool(name: "cargo_search",
                   description: "Search crates.io via `cargo search`.",
                   schema: h.schema(properties: ["query": h.stringProp("Search term.")],
                                    required: ["query"]), format: format),
            h.tool(name: "cargo_info",
                   description: "Show details about a crate.",
                   schema: h.schema(properties: ["name": pkgProp], required: ["name"]), format: format),
            h.tool(name: "cargo_add",
                   description: "Add a dependency to a workspace Cargo project.",
                   schema: h.schema(properties: [
                       "name": pkgProp, "version": verProp,
                       "project_dir": h.stringProp("Workspace-relative path to the Cargo project (defaults to workspace root).")
                   ], required: ["name"]), format: format),
            h.tool(name: "cargo_remove",
                   description: "Remove a dependency from a workspace Cargo project.",
                   schema: h.schema(properties: [
                       "name": pkgProp,
                       "project_dir": h.stringProp("Workspace-relative path to the Cargo project.")
                   ], required: ["name"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName.hasSuffix("_search") || toolName.hasSuffix("_info")
            || toolName == "brew_outdated" || toolName == "npm_audit"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let name = call.arguments["name"]?.stringValue ?? ""
        return "\(call.name): \(name)"
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        // BUG FIX: reject queries that start with '-' or are empty so the
        // underlying CLI can't interpret them as a flag. Applies to every
        // *_search / cargo_info path below.
        func safeQuery(_ key: String) -> String? {
            let v = req(key, input) ?? ""
            if v.isEmpty || v.hasPrefix("-") { return nil }
            return v
        }

        switch input.toolName {
        // brew
        case "brew_search":
            guard let q = safeQuery("query") else {
                return .failure(.permanent("Missing or invalid 'query'"), metadata: metadata())
            }
            return await runEnv("brew", ["search", q], metadata)
        case "brew_info":
            guard let n = req("name", input), Self.isValidBrewName(n) else {
                return .failure(.permanent("Invalid brew formula name"), metadata: metadata())
            }
            return await runEnv("brew", ["info", n], metadata)
        case "brew_install":
            guard let n = req("name", input), Self.isValidBrewName(n) else {
                return .failure(.permanent("Invalid brew formula name"), metadata: metadata())
            }
            return await runEnv("brew", ["install", n], metadata)
        case "brew_uninstall":
            guard let n = req("name", input), Self.isValidBrewName(n) else {
                return .failure(.permanent("Invalid brew formula name"), metadata: metadata())
            }
            return await runEnv("brew", ["uninstall", n], metadata)
        case "brew_outdated":
            return await runEnv("brew", ["outdated"], metadata)
        case "brew_upgrade":
            var args = ["upgrade"]
            if let n = input.parameters["name"]?.stringValue, !n.isEmpty {
                guard Self.isValidBrewName(n) else {
                    return .failure(.permanent("Invalid brew formula name"), metadata: metadata())
                }
                args.append(n)
            }
            return await runEnv("brew", args, metadata)

        // npm
        case "npm_search":
            guard let q = safeQuery("query") else {
                return .failure(.permanent("Missing or invalid 'query'"), metadata: metadata())
            }
            return await runEnv("npm", ["search", "--json", q], metadata)
        case "npm_info":
            guard let n = req("name", input), Self.isValidNpmName(n) else {
                return .failure(.permanent("Invalid npm package name"), metadata: metadata())
            }
            return await runEnv("npm", ["view", n], metadata)
        case "npm_install":
            return await runNpmInstall(input, metadata: metadata)
        case "npm_uninstall":
            return await runNpmUninstall(input, metadata: metadata)
        case "npm_audit":
            var args = ["audit"]
            // BUG FIX: don't `try?`-swallow workspace resolution errors. An
            // invalid `install_dir` (path traversal, Credentials/, etc.)
            // must surface as a permanent failure — not silently widen the
            // audit scope to whatever default `npm audit` picks.
            if (input.parameters["install_dir"]?.stringValue ?? "").trimmedBiscuitsValue.isEmpty == false {
                do {
                    let d = try workspaceDirArg(input, key: "install_dir")
                    args.append(contentsOf: ["--prefix", d.path])
                } catch {
                    return .failure(.permanent("install_dir rejected: \(error.localizedDescription)"),
                                    metadata: metadata())
                }
            }
            return await runEnv("npm", args, metadata)

        // pip
        case "pip_search":
            guard let q = safeQuery("query") else {
                return .failure(.permanent("Missing or invalid 'query'"), metadata: metadata())
            }
            return await runPipSearch(query: q, metadata: metadata)
        case "pip_info":
            guard let n = req("name", input), Self.isValidPipName(n) else {
                return .failure(.permanent("Invalid pip package name"), metadata: metadata())
            }
            return await runEnv("pip3", ["show", n], metadata)
        case "pip_install":
            return await runPipInstall(input, metadata: metadata)
        case "pip_uninstall":
            guard let n = req("name", input), Self.isValidPipName(n) else {
                return .failure(.permanent("Invalid pip package name"), metadata: metadata())
            }
            return await runEnv("pip3", ["uninstall", "--yes", n], metadata)

        // cargo
        case "cargo_search":
            guard let q = safeQuery("query") else {
                return .failure(.permanent("Missing or invalid 'query'"), metadata: metadata())
            }
            return await runEnv("cargo", ["search", q], metadata)
        case "cargo_info":
            guard let n = req("name", input), Self.isValidCargoName(n) else {
                return .failure(.permanent("Invalid cargo crate name"), metadata: metadata())
            }
            return await runEnv("cargo", ["search", n, "--limit", "1"], metadata)
        case "cargo_add":
            return await runCargoAdd(input, metadata: metadata)
        case "cargo_remove":
            return await runCargoRemove(input, metadata: metadata)

        default:
            return .failure(.permanent("Unknown package tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Per-ecosystem helpers

    private func runNpmInstall(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = req("name", input), Self.isValidNpmName(n) else {
            return .failure(.permanent("Invalid npm package name"), metadata: metadata())
        }
        var pkgSpec = n
        if let v = input.parameters["version"]?.stringValue {
            // BUG FIX: reject (not silently drop) invalid version strings.
            guard Self.isValidVersion(v) else {
                return .failure(.permanent("Invalid version string: '\(v)'"), metadata: metadata())
            }
            if v != "latest" && v != "stable" {
                pkgSpec = "\(n)@\(v)"
            }
        }
        var args = ["install", pkgSpec]
        // BUG FIX: never `try?`-swallow workspace resolution errors. The
        // previous code silently fell through to npm's default install root
        // (~/.npm) on a rejected `install_dir`, escaping workspace
        // containment. We now route ALL installs through a workspace-scoped
        // --prefix; if the path is rejected, the operation fails permanently.
        do {
            let dir = try workspaceDirArg(input, key: "install_dir")
            args.append(contentsOf: ["--prefix", dir.path])
        } catch {
            return .failure(.permanent("install_dir rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return await runEnv("npm", args, metadata)
    }

    private func runNpmUninstall(_ input: AgentToolInput,
                                 metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = req("name", input), Self.isValidNpmName(n) else {
            return .failure(.permanent("Invalid npm package name"), metadata: metadata())
        }
        var args = ["uninstall", n]
        // BUG FIX: same workspace-containment rule as runNpmInstall above.
        do {
            let dir = try workspaceDirArg(input, key: "install_dir")
            args.append(contentsOf: ["--prefix", dir.path])
        } catch {
            return .failure(.permanent("install_dir rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return await runEnv("npm", args, metadata)
    }

    private func runPipInstall(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = req("name", input), Self.isValidPipName(n) else {
            return .failure(.permanent("Invalid pip package name"), metadata: metadata())
        }
        var spec = n
        if let v = input.parameters["version"]?.stringValue {
            guard Self.isValidVersion(v) else {
                return .failure(.permanent("Invalid version string: '\(v)'"), metadata: metadata())
            }
            if v != "latest" && v != "stable" {
                spec = "\(n)==\(v)"
            }
        }
        var args = ["install", spec]
        // BUG FIX: never `try?`-swallow workspace resolution errors. Falling
        // through to pip's default would install to the user-global
        // site-packages, escaping the SBPL profile's workspace scope.
        do {
            let dir = try workspaceDirArg(input, key: "install_dir")
            args.append(contentsOf: ["--target", dir.path])
        } catch {
            return .failure(.permanent("install_dir rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return await runEnv("pip3", args, metadata)
    }

    private func runPipSearch(query: String,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        let trimmed = query.trimmedBiscuitsValue
        guard !trimmed.isEmpty, trimmed.count <= 128,
              trimmed.unicodeScalars.allSatisfy({ $0.isASCII }) else {
            return .failure(.permanent("Invalid pip search query"), metadata: metadata())
        }
        // pip search is disabled on PyPI; hit the JSON API directly.
        let safe = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
        guard let url = URL(string: "https://pypi.org/search/?q=\(safe)") else {
            return .failure(.permanent("Could not build search URL"), metadata: metadata())
        }
        do {
            // SSRF: hardcoded host (pypi.org); LLM controls only the `q`
            // query. See audit table in SSRFGuardedFetcher.swift.
            let (data, _) = try await URLSession.shared.data(from: url)
            let text = String(data: data.prefix(200_000), encoding: .utf8) ?? ""
            // Return raw HTML snippet. Agents can extract with data_query_json/regex.
            return .success(.text(text), metadata: metadata())
        } catch {
            return .failure(.transient("PyPI search failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func runCargoAdd(_ input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = req("name", input), Self.isValidCargoName(n) else {
            return .failure(.permanent("Invalid cargo crate name"), metadata: metadata())
        }
        var args = ["add", n]
        if let v = input.parameters["version"]?.stringValue {
            guard Self.isValidVersion(v) else {
                return .failure(.permanent("Invalid version string: '\(v)'"), metadata: metadata())
            }
            if v != "latest" && v != "stable" {
                args.append(contentsOf: ["--vers", v])
            }
        }
        // BUG FIX: never `try?`-swallow workspace resolution errors. Without
        // an explicit --manifest-path, cargo walks UP to find the nearest
        // Cargo.toml — which could be outside the workspace entirely.
        do {
            let dir = try workspaceDirArg(input, key: "project_dir")
            args.append(contentsOf: ["--manifest-path", dir.appendingPathComponent("Cargo.toml").path])
        } catch {
            return .failure(.permanent("project_dir rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return await runEnv("cargo", args, metadata)
    }

    private func runCargoRemove(_ input: AgentToolInput,
                                metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = req("name", input), Self.isValidCargoName(n) else {
            return .failure(.permanent("Invalid cargo crate name"), metadata: metadata())
        }
        var args = ["remove", n]
        // BUG FIX: same containment guarantee as runCargoAdd above.
        do {
            let dir = try workspaceDirArg(input, key: "project_dir")
            args.append(contentsOf: ["--manifest-path", dir.appendingPathComponent("Cargo.toml").path])
        } catch {
            return .failure(.permanent("project_dir rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        return await runEnv("cargo", args, metadata)
    }

    // MARK: - Helpers

    private func req(_ key: String, _ input: AgentToolInput) -> String? {
        let v = (input.parameters[key]?.stringValue ?? "").trimmedBiscuitsValue
        return v.isEmpty ? nil : v
    }

    private func workspaceDirArg(_ input: AgentToolInput, key: String) throws -> URL {
        guard let ws = workspace else {
            throw FilesystemError.workspaceUnavailable
        }
        let s = (input.parameters[key]?.stringValue ?? "").trimmedBiscuitsValue
        if !s.isEmpty {
            return try ws.resolveSubpath(s, containment: .workspaceExcludingCreds)
        }
        // Default to workspace root. Allowed because the agent explicitly
        // invoked a workspace-scoped install tool.
        return ws.rootURL
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runEnv(_ tool: String,
                        _ arguments: [String],
                        _ metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        do {
            let result = try await runProcess(
                executable: "/usr/bin/env",
                arguments: [tool] + arguments
            )
            if result.exitCode == 0 {
                let text = result.stdout.isEmpty ? result.stderr : result.stdout
                return .success(.text(text), metadata: metadata())
            }
            return .failure(.transient("\(tool) failed (exit \(result.exitCode)): \(result.stderr.isEmpty ? result.stdout : result.stderr)"),
                            metadata: metadata())
        } catch {
            return .failure(.transient("\(tool) invocation failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    /// Routes through `ProcessRunner.runCapturing` — the canonical
    /// concurrent-drain implementation shared across every one-shot
    /// subprocess in the codebase. See `ProcessRunner.swift` for the
    /// rationale (a single tested implementation prevents the recurring
    /// pipe-buffer deadlock fixes #92 / #128 / #141 closed in three
    /// different modules).
    private func runProcess(executable: String, arguments: [String]) async throws -> ProcessResult {
        let result = try await ProcessRunner.runCapturing(
            executable: executable,
            arguments: arguments,
            timeout: Self.runTimeoutSeconds
        )
        return ProcessResult(
            exitCode: result.exitCode,
            stdout: result.stdoutString,
            stderr: result.stderrString
        )
    }

    // MARK: - Grammar validators

    /// brew formula: `^[a-z0-9_@-]+$` with an optional `@version` suffix.
    static func isValidBrewName(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard (1...100).contains(t.count) else { return false }
        // BUG FIX: reject names whose first char is '-' / '.' — without this
        // an input like "--force" or "-9" would be passed as argv and brew
        // would interpret it as a flag instead of a formula.
        if t.hasPrefix("-") || t.hasPrefix(".") { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyz0123456789_@.-")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// npm package: `^[a-z0-9@/_-]+$` (supports scoped packages).
    static func isValidNpmName(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard (1...214).contains(t.count) else { return false }
        // BUG FIX: reject leading '-' / '.' / '/' — see isValidBrewName.
        // Scoped packages like "@scope/name" still start with '@'.
        if t.hasPrefix("-") || t.hasPrefix(".") || t.hasPrefix("/") { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyz0123456789@/._-")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// pip: PEP 508 — alphanumerics plus `-`, `_`, `.`.
    static func isValidPipName(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard (1...100).contains(t.count) else { return false }
        // BUG FIX: reject leading '-' / '.' — pip would treat them as flags.
        if t.hasPrefix("-") || t.hasPrefix(".") { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// cargo crate: crates.io grammar is `[a-zA-Z0-9_-]+`, 1-64 chars.
    static func isValidCargoName(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard (1...64).contains(t.count) else { return false }
        // BUG FIX: reject leading '-' so "--force" or "-Zflag" can't slip
        // through as a crate name and be interpreted as a cargo flag.
        if t.hasPrefix("-") { return false }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Accept semver (`1.2.3`, `1.2.3-beta.1`, `1.2.3+build`), npm/pip/cargo
    /// version constraints (`^1.0.0`, `~0.2`, `>=1.5`, `*`), or literal
    /// `latest` / `stable`.
    static func isValidVersion(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        if t == "latest" || t == "stable" { return true }
        guard (1...64).contains(t.count) else { return false }
        // BUG FIX: reject leading '-' (otherwise "-foo" slips through as
        // a "version" that npm/pip/cargo would parse as a CLI flag).
        if t.hasPrefix("-") { return false }
        // BUG FIX: include `^`, `>`, `<`, `=`, `*` — the schema description
        // documents support for npm/pip/cargo-compatible version constraints
        // like `^1.0.0`, `>=1.5`, `*`. Without these chars, every constraint
        // string silently fails validation and the install proceeds with
        // `latest` instead of the pinned version.
        let allowed = CharacterSet(charactersIn:
            "0123456789.abcdefghijklmnopqrstuvwxyz-+~^>=<*!|, ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
