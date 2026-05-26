// GitForgeAPITool.swift — GitHub / GitLab forge access (Tier 2 §2.9).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 9 MCP tools:
//   gh_issue_list, gh_issue_get, gh_issue_create, gh_issue_comment,
//   gh_issue_close, gh_pr_list, gh_pr_get, gh_pr_review, gh_pr_merge
//
// Implementation: prefer `gh` (GitHub CLI) or `glab` (GitLab CLI) when
// either is installed; these already handle auth via the user's login.
// If neither is available, return an actionable error that tells the user
// to install one — direct HTTPS API fallback would need token management
// outside the scope of this tier.
//
// Security:
//   - `repo` validated as `^[\w.-]+/[\w.-]+$`.
//   - `number` always int (never a free-form string).
//   - `body` / `title` length-capped per API limits.
//   - `gh_pr_merge` is .restricted in PermissionMatrix (set elsewhere).
//   - All CLI invocations via argv (`Process` with `arguments`), never
//     via `/bin/sh -c`.

import Foundation

@MainActor
final class GitForgeAPITool: AgentToolProvider {
    let appID = "agent_gitforge"
    let providedToolNames = [
        "gh_issue_list",
        "gh_issue_get",
        "gh_issue_create",
        "gh_issue_comment",
        "gh_issue_close",
        "gh_pr_list",
        "gh_pr_get",
        "gh_pr_review",
        "gh_pr_merge"
    ]
    let toolVersion = "1.0.0"

    static let maxTitleChars = 256
    static let maxBodyChars = 65_536
    static let runTimeoutSeconds: TimeInterval = 60

    init() {}

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        let repoProp = h.stringProp("Repository slug, e.g. 'owner/repo'. Matches ^[\\w.-]+/[\\w.-]+$.")
        let numberProp = h.intProp("Issue / PR number.")
        return [
            h.tool(name: "gh_issue_list",
                   description: "List issues on a forge repository. Uses `gh` or `glab` CLI.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "state": h.stringProp("Filter by state: 'open', 'closed', or 'all'. Default 'open'."),
                       "label": h.stringProp("Optional label filter.")
                   ], required: ["repo"]), format: format),
            h.tool(name: "gh_issue_get",
                   description: "Fetch a specific issue by number.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "number": numberProp
                   ], required: ["repo", "number"]), format: format),
            h.tool(name: "gh_issue_create",
                   description: "Create a new issue.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "title": h.stringProp("Issue title (max 256 chars)."),
                       "body": h.stringProp("Issue body markdown (max 64 KB)."),
                       "labels": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Optional label names."
                       ]
                   ], required: ["repo", "title", "body"]), format: format),
            h.tool(name: "gh_issue_comment",
                   description: "Add a comment to an issue.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "number": numberProp,
                       "body": h.stringProp("Comment markdown (max 64 KB).")
                   ], required: ["repo", "number", "body"]), format: format),
            h.tool(name: "gh_issue_close",
                   description: "Close an issue.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "number": numberProp
                   ], required: ["repo", "number"]), format: format),
            h.tool(name: "gh_pr_list",
                   description: "List pull requests on a forge repository.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "state": h.stringProp("'open' / 'closed' / 'merged' / 'all'. Default 'open'.")
                   ], required: ["repo"]), format: format),
            h.tool(name: "gh_pr_get",
                   description: "Fetch a specific PR / MR by number.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "number": numberProp
                   ], required: ["repo", "number"]), format: format),
            h.tool(name: "gh_pr_review",
                   description: "Submit a review on a PR / MR.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "number": numberProp,
                       "body": h.stringProp("Review body markdown."),
                       "event": h.stringProp("'APPROVE' / 'REQUEST_CHANGES' / 'COMMENT'.")
                   ], required: ["repo", "number", "body", "event"]), format: format),
            h.tool(name: "gh_pr_merge",
                   description: "Merge a PR / MR. IRREVERSIBLE. Use with care.",
                   schema: h.schema(properties: [
                       "repo": repoProp,
                       "number": numberProp,
                       "method": h.stringProp("'merge' / 'squash' / 'rebase'.")
                   ], required: ["repo", "number", "method"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["gh_issue_list", "gh_issue_get", "gh_pr_list", "gh_pr_get"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let repo = call.arguments["repo"]?.stringValue ?? "?"
        let num = Self.safeIntValue(call.arguments["number"]) ?? 0
        switch call.name {
        case "gh_issue_list": return "List issues on \(repo)"
        case "gh_issue_get": return "Issue \(repo)#\(num)"
        case "gh_issue_create": return "Create issue on \(repo)"
        case "gh_issue_comment": return "Comment on \(repo)#\(num)"
        case "gh_issue_close": return "Close \(repo)#\(num)"
        case "gh_pr_list": return "List PRs on \(repo)"
        case "gh_pr_get": return "PR \(repo)#\(num)"
        case "gh_pr_review": return "Review \(repo)#\(num)"
        case "gh_pr_merge": return "Merge \(repo)#\(num)"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        guard let repo = input.parameters["repo"]?.stringValue,
              Self.isValidRepo(repo) else {
            return .failure(.permanent("Missing or invalid 'repo' (expected 'owner/repo')."),
                            metadata: metadata())
        }

        // Pick the CLI that's available. We treat the presence of `gh` as
        // GitHub, `glab` as GitLab. For repo slugs we assume GitHub — users
        // on GitLab should have `glab` installed and configured, and the
        // slug format is the same.
        guard let cli = Self.detectCLI() else {
            return .failure(.permanent(
                "`gh` (GitHub CLI) was not found on PATH. Install it and authenticate with `gh auth login` first."
            ), metadata: metadata())
        }

        switch input.toolName {
        case "gh_issue_list":
            return await run(cli: cli, args: ["issue", "list", "-R", repo,
                "--state", sanitizeState(input.parameters["state"]?.stringValue),
                "--json", "number,title,state,author,labels,createdAt"]
                + maybeLabel(input), metadata: metadata)
        case "gh_issue_get":
            guard let n = Self.safeIntValue(input.parameters["number"]) else {
                return .failure(.permanent("Missing 'number'"), metadata: metadata())
            }
            return await run(cli: cli, args: ["issue", "view", String(n), "-R", repo,
                "--json", "number,title,body,state,labels,author,comments"],
                metadata: metadata)
        case "gh_issue_create":
            return await createIssue(cli: cli, repo: repo, input: input, metadata: metadata)
        case "gh_issue_comment":
            return await commentIssue(cli: cli, repo: repo, input: input, metadata: metadata)
        case "gh_issue_close":
            guard let n = Self.safeIntValue(input.parameters["number"]) else {
                return .failure(.permanent("Missing 'number'"), metadata: metadata())
            }
            return await run(cli: cli, args: ["issue", "close", String(n), "-R", repo],
                             metadata: metadata)
        case "gh_pr_list":
            return await run(cli: cli, args: ["pr", "list", "-R", repo,
                "--state", sanitizeState(input.parameters["state"]?.stringValue),
                "--json", "number,title,state,author,createdAt,headRefName,baseRefName"],
                             metadata: metadata)
        case "gh_pr_get":
            guard let n = Self.safeIntValue(input.parameters["number"]) else {
                return .failure(.permanent("Missing 'number'"), metadata: metadata())
            }
            return await run(cli: cli, args: ["pr", "view", String(n), "-R", repo,
                "--json", "number,title,body,state,author,headRefName,baseRefName,reviews"],
                             metadata: metadata)
        case "gh_pr_review":
            return await reviewPR(cli: cli, repo: repo, input: input, metadata: metadata)
        case "gh_pr_merge":
            return await mergePR(cli: cli, repo: repo, input: input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown gh tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Mutation helpers

    private func createIssue(cli: String, repo: String,
                             input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let title = input.parameters["title"]?.stringValue, !title.isEmpty else {
            return .failure(.permanent("Missing 'title'"), metadata: metadata())
        }
        guard let body = input.parameters["body"]?.stringValue else {
            return .failure(.permanent("Missing 'body'"), metadata: metadata())
        }
        if title.count > Self.maxTitleChars || body.count > Self.maxBodyChars {
            return .failure(.permanent("Title/body exceeds API limit."), metadata: metadata())
        }
        var args = ["issue", "create", "-R", repo, "--title", title, "--body", body]
        if let labelsArr = input.parameters["labels"]?.arrayValue {
            // BUG FIX: cap the label list so a runaway labels array (10K+)
            // can't blow up argv. GitHub itself caps labels per issue at
            // ~100; anything beyond that is almost certainly noise.
            let labels = labelsArr.prefix(100).compactMap { $0.stringValue }
                .filter { Self.isValidLabel($0) }
            if !labels.isEmpty {
                args.append("--label")
                args.append(labels.joined(separator: ","))
            }
        }
        return await run(cli: cli, args: args, metadata: metadata)
    }

    private func commentIssue(cli: String, repo: String,
                              input: AgentToolInput,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = Self.safeIntValue(input.parameters["number"]) else {
            return .failure(.permanent("Missing 'number'"), metadata: metadata())
        }
        guard let body = input.parameters["body"]?.stringValue, !body.isEmpty else {
            return .failure(.permanent("Missing 'body'"), metadata: metadata())
        }
        if body.count > Self.maxBodyChars {
            return .failure(.permanent("Body exceeds API limit."), metadata: metadata())
        }
        let args = ["issue", "comment", String(n), "-R", repo, "--body", body]
        return await run(cli: cli, args: args, metadata: metadata)
    }

    private func reviewPR(cli: String, repo: String,
                          input: AgentToolInput,
                          metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = Self.safeIntValue(input.parameters["number"]) else {
            return .failure(.permanent("Missing 'number'"), metadata: metadata())
        }
        guard let body = input.parameters["body"]?.stringValue, !body.isEmpty else {
            return .failure(.permanent("Missing 'body'"), metadata: metadata())
        }
        if body.count > Self.maxBodyChars {
            return .failure(.permanent("Body exceeds API limit."), metadata: metadata())
        }
        guard let event = input.parameters["event"]?.stringValue,
              ["APPROVE", "REQUEST_CHANGES", "COMMENT"].contains(event) else {
            return .failure(.permanent("Invalid 'event' (expected APPROVE / REQUEST_CHANGES / COMMENT)"),
                            metadata: metadata())
        }
        var args = ["pr", "review", String(n), "-R", repo, "--body", body]
        switch event {
        case "APPROVE":          args.append("--approve")
        case "REQUEST_CHANGES":  args.append("--request-changes")
        default:                 args.append("--comment")
        }
        return await run(cli: cli, args: args, metadata: metadata)
    }

    private func mergePR(cli: String, repo: String,
                         input: AgentToolInput,
                         metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let n = Self.safeIntValue(input.parameters["number"]) else {
            return .failure(.permanent("Missing 'number'"), metadata: metadata())
        }
        let method = (input.parameters["method"]?.stringValue ?? "merge").lowercased()
        guard ["merge", "squash", "rebase"].contains(method) else {
            return .failure(.permanent("Invalid 'method' (merge/squash/rebase)."),
                            metadata: metadata())
        }
        // BUG FIX: pass `--auto` / `--admin` is wrong — but we must avoid
        // `gh` prompting on a TTY-less subprocess. Without `--yes` (gh) or
        // explicit non-interactive confirmation, the process hangs for the
        // full timeout. The PermissionMatrix `.restricted` tier already
        // surfaced the decision to the user; at this layer we commit.
        var args = ["pr", "merge", String(n), "-R", repo]
        switch method {
        case "squash": args.append("--squash")
        case "rebase": args.append("--rebase")
        default:       args.append("--merge")
        }
        // --yes prevents gh from prompting on a TTY-less subprocess (which
        // would hang for the full timeout). Safe: the PermissionMatrix
        // `.restricted` tier already surfaced the decision to the user.
        args.append("--yes")
        return await run(cli: cli, args: args, metadata: metadata)
    }

    // MARK: - Helpers

    /// BUG FIX: `ToolValue.intValue` uses `Int(Double)` which traps on
    /// NaN, ±Inf, or values outside `[Int.min, Int.max]`. Guard with
    /// `isFinite` + range check before converting.
    private static func safeIntValue(_ value: ToolValue?) -> Int? {
        guard let dbl = value?.doubleValue, dbl.isFinite,
              dbl >= Double(Int.min), dbl <= Double(Int.max) else {
            return nil
        }
        return Int(dbl)
    }

    static func isValidRepo(_ s: String) -> Bool {
        let trimmed = s.trimmedBiscuitsValue
        guard (3...200).contains(trimmed.count) else { return false }
        // `^[\w.-]+/[\w.-]+$`
        let pattern = #"^[\w.-]+/[\w.-]+$"#
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }

    static func isValidLabel(_ s: String) -> Bool {
        let t = s.trimmedBiscuitsValue
        guard (1...64).contains(t.count) else { return false }
        return !t.contains(where: { $0.isNewline || $0 == "," })
    }

    private func sanitizeState(_ s: String?) -> String {
        let valid: Set<String> = ["open", "closed", "merged", "all"]
        if let s, valid.contains(s) { return s }
        return "open"
    }

    private func maybeLabel(_ input: AgentToolInput) -> [String] {
        if let label = input.parameters["label"]?.stringValue, Self.isValidLabel(label) {
            return ["--label", label]
        }
        return []
    }

    /// BUG FIX: only `gh` (GitHub CLI) is supported. `glab` was previously
    /// listed as a candidate but every subcommand emitted GitHub-CLI syntax
    /// (`pr` not `mr`, `--json` field selectors, `--yes` flag gating).
    /// `glab` would fail on every command. Removed to avoid silent breakage.
    private static func detectCLI() -> String? {
        if Self.hasExecutableOnPath("gh") { return "gh" }
        return nil
    }

    /// BUG FIX: synchronous `waitUntilExit()` blocked MainActor. Replaced
    /// with an in-process filesystem check — equivalent semantics with no
    /// subprocess overhead.
    private static func hasExecutableOnPath(_ name: String) -> Bool {
        let path = ProcessInfo.processInfo.environment["PATH"]
            ?? "/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin"
        for dir in path.split(separator: ":") {
            let candidate = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return true
            }
        }
        return false
    }

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func run(cli: String, args: [String],
                     metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        do {
            // BUG FIX: scrub host-override env vars AND auth-token vars that
            // could retarget the CLI at an attacker-controlled forge or
            // silently substitute a different identity. Both `gh` and `glab`
            // honour env-supplied tokens over their keychain-stored auth, so
            // any prior tool step that poisoned the shell environment would
            // hijack every subsequent forge action otherwise.
            //   - GH_HOST / GH_ENTERPRISE_TOKEN / GH_TOKEN / GITHUB_TOKEN —
            //     `gh` reads GITHUB_TOKEN then GH_TOKEN before keychain auth.
            //   - GLAB_HOST / GITLAB_TOKEN — `glab`'s recognised env vars.
            //   - GITLAB_HOST — not honoured by `glab` but kept on the list
            //     as belt-and-suspenders against future CLI changes.
            // Everything else inherits so the user's native `gh auth login`
            // remains usable.
            var env = ProcessInfo.processInfo.environment
            for key in ["GH_HOST", "GH_ENTERPRISE_TOKEN", "GH_TOKEN", "GITHUB_TOKEN",
                        "GH_CONFIG_DIR", "GH_REPO",
                        "GLAB_HOST", "GITLAB_TOKEN", "GITLAB_HOST", "GLAB_CONFIG_DIR",
                        "XDG_CONFIG_HOME"] {
                env.removeValue(forKey: key)
            }
            // Locate the CLI via PATH by invoking via /usr/bin/env so we
            // don't hard-code install locations. `env` itself is argv-safe.
            let result = try await runProcess(
                executable: "/usr/bin/env",
                arguments: [cli] + args,
                env: env
            )
            if result.exitCode == 0 {
                return .success(.text(result.stdout.isEmpty ? result.stderr : result.stdout),
                                metadata: metadata())
            }
            return .failure(.transient("\(cli) failed (exit \(result.exitCode)): \(result.stderr.isEmpty ? result.stdout : result.stderr)"),
                            metadata: metadata())
        } catch {
            return .failure(.transient("\(cli) invocation failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    /// Routes through `ProcessRunner.runCapturing` — the canonical
    /// concurrent-drain implementation shared across every one-shot
    /// subprocess in the codebase. See `ProcessRunner.swift` for context.
    private func runProcess(executable: String, arguments: [String],
                            env: [String: String]? = nil) async throws -> ProcessResult {
        let result = try await ProcessRunner.runCapturing(
            executable: executable,
            arguments: arguments,
            environment: env,
            timeout: Self.runTimeoutSeconds
        )
        return ProcessResult(
            exitCode: result.exitCode,
            stdout: result.stdoutString,
            stderr: result.stderrString
        )
    }
}
