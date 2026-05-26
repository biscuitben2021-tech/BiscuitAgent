// AgentOSShellSession.swift — Long-lived interactive shell for the agent.
// Mirrors the VMShellSession surface (`execute(command:timeout:) ->
// ShellResult`) so VMTerminalApp and the existing terminal view keep
// working unchanged.
// Location: Sources/Biscuits/v2/
//
// Implementation note: we don't actually keep a long-running zsh process
// here (sandbox-exec + Process + persistent PTY is fragile on macOS).
// Instead we track working directory and exported env as Swift state and
// wrap each "session command" in a short-lived AgentOSShell.exec that
// cd's to the tracked dir and sources the tracked env first. This keeps
// the contract (pwd persists, PATH mutations persist) without a PTY.

import Foundation

@MainActor
final class AgentOSShellSession {
    struct ShellResult {
        let stdout: String
        let exitCode: Int
        let workingDirectory: String
        let duration: TimeInterval
    }

    private let shell: AgentOSShell
    private(set) var workingDirectory: URL

    /// Extra env vars exported by previous `export KEY=VAL` statements.
    /// Captured via a small shell wrapper that echoes the env after the
    /// user's command runs.
    private var exportedEnv: [String: String] = [:]

    init(shell: AgentOSShell) {
        self.shell = shell
        self.workingDirectory = AgentOSPaths.home
    }

    /// Change the tracked working directory. Validates the new path exists
    /// and lives under the AgentOS root before accepting it. Returns a
    /// shell result so callers get the same shape as `execute`.
    func changeDirectory(to path: String) async -> ShellResult {
        let start = Date()
        let expanded: URL
        if path.hasPrefix("/") {
            // Treat absolute agent-facing paths via AgentOSPaths mapping.
            if let hostURL = try? AgentOSPaths.hostURL(forAgentPath: path) {
                expanded = hostURL
            } else {
                expanded = workingDirectory.appendingPathComponent(path)
            }
        } else {
            expanded = workingDirectory.appendingPathComponent(path)
        }
        let resolved = expanded.resolvingSymlinksInPath().standardizedFileURL
        // BUG FIX: `hasPrefix(rootPath)` admits `<root>-other/foo` because
        // it's a raw string prefix check. Use canonical pathComponents.
        // Also resolve symlinks BEFORE the check so a planted symlink at
        // the cd target that escapes the root is refused.
        let rootComps = AgentOSPaths.root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let resolvedComps = resolved.pathComponents
        guard resolvedComps.starts(with: rootComps) else {
            return ShellResult(
                stdout: "cd: escape outside AgentOS root refused: \(path)",
                exitCode: 1,
                workingDirectory: workingDirectory.path,
                duration: Date().timeIntervalSince(start)
            )
        }
        // BUG FIX (case-fold): on case-insensitive APFS the cd target may
        // resolve to a path under `<root>/Credentials/` via a casefold. Mirror
        // the AgentOSFilesystem.containedURL deny so the shell can't `cd` into
        // the vault — `terminal_run` would otherwise let the agent read every
        // file via shell utilities (`cat`, `grep`) bypassing the workspace-tool
        // gate that all `files_*` calls route through.
        let tailComps = Array(resolvedComps.dropFirst(rootComps.count))
        if let firstTail = tailComps.first,
           firstTail.caseInsensitiveCompare("Credentials") == .orderedSame {
            return ShellResult(
                stdout: "cd: Credentials vault is not accessible to shell tools",
                exitCode: 1,
                workingDirectory: workingDirectory.path,
                duration: Date().timeIntervalSince(start)
            )
        }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir)
        guard exists, isDir.boolValue else {
            return ShellResult(
                stdout: "cd: no such directory: \(path)",
                exitCode: 1,
                workingDirectory: workingDirectory.path,
                duration: Date().timeIntervalSince(start)
            )
        }
        workingDirectory = resolved
        return ShellResult(
            stdout: "",
            exitCode: 0,
            workingDirectory: workingDirectory.path,
            duration: Date().timeIntervalSince(start)
        )
    }

    /// Set an environment variable that will be exported for every
    /// subsequent `execute` call in this session.
    func setEnvironment(key: String, value: String) {
        exportedEnv[key] = value
    }

    /// Remove an environment variable previously set via `setEnvironment`.
    func unsetEnvironment(key: String) {
        exportedEnv.removeValue(forKey: key)
    }

    func execute(command: String, timeout: TimeInterval = 30) async -> ShellResult {
        let start = Date()
        // Per-invocation sentinel suffix. Previously the markers were
        // literal strings (`<<<BISCUITS_PWD>>>` etc.) — a user command
        // that echoed one of those strings verbatim (e.g. `echo
        // "<<<BISCUITS_PWD>>>"`, or paste-back of prior output) would
        // truncate the parser's body capture at the fake marker and
        // confuse env/pwd parsing downstream. A UUID suffix per shell
        // invocation eliminates the collision window.
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let pwdMarker = "<<<BISCUITS_PWD_\(token)>>>"
        let envMarker = "<<<BISCUITS_ENV_\(token)>>>"
        let baselineMarker = "<<<BISCUITS_BASELINE_\(token)>>>"

        // Wrapper: cd to tracked dir, run the command, then dump pwd + env so
        // we can snapshot them on the Swift side. Separators make parsing
        // robust against arbitrary command output.
        let envExports = exportedEnv
            .map { "export \($0.key)=\(shellQuote($0.value))" }
            .joined(separator: "; ")
        // BUG FIX: Capture the baseline inherited-env key set BEFORE running the
        // user command so we can tell which variables were newly exported by
        // it. The old code blindly replaced `exportedEnv` with `env`'s entire
        // dump, which pulled every inherited variable (PATH, HOME, USER,
        // LC_ALL, npm/pip prefixes, hundreds of entries) into the session
        // vault and re-exported them on every subsequent call.
        let wrapper = """
        __biscuits_baseline_env=$(env | cut -d= -f1 | sort -u)
        cd \(shellQuote(workingDirectory.path)) >/dev/null 2>&1 || true
        \(envExports.isEmpty ? "" : envExports + "; ")
        \(command)
        __biscuits_ec=$?
        printf '\\n%s\\n%s\\n' '\(pwdMarker)' "$(pwd)"
        printf '%s\\n' '\(envMarker)'
        env
        printf '%s\\n%s\\n' '\(baselineMarker)' "$__biscuits_baseline_env"
        exit $__biscuits_ec
        """
        let raw = await shell.exec(wrapper, timeout: timeout)
        let parsed = Self.splitTail(raw.stdout, pwdMarker: pwdMarker, envMarker: envMarker, baselineMarker: baselineMarker)
        if let newPwd = parsed.pwd {
            // BUG FIX (path containment): use pathComponents starts-with
            // instead of string-prefix so `<root>-other/foo` can't slip past
            // the gate. Resolve symlinks first so a planted symlink can't
            // pin the working directory to a sibling outside the workspace.
            let pwdURL = URL(fileURLWithPath: newPwd)
                .resolvingSymlinksInPath()
                .standardizedFileURL
            let rootComps = AgentOSPaths.root
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .pathComponents
            if pwdURL.pathComponents.starts(with: rootComps) {
                // Refuse to track Credentials/ as working directory — defense
                // in depth on top of the cd-gate above; this covers a `pwd`
                // change made via shell idiom we didn't catch in changeDirectory.
                let tailComps = Array(pwdURL.pathComponents.dropFirst(rootComps.count))
                if let firstTail = tailComps.first,
                   firstTail.caseInsensitiveCompare("Credentials") == .orderedSame {
                    // Leave self.workingDirectory unchanged.
                } else {
                    self.workingDirectory = pwdURL
                }
            }
        }
        if let env = parsed.env {
            // Only persist vars that are NOT part of the inherited shell env
            // that was present BEFORE the wrapper re-exported our session
            // vault. That means everything left in `env - baseline` is either
            // (a) a var this session exported in a previous turn (re-exported
            // by the wrapper at line 113 above), or (b) a var the user's
            // current command freshly exported. Both belong in the vault.
            // Everything inherited (PATH, HOME, USER, LC_ALL, etc.) is
            // dropped — those come from `AgentOSShell.defaultEnvironment()`
            // on every invocation and must not be re-cached here.
            var preserved: [String: String] = [:]
            for (k, v) in env where !parsed.baseline.contains(k) && k != "_" && !k.hasPrefix("__biscuits_") {
                preserved[k] = v
            }
            self.exportedEnv = preserved
        }
        return ShellResult(
            stdout: parsed.body,
            exitCode: Int(raw.exitCode),
            workingDirectory: workingDirectory.path,
            duration: Date().timeIntervalSince(start)
        )
    }

    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func splitTail(
        _ raw: String,
        pwdMarker: String,
        envMarker: String,
        baselineMarker: String
    ) -> (body: String, pwd: String?, env: [String: String]?, baseline: Set<String>) {
        // Markers are per-invocation UUID-suffixed strings, so a user
        // command that echoes a prior marker can't collide with this
        // invocation's parse.
        let pwdMarkerNL = pwdMarker + "\n"
        let envMarkerNL = envMarker + "\n"
        let baselineMarkerNL = baselineMarker + "\n"
        guard let pwdRange = raw.range(of: pwdMarkerNL) else {
            return (raw, nil, nil, [])
        }
        let body = String(raw[..<pwdRange.lowerBound])
        let rest = String(raw[pwdRange.upperBound...])
        guard let envRange = rest.range(of: envMarkerNL) else {
            let pwd = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            return (body, pwd.isEmpty ? nil : pwd, nil, [])
        }
        let pwd = rest[..<envRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let envAndAfter = rest[envRange.upperBound...]
        let baseline: Set<String>
        let envDump: Substring
        if let baseRange = envAndAfter.range(of: baselineMarkerNL) {
            envDump = envAndAfter[..<baseRange.lowerBound]
            baseline = Set(
                envAndAfter[baseRange.upperBound...]
                    .split(separator: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            )
        } else {
            envDump = envAndAfter
            baseline = []
        }
        var env: [String: String] = [:]
        for line in envDump.split(separator: "\n") {
            if let eq = line.firstIndex(of: "=") {
                env[String(line[..<eq])] = String(line[line.index(after: eq)...])
            }
        }
        return (body, pwd.isEmpty ? nil : pwd, env, baseline)
    }
}
