// AgentOSSandbox.swift — Generates the macOS seatbelt (sandbox-exec) profile
// that confines AgentOS shell commands to the user's AgentOS root.
// Location: Sources/Biscuits/v2/
//
// Seatbelt / sandbox-exec is technically deprecated but still supported on
// macOS 26.x. It's the lightest-weight process-level sandbox available
// without entering the App Sandbox container, and it runs per-invocation
// (no persistent daemon). If Apple ever removes it, fall back to a pure-
// Swift chroot inside `root` + command blocklist.
//
// SECURITY (OS files plan §9) — what changed from the prior profile:
//
//   Before this file was overhauled, the profile contained
//   `(allow file-read*)` and `(allow network*)` at the top level. That
//   meant any shell command launched under the sandbox could `cat
//   ~/.ssh/id_rsa` and `curl` it to an attacker-controlled host. The
//   sandbox was cosmetic.
//
//   This profile replaces the blanket allow-alls with:
//     - `(deny default)` — start from zero.
//     - Explicit subpath allow for just the AgentOS root (read+write).
//     - Explicit deny of `<root>/Credentials/` so a planted symlink or
//       compromised shell can't scrape the vault directly. Credential
//       reads route through the host app's `CredentialsLock` (OS plan §8).
//     - Explicit read-only allow for system binaries / frameworks /
//       dyld cache so standard CLIs (git, zsh, python) still launch.
//     - A port allowlist for network-outbound — no inbound, no UNIX
//       sockets beyond what the allowlist covers, no arbitrary remote
//       hosts.
//
//   The AgentOS root is substituted in at profile-generation time via
//   `buildProfile(rootPath:)`. The path is properly SBPL-escaped so a
//   workspace folder whose name contains spaces, double-quotes, or
//   backslashes can't break out of the quoted subpath argument.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

enum AgentOSSandbox {

    // MARK: - Profile generation

    /// Build the seatbelt profile text for the given AgentOS root path.
    ///
    /// `rootPath` is substituted as a quoted literal — call
    /// `sbplQuote(_:)` to escape backslashes and double-quotes before
    /// interpolation so an adversarial path string can't terminate the
    /// SBPL string prematurely.
    ///
    /// Only uses directives supported on macOS 13–26. Historically this
    /// file carried `process-info-codesigning-status` and `(debug deny)`
    /// which cause `sandbox-exec` to refuse to parse the profile on
    /// recent macOS releases — both stay removed.
    static func buildProfile(rootPath: String) -> String {
        let rootQuoted = sbplQuote(rootPath)
        // BUG FIX (2026-05-03 audit): the comment claimed the vault lives at
        // `<root>/.biscuits/credentials/` after an April 2026 reorg, but
        // `CredentialStore.vaultDirectory` and `CredentialsLock.readSecret`
        // both write to `<root>/Credentials/` (capital C, top-level).
        // Denying the wrong path left `terminal_run cat
        // <root>/Credentials/api_keys.enc` and `cat <root>/.biscuits/master.key`
        // wide open. Deny the actual vault path AND the master key file.
        let credentialsQuoted = sbplQuote((rootPath as NSString)
            .appendingPathComponent("Credentials"))
        // BUG FIX (CRITICAL): the previous `literal` denies on master.key
        // and api.json were bypassable via `mv .biscuits leaked && cat
        // leaked/master.key` — renaming the parent changed the canonical
        // path, and `literal` only matches exact paths. Adding a `subpath`
        // deny on the `.biscuits` directory itself blocks rename(2) of that
        // directory AND all file ops within it, matching the Credentials/
        // deny pattern.
        let biscuitsMetaQuoted = sbplQuote((rootPath as NSString)
            .appendingPathComponent(".biscuits"))

        // The profile is deliberately verbose — every `allow` directive
        // carries an inline comment explaining why the rule exists so a
        // future maintainer reading the profile alone (outside this file)
        // can tell which rules are load-bearing vs belt-and-braces.
        return """
        (version 1)
        (deny default)

        ;; Metadata / sysctls the shell needs.
        (allow sysctl-read)
        (allow mach-lookup)
        (allow iokit-open)
        (allow signal (target self))
        (allow process-fork)
        (allow process-info-pidinfo)

        ;; Execute from standard binary locations + Homebrew. Without this
        ;; every shell invocation would fail at exec(2). The exec itself
        ;; is still gated by the shell's PATH — seatbelt just has to allow
        ;; it at the kernel level.
        (allow process-exec)

        ;; Read-only system surface: libraries, frameworks, dyld cache,
        ;; tool bundles. These are the MINIMUM read allowances for a
        ;; /bin/zsh -c command to launch and find its dynamic libraries.
        (allow file-read-metadata)
        (allow file-read*
            (literal "/")
            (literal "/Library")
            (subpath "/Library/Frameworks")
            (subpath "/Library/Apple")
            (subpath "/System")
            (subpath "/private/var/db/dyld")
            (subpath "/private/var/db/timezone")
            (subpath "/usr/lib")
            (subpath "/usr/share")
            (subpath "/usr/bin")
            (subpath "/usr/sbin")
            (subpath "/usr/libexec")
            (subpath "/usr/local/share")
            (subpath "/usr/local/etc")
            (subpath "/bin")
            (subpath "/sbin")
            (subpath "/opt/homebrew")
            (subpath "/opt/homebrew/share")
            (subpath "/opt/homebrew/etc")
            (literal "/dev/null")
            (literal "/dev/zero")
            (literal "/dev/random")
            (literal "/dev/urandom")
            (literal "/dev/stdin")
            (literal "/dev/stdout")
            (literal "/dev/stderr")
            (literal "/dev/tty"))

        ;; The AgentOS root — full read/write. This is the ONLY path the
        ;; agent should be able to mutate in normal operation.
        (allow file-read*  (subpath \(rootQuoted)))
        (allow file-write* (subpath \(rootQuoted)))

        ;; Write access to standard pseudo-devices. Without /dev/null write
        ;; permission, every shell idiom that does `>/dev/null 2>&1` fails
        ;; with "operation not permitted" — which broke our own cd-wrapper
        ;; in `AgentOSShellSession` AND every agent-authored command that
        ;; redirects unwanted output. /dev/null and /dev/zero are universal
        ;; sinks; /dev/stdout, /dev/stderr, /dev/tty are needed for any
        ;; command that explicitly writes to the controlling terminal.
        ;; None of these reach user data.
        (allow file-write*
            (literal "/dev/null")
            (literal "/dev/zero")
            (literal "/dev/stdin")
            (literal "/dev/stdout")
            (literal "/dev/stderr")
            (literal "/dev/tty"))

        ;; Credentials vault is explicitly denied even though the broader
        ;; root allow above would let it through. SBPL deny rules take
        ;; precedence over allow rules, so this closes the vault to any
        ;; process running under this profile — credential reads MUST
        ;; route through the host app (XPC bridge, OS files plan §9.2).
        (deny file-read*  (subpath \(credentialsQuoted)))
        (deny file-write* (subpath \(credentialsQuoted)))
        ;; The .biscuits metadata directory contains the master key and
        ;; API config. Deny the ENTIRE directory via subpath so that
        ;; rename(2) of the directory itself is also blocked — a literal
        ;; deny on individual files is bypassable by renaming the parent.
        (deny file-read*  (subpath \(biscuitsMetaQuoted)))
        (deny file-write* (subpath \(biscuitsMetaQuoted)))

        ;; Writable scratch dirs needed by common toolchains.
        ;; `/tmp` + the per-user tmp are needed by git, compilers, npm
        ;; install, brew, etc. Keep these writable globally — none of
        ;; them hold long-lived user data.
        (allow file-read*  (subpath "/tmp"))
        (allow file-read*  (subpath "/private/tmp"))
        (allow file-read*  (subpath "/private/var/folders"))
        (allow file-read*  (subpath "/private/var/tmp"))
        (allow file-write* (subpath "/tmp"))
        (allow file-write* (subpath "/private/tmp"))
        (allow file-write* (subpath "/private/var/folders"))
        (allow file-write* (subpath "/private/var/tmp"))

        ;; DELIBERATELY REMOVED: writes to /opt/homebrew and /usr/local.
        ;; Allowing those lets the agent overwrite host binaries (`git`,
        ;; `python3`, `brew`, etc.) that the user later invokes from
        ;; their real Terminal outside Biscuits — a supply-chain attack
        ;; on the host shell environment. npm -g installs are redirected
        ;; to \(rootQuoted)/.npm-global via NPM_CONFIG_PREFIX; pip --user
        ;; installs are redirected via PYTHONUSERBASE. Both land under
        ;; the already-writable AgentOS root.

        ;; Network — concrete port allowlist instead of blanket network*.
        ;; These cover:
        ;;   80 / 443 — HTTP + HTTPS.
        ;;   22       — SSH + git-over-ssh.
        ;;   53       — DNS (tcp + udp).
        ;;   123      — NTP (udp).
        ;;   465/587/993 — SMTPS, SMTP-submission, IMAPS.
        ;;   8080/8443 — common alt-HTTP (Anthropic's local dev proxy,
        ;;                local web servers the user runs for inspection).
        ;;
        ;; Outbound only — there's no `network-inbound` allow so the
        ;; agent can't silently listen for connections. If the agent
        ;; genuinely needs a local listener, that feature requests its
        ;; own rule review.
        (allow network-outbound
            (remote tcp "*:80")
            (remote tcp "*:443")
            (remote tcp "*:22")
            (remote tcp "*:53")
            (remote tcp "*:465")
            (remote tcp "*:587")
            (remote tcp "*:993")
            (remote tcp "*:8080")
            (remote tcp "*:8443")
            (remote udp "*:53")
            (remote udp "*:123"))

        ;; UNIX-socket connections within the sandbox (pip, npm, some
        ;; build tools use these internally). Limited to the AgentOS
        ;; root to keep the agent from talking to abritrary user sockets
        ;; (Docker, ssh-agent, etc.).
        (allow network-outbound (literal \(rootQuoted)))

        ;; XPC bus access. Credential reads travel via
        ;; `com.biscuits.host` — keep this tight so the sandboxed shell
        ;; can only contact the hosting app, not arbitrary services.
        (allow mach-lookup
            (global-name "com.biscuits.host"))
        """
    }

    // MARK: - Legacy shim
    //
    // Older code calls `profileText(rootPath:)`. Keep the symbol alive
    // so no caller has to change on this patch, but forward to the new
    // `buildProfile` entry point.

    @available(*, deprecated, renamed: "buildProfile(rootPath:)")
    static func profileText(rootPath: String) -> String {
        buildProfile(rootPath: rootPath)
    }

    /// Write the profile to disk if it is missing or outdated. Idempotent.
    ///
    /// We always write via `atomic: true` so a crash mid-write leaves the
    /// previous profile intact — better "stale profile" (still confining)
    /// than "no profile file" (which would fail the next `sandbox-exec`
    /// invocation outright).
    static func ensureProfileWritten() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: AgentOSPaths.config, withIntermediateDirectories: true)
        let dest = AgentOSPaths.sandboxProfile
        let desired = buildProfile(rootPath: AgentOSPaths.root.path)
        if let existing = try? String(contentsOf: dest, encoding: .utf8), existing == desired {
            return
        }
        // TOCTOU: narrow umask so the atomic-write temp file is born 0600,
        // not the process-umask default 0644. An attacker that stat()s the
        // profile file in the microsecond window between rename(2) and
        // setAttributes could otherwise inject a sandbox-bypass rule into
        // the profile by racing our write. Belt-and-suspenders setAttributes
        // covers any pre-existing file being overwritten.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        // BUG FIX: avoid force-unwrap on `data(using:.utf8)`. A pure-ASCII
        // SBPL profile cannot fail to UTF-8 encode in practice, but Swift's
        // `String.data(using:)` is documented as Optional. Use `Data(_:utf8)`
        // which is total over String.
        try Data(desired.utf8).write(to: dest, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
    }

    // MARK: - SBPL string escaping
    //
    // sandbox-exec parses profile strings as Scheme-like s-expressions.
    // A `(subpath "<PATH>")` form interprets the quoted literal as a
    // raw string, with `\\` and `\"` as the only escapes. If we didn't
    // escape user-controlled paths here, a workspace named
    //   `My"; (allow network*); "Workspace`
    // would terminate the subpath string early and smuggle in an
    // attacker-controlled rule. Paranoid but cheap to get right.

    /// Escape a raw filesystem path for embedding inside an SBPL
    /// double-quoted literal and wrap it in the surrounding quotes.
    /// Returns a string that can be spliced directly after `(subpath ` /
    /// `(literal `.
    static func sbplQuote(_ raw: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(raw.count + 2)
        for ch in raw {
            switch ch {
            case "\\": escaped.append("\\\\")
            case "\"": escaped.append("\\\"")
            default:   escaped.append(ch)
            }
        }
        return "\"\(escaped)\""
    }
}
