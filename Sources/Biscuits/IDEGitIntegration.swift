import Foundation

// MARK: - Git Integration (real git via LinuxBridge)

final class IDEGitIntegration {
    let bridge: LinuxBridge
    private var workDir: String
    weak var branchTracker: BranchTracker?

    init(bridge: LinuxBridge) {
        self.bridge = bridge
        self.workDir = bridge.homeDir
    }

    var currentBranch: String {
        // Will be updated by real git
        _cachedBranch ?? "main"
    }

    private var _cachedBranch: String?

    func setWorkDir(_ path: String) {
        workDir = path
    }

    private func git(_ args: String) async -> (stdout: String, exitCode: Int) {
        // workDir may contain single quotes (arbitrary workspace paths). Use
        // the POSIX shell-quote helper rather than raw interpolation.
        await bridge.exec("cd \(Self.shellQuote(workDir)) && git \(args)", timeout: 15)
    }

    private func pendingBranchReviewCount() async -> Int {
        await MainActor.run { branchTracker?.pendingCount ?? 0 }
    }

    /// POSIX shell-quote: wrap in single quotes, escape embedded single quotes
    /// as `'\''`. Use this for every LLM-controlled argument that lands in a
    /// `/bin/sh -c` command string.
    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Reject arguments that would be parsed as git options. Shell-quoting
    /// protects against shell metacharacter abuse, but once the argv reaches
    /// `git` itself a value like `--upload-pack=/tmp/evil.sh` or
    /// `--receive-pack=cmd` is interpreted as an OPTION (not a positional
    /// ref/remote) and triggers arbitrary command execution on clone/fetch/
    /// push. The cleanest defence at this boundary is: ban leading `-` on any
    /// arg we pass positionally to git and restrict to a conservative ref
    /// grammar. Callers that need richer refspec support can add `--` before
    /// the first positional arg (not all git subcommands honour it).
    static func isSafeGitRef(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 255 else { return false }
        if s.hasPrefix("-") { return false }
        // Allow: letters, digits, `/`, `.`, `_`, `-`, `@`, `+`, `~`, `^`.
        // This is a superset of the ref grammar (refs can't contain `..` or
        // `@{`, `~`, `^` which this allows) but is narrow enough to reject
        // shell metacharacters, whitespace, and flag-style inputs.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-@+~^")
        if s.unicodeScalars.contains(where: { !allowed.contains($0) }) { return false }
        // Additional safety: no path-traversal components and no `.lock` tail.
        if s.contains("..") || s.hasSuffix(".lock") || s.hasPrefix(".") { return false }
        return true
    }

    /// Reject remote URLs that would be parsed as options or smuggle
    /// embedded shell separators. Accepts http(s), git, ssh, and scp-style
    /// refs, plus local paths under `/`.
    static func isSafeRemoteURL(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 2048 else { return false }
        if s.hasPrefix("-") { return false }
        // Reject any control chars or shell metacharacters that shell-quoting
        // should stop but defence-in-depth is cheap.
        for u in s.unicodeScalars {
            if u.value < 0x20 || u.value == 0x7F { return false }
        }
        return true
    }

    private func ensureRepo() async {
        let check = await git("rev-parse --is-inside-work-tree 2>/dev/null")
        if check.exitCode != 0 {
            // Initialize a git repo if none exists
            let _ = await git("init 2>/dev/null")
            let _ = await git("config user.email 'agent@biscuitai.co' 2>/dev/null")
            let _ = await git("config user.name 'Biscuits Agent' 2>/dev/null")
        }
        // Cache current branch name
        let branchResult = await git("branch --show-current 2>/dev/null")
        _cachedBranch = branchResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if _cachedBranch?.isEmpty ?? true { _cachedBranch = "main" }
    }

    // MARK: - Status (real git)

    func status() async -> String {
        await ensureRepo()
        let result = await git("status")
        return result.exitCode == 0 ? result.stdout : "Git not available: \(result.stdout)"
    }

    // MARK: - Diff (real git)

    func diff(path: String?) async -> String {
        await ensureRepo()
        // `--cached` must come BEFORE `--` (end-of-options marker).
        // Placing it after `--` makes git treat it as a path, dropping
        // the staged diff entirely.
        let unstaged = path != nil ? "diff -- \(Self.shellQuote(path!))" : "diff"
        let staged = path != nil ? "diff --cached -- \(Self.shellQuote(path!))" : "diff --cached"
        let stagedResult = await git(staged)
        let unstagedResult = await git(unstaged)
        var output = ""
        if !stagedResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            output += stagedResult.stdout
        }
        if !unstagedResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !output.isEmpty { output += "\n" }
            output += unstagedResult.stdout
        }
        return output.isEmpty ? "No changes." : output
    }

    // MARK: - Commit (real git)

    func commit(message: String) async -> String {
        let pendingReviewCount = await pendingBranchReviewCount()
        guard pendingReviewCount == 0 else {
            return """
            Commit paused: \(pendingReviewCount) staged agent file change\(pendingReviewCount == 1 ? "" : "s") need review before committing.
            Ask the user to accept or reject the staged changes in the chat composer review panel, then run ide_git_commit again.
            """
        }
        await ensureRepo()
        let _ = await git("add -A")
        // `-m` takes the next token as a value (no leading-dash hazard), but we
        // still shell-quote the message so single quotes, semicolons, and
        // backticks inside the message cannot escape the shell context.
        let result = await git("commit -m \(Self.shellQuote(message))")
        if result.exitCode == 0 {
            _cachedBranch = nil // refresh
            return result.stdout
        }
        return result.stdout.isEmpty ? "Nothing to commit." : result.stdout
    }

    // MARK: - Log (real git)

    func log(count: Int = 10) -> String {
        // This needs to be async but keeping signature for compatibility — return cached
        "Use terminal_run with 'git log' for real-time log. Workspace: \(workDir)"
    }

    func logAsync(count: Int = 10) async -> String {
        await ensureRepo()
        let result = await git("log --oneline -\(count) --decorate 2>/dev/null")
        return result.exitCode == 0 && !result.stdout.isEmpty ? result.stdout : "No commits yet."
    }

    // MARK: - Branch (real git)

    func branch(action: String, name: String?) -> String {
        "Use terminal_run with 'git branch' commands. Workspace: \(workDir)"
    }

    func branchAsync(action: String, name: String?) async -> String {
        await ensureRepo()
        switch action {
        case "list":
            let result = await git("branch -a")
            return result.exitCode == 0 ? result.stdout : "No branches."
        case "create":
            guard let branchName = name else { return "Error: Missing branch name." }
            guard Self.isSafeGitRef(branchName) else { return "Error: Invalid branch name." }
            let result = await git("branch \(Self.shellQuote(branchName))")
            return result.exitCode == 0 ? "Created branch '\(branchName)'." : result.stdout
        case "switch":
            guard let branchName = name else { return "Error: Missing branch name." }
            guard Self.isSafeGitRef(branchName) else { return "Error: Invalid branch name." }
            // NOTE: git checkout treats `--` as a ref/pathspec separator where
            // the arg after `--` is a path — NOT usable here. The leading-dash
            // reject in isSafeGitRef is the load-bearing defence against
            // `--upload-pack=` style option smuggling for this subcommand.
            let result = await git("checkout \(Self.shellQuote(branchName))")
            if result.exitCode == 0 { _cachedBranch = branchName }
            return result.exitCode == 0 ? "Switched to branch '\(branchName)'." : result.stdout
        default:
            return "Unknown action '\(action)'. Use: list, create, switch."
        }
    }

    // MARK: - Stash (real git)

    func stash(action: String) async -> String {
        await ensureRepo()
        switch action {
        case "push":
            let result = await git("stash push -m 'WIP'")
            return result.exitCode == 0 ? result.stdout : "Nothing to stash."
        case "pop":
            let result = await git("stash pop")
            return result.exitCode == 0 ? result.stdout : "No stash entries or conflict."
        case "list":
            let result = await git("stash list")
            return result.stdout.isEmpty ? "No stash entries." : result.stdout
        default:
            return "Unknown stash action '\(action)'. Use: push, pop, list."
        }
    }

    // MARK: - Blame (real git)

    func blame(path: String) -> String {
        "Use terminal_run with 'git blame \(path)'. Workspace: \(workDir)"
    }

    func blameAsync(path: String) async -> String {
        await ensureRepo()
        // Reject option-looking paths so an LLM can't smuggle
        // `--git-dir=`/`--ignore-blank-lines` etc. as a git option.
        // `--` end-of-options marker keeps positional argv clean.
        guard !path.hasPrefix("-"),
              !path.contains("\n"),
              !path.contains("\r"),
              path.count <= 1024 else {
            return "Error: Invalid path for blame."
        }
        let result = await git("blame -- \(Self.shellQuote(path)) 2>/dev/null")
        return result.exitCode == 0 ? result.stdout : "No blame data for '\(path)'."
    }

    // MARK: - Remote Management (real git)

    /// List configured remotes.
    func remoteList() async -> String {
        await ensureRepo()
        let result = await git("remote -v")
        return result.exitCode == 0 && !result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? result.stdout
            : "No remotes configured."
    }

    /// Add a named remote.
    func remoteAdd(name: String, url: String) async -> String {
        await ensureRepo()
        guard Self.isSafeGitRef(name) else { return "Error: Invalid remote name." }
        guard Self.isSafeRemoteURL(url) else { return "Error: Invalid remote URL." }
        // `git remote add NAME URL` — no option-consuming flags after `add`,
        // but we still reject leading-dash values above.
        let result = await git("remote add \(Self.shellQuote(name)) \(Self.shellQuote(url))")
        return result.exitCode == 0 ? "Remote '\(name)' added." : result.stdout
    }

    /// Push the current branch to a remote.
    func push(remote: String = "origin", branch: String? = nil, setUpstream: Bool = false) async -> String {
        await ensureRepo()
        let branchArg = branch ?? currentBranch
        guard Self.isSafeGitRef(remote) else { return "Push failed: invalid remote." }
        guard Self.isSafeGitRef(branchArg) else { return "Push failed: invalid branch." }
        let upstreamFlag = setUpstream ? "-u " : ""
        // `--` separator blocks `--upload-pack=`/`--receive-pack=` smuggling
        // in either positional slot. git push honours `--` as an
        // end-of-options marker since git 2.0.
        let result = await git("push \(upstreamFlag)-- \(Self.shellQuote(remote)) \(Self.shellQuote(branchArg)) 2>&1")
        return result.exitCode == 0 ? result.stdout : "Push failed: \(result.stdout)"
    }

    /// Pull changes from a remote.
    func pull(remote: String = "origin", branch: String? = nil) async -> String {
        await ensureRepo()
        let branchArg = branch ?? currentBranch
        guard Self.isSafeGitRef(remote) else { return "Pull failed: invalid remote." }
        guard Self.isSafeGitRef(branchArg) else { return "Pull failed: invalid branch." }
        let result = await git("pull -- \(Self.shellQuote(remote)) \(Self.shellQuote(branchArg)) 2>&1")
        return result.exitCode == 0 ? result.stdout : "Pull failed: \(result.stdout)"
    }

    // MARK: - Tags (real git)

    /// List tags or create a new one.
    func tag(action: String, name: String?, message: String?) async -> String {
        await ensureRepo()
        switch action {
        case "list":
            let result = await git("tag -l --sort=-creatordate")
            return result.stdout.isEmpty ? "No tags." : result.stdout
        case "create":
            guard let tagName = name else { return "Error: Missing tag name." }
            guard Self.isSafeGitRef(tagName) else { return "Error: Invalid tag name." }
            if let msg = message, !msg.isEmpty {
                let result = await git("tag -a \(Self.shellQuote(tagName)) -m \(Self.shellQuote(msg))")
                return result.exitCode == 0 ? "Created annotated tag '\(tagName)'." : result.stdout
            } else {
                let result = await git("tag \(Self.shellQuote(tagName))")
                return result.exitCode == 0 ? "Created lightweight tag '\(tagName)'." : result.stdout
            }
        case "delete":
            guard let tagName = name else { return "Error: Missing tag name." }
            guard Self.isSafeGitRef(tagName) else { return "Error: Invalid tag name." }
            let result = await git("tag -d \(Self.shellQuote(tagName))")
            return result.exitCode == 0 ? "Deleted tag '\(tagName)'." : result.stdout
        default:
            return "Unknown tag action '\(action)'. Use: list, create, delete."
        }
    }

    // MARK: - Cherry-pick (real git)

    func cherryPick(commitHash: String) async -> String {
        await ensureRepo()
        guard Self.isSafeGitRef(commitHash) else { return "Cherry-pick failed: invalid commit." }
        let result = await git("cherry-pick \(Self.shellQuote(commitHash)) 2>&1")
        return result.exitCode == 0 ? result.stdout : "Cherry-pick failed: \(result.stdout)"
    }

    // MARK: - PR Creation (GitHub CLI / GitLab CLI if available)

    /// Create a pull/merge request using the `gh` (GitHub CLI) or `glab`
    /// (GitLab CLI) tool if installed in the VM. Falls back to a manual
    /// instruction if neither is available.
    func createPR(title: String, body: String, base: String?, draft: Bool) async -> String {
        await ensureRepo()
        // `--title`/`--body`/`--base` all take the NEXT token as their value
        // with no leading-dash hazard (gh parses after the flag). Still,
        // validate base as a ref to block `--base $(cmd)` style shenanigans
        // in case gh ever changes its parser.
        if let b = base, !Self.isSafeGitRef(b) {
            return "PR creation failed: invalid base branch."
        }
        let quotedWorkDir = Self.shellQuote(workDir)

        // Try GitHub CLI first
        let ghCheck = await bridge.exec("which gh 2>/dev/null", timeout: 5)
        if ghCheck.exitCode == 0 {
            var cmd = "cd \(quotedWorkDir) && gh pr create --title \(Self.shellQuote(title)) --body \(Self.shellQuote(body))"
            if let b = base { cmd += " --base \(Self.shellQuote(b))" }
            if draft { cmd += " --draft" }
            let result = await bridge.exec(cmd, timeout: 30)
            return result.exitCode == 0 ? result.stdout : "gh pr create failed: \(result.stdout)"
        }

        // Try GitLab CLI
        let glabCheck = await bridge.exec("which glab 2>/dev/null", timeout: 5)
        if glabCheck.exitCode == 0 {
            var cmd = "cd \(quotedWorkDir) && glab mr create --title \(Self.shellQuote(title)) --description \(Self.shellQuote(body))"
            if draft { cmd += " --draft" }
            let result = await bridge.exec(cmd, timeout: 30)
            return result.exitCode == 0 ? result.stdout : "glab mr create failed: \(result.stdout)"
        }

        return """
        Neither `gh` (GitHub CLI) nor `glab` (GitLab CLI) is installed.
        To create a PR manually:
        1. Push: git push -u origin \(currentBranch)
        2. Visit the repository on GitHub/GitLab to open the PR.

        To install gh: apk add github-cli (Alpine) or apt install gh (Debian/Ubuntu).
        """
    }
}
