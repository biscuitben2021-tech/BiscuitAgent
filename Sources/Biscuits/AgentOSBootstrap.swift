// AgentOSBootstrap.swift — First-launch provisioning for the AgentOS root.
// Replaces LinuxBootManager. No kernel, no rootfs — just make the dirs,
// write the sandbox profile, seed a couple of env files.
// Location: Sources/Biscuits/v2/

import Foundation

enum AgentOSBootstrap {
    static func provision() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: AgentOSPaths.root, withIntermediateDirectories: true)
        for dir in AgentOSPaths.seedDirectories {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        // Pre-create the npm-global prefix + user-local python dir so PATH
        // entries AgentOSShell adds always resolve. Empty dirs are cheap
        // and shell commands won't warn about non-existent PATH entries.
        let npmPrefix = AgentOSPaths.root.appendingPathComponent(".npm-global", isDirectory: true)
        try fm.createDirectory(at: npmPrefix.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: npmPrefix.appendingPathComponent("lib"), withIntermediateDirectories: true)
        // npm cache + log locations (redirected away from ~/.npm via env).
        try fm.createDirectory(at: AgentOSPaths.root.appendingPathComponent(".npm-cache"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: AgentOSPaths.root.appendingPathComponent(".npm-logs"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: AgentOSPaths.root.appendingPathComponent(".pip-cache"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: AgentOSPaths.root.appendingPathComponent(".python/bin"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: AgentOSPaths.home.appendingPathComponent(".local/bin"),
                               withIntermediateDirectories: true)
        try fm.createDirectory(at: AgentOSPaths.home.appendingPathComponent("bin"),
                               withIntermediateDirectories: true)

        // Stale profile from previous versions will be overwritten if its
        // content differs. `ensureProfileWritten` is idempotent.
        try? fm.removeItem(at: AgentOSPaths.sandboxProfile)
        try AgentOSSandbox.ensureProfileWritten()

        // Legacy parity: Biscuits writes `.biscuits_env` inside the agent's
        // home on first boot. Keep that behaviour so existing consumers of
        // env sourcing keep working once the flag flips.
        let envFile = AgentOSPaths.home.appendingPathComponent(".biscuits_env")
        if !fm.fileExists(atPath: envFile.path) {
            let stub = "# Biscuits AgentOS environment — populated at runtime.\n"
            try? stub.data(using: .utf8)?.write(to: envFile)
        }
    }
}
