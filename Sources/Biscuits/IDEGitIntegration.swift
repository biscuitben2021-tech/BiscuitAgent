import Foundation

// MARK: - Git Integration (real git via LinuxBridge)

final class IDEGitIntegration {
    let bridge: LinuxBridge
    private var workDir: String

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
        await bridge.exec("cd '\(workDir)' && git \(args)", timeout: 15)
    }

    private func ensureRepo() async {
        let check = await git("rev-parse --is-inside-work-tree 2>/dev/null")
        if check.exitCode != 0 {
            // Initialize a git repo if none exists
            let _ = await git("init 2>/dev/null")
            let _ = await git("config user.email 'agent@biscuits.app' 2>/dev/null")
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
        let cmd = path != nil ? "diff -- '\(path!)'" : "diff"
        let staged = await git("\(cmd)")
        let unstaged = await git("\(cmd) --cached")
        var output = ""
        if !staged.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            output += staged.stdout
        }
        if !unstaged.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !output.isEmpty { output += "\n" }
            output += unstaged.stdout
        }
        return output.isEmpty ? "No changes." : output
    }

    // MARK: - Commit (real git)

    func commit(message: String) async -> String {
        await ensureRepo()
        let _ = await git("add -A")
        let escaped = message.replacingOccurrences(of: "'", with: "'\\''")
        let result = await git("commit -m '\(escaped)'")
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
            let result = await git("branch '\(branchName)'")
            return result.exitCode == 0 ? "Created branch '\(branchName)'." : result.stdout
        case "switch":
            guard let branchName = name else { return "Error: Missing branch name." }
            let result = await git("checkout '\(branchName)'")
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
        let result = await git("blame '\(path)' 2>/dev/null")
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
        let escapedName = name.replacingOccurrences(of: "'", with: "'\\''")
        let escapedURL = url.replacingOccurrences(of: "'", with: "'\\''")
        let result = await git("remote add '\(escapedName)' '\(escapedURL)'")
        return result.exitCode == 0 ? "Remote '\(name)' added." : result.stdout
    }

    /// Push the current branch to a remote.
    func push(remote: String = "origin", branch: String? = nil, setUpstream: Bool = false) async -> String {
        await ensureRepo()
        let branchArg = branch ?? currentBranch
        let upstreamFlag = setUpstream ? "-u " : ""
        let escapedRemote = remote.replacingOccurrences(of: "'", with: "'\\''")
        let escapedBranch = branchArg.replacingOccurrences(of: "'", with: "'\\''")
        let result = await git("push \(upstreamFlag)'\(escapedRemote)' '\(escapedBranch)' 2>&1")
        return result.exitCode == 0 ? result.stdout : "Push failed: \(result.stdout)"
    }

    /// Pull changes from a remote.
    func pull(remote: String = "origin", branch: String? = nil) async -> String {
        await ensureRepo()
        let branchArg = branch ?? currentBranch
        let escapedRemote = remote.replacingOccurrences(of: "'", with: "'\\''")
        let escapedBranch = branchArg.replacingOccurrences(of: "'", with: "'\\''")
        let result = await git("pull '\(escapedRemote)' '\(escapedBranch)' 2>&1")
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
            let escaped = tagName.replacingOccurrences(of: "'", with: "'\\''")
            if let msg = message, !msg.isEmpty {
                let escapedMsg = msg.replacingOccurrences(of: "'", with: "'\\''")
                let result = await git("tag -a '\(escaped)' -m '\(escapedMsg)'")
                return result.exitCode == 0 ? "Created annotated tag '\(tagName)'." : result.stdout
            } else {
                let result = await git("tag '\(escaped)'")
                return result.exitCode == 0 ? "Created lightweight tag '\(tagName)'." : result.stdout
            }
        case "delete":
            guard let tagName = name else { return "Error: Missing tag name." }
            let escaped = tagName.replacingOccurrences(of: "'", with: "'\\''")
            let result = await git("tag -d '\(escaped)'")
            return result.exitCode == 0 ? "Deleted tag '\(tagName)'." : result.stdout
        default:
            return "Unknown tag action '\(action)'. Use: list, create, delete."
        }
    }

    // MARK: - Cherry-pick (real git)

    func cherryPick(commitHash: String) async -> String {
        await ensureRepo()
        let escaped = commitHash.replacingOccurrences(of: "'", with: "'\\''")
        let result = await git("cherry-pick '\(escaped)' 2>&1")
        return result.exitCode == 0 ? result.stdout : "Cherry-pick failed: \(result.stdout)"
    }

    // MARK: - PR Creation (GitHub CLI / GitLab CLI if available)

    /// Create a pull/merge request using the `gh` (GitHub CLI) or `glab`
    /// (GitLab CLI) tool if installed in the VM. Falls back to a manual
    /// instruction if neither is available.
    func createPR(title: String, body: String, base: String?, draft: Bool) async -> String {
        await ensureRepo()
        // Try GitHub CLI first
        let ghCheck = await bridge.exec("which gh 2>/dev/null", timeout: 5)
        if ghCheck.exitCode == 0 {
            let escapedTitle = title.replacingOccurrences(of: "'", with: "'\\''")
            let escapedBody = body.replacingOccurrences(of: "'", with: "'\\''")
            var cmd = "cd '\(workDir)' && gh pr create --title '\(escapedTitle)' --body '\(escapedBody)'"
            if let b = base { cmd += " --base '\(b.replacingOccurrences(of: "'", with: "'\\''"))'" }
            if draft { cmd += " --draft" }
            let result = await bridge.exec(cmd, timeout: 30)
            return result.exitCode == 0 ? result.stdout : "gh pr create failed: \(result.stdout)"
        }

        // Try GitLab CLI
        let glabCheck = await bridge.exec("which glab 2>/dev/null", timeout: 5)
        if glabCheck.exitCode == 0 {
            let escapedTitle = title.replacingOccurrences(of: "'", with: "'\\''")
            let escapedBody = body.replacingOccurrences(of: "'", with: "'\\''")
            var cmd = "cd '\(workDir)' && glab mr create --title '\(escapedTitle)' --description '\(escapedBody)'"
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
