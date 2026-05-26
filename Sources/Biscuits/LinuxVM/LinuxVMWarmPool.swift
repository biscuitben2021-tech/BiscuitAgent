// LinuxVMWarmPool.swift — Phase 7 polish (LINUX_VM_GAPS.md line 737).
//
// IDEA
// ----
// Cold-booting Alpine inside Virtualization.framework takes ~5–20 seconds
// (typical 8–12 s on Apple Silicon). Phase 7's "VM warm-pool" idea is:
// keep a pre-prepared SECOND VM image in standby so the moment the agent
// declares the current VM "tainted" (e.g. it has run many commands and
// accumulated state we'd rather reset), we can swap in the warm copy
// instantly. The user sees near-zero latency between conversations.
//
// "Tainted" detection is out of scope here — it's a policy decision the
// chat coordinator makes (heuristics: number of commands run, presence of
// `apk add` history, last reset time, manual `/reset` slash command).
//
// SCOPE OF THIS FILE
// ------------------
// PHASE 7 SCAFFOLDING ONLY. The full warm-swap protocol — stop running
// VM, swap disk attachments, hot-restart with the prepared rootfs, keep
// host-side serial pipes connected throughout, transfer mount handles for
// `/workspace`, etc. — is FUTURE WORK. Don't ship swap UI on top of this
// without finishing the next-step list at the bottom of this file.
//
// What this file DOES ship:
//
//   1. `LinuxVMWarmPool.shared` — an actor singleton that holds the
//      currently-prepared warm-replacement disk path (if any), plus the
//      preparation lock so the same warm image isn't prepared twice in
//      parallel.
//   2. `prepareWarmReplacement(template:)` — creates a fresh copy of the
//      template rootfs in a scratch location under Application Support,
//      using APFS `copyItem` (which uses clonefile under the hood, so the
//      ~890 MiB rootfs clones in <100ms via reflinking). The clone is
//      isolated from the live VM's overlay disk.
//   3. `currentWarmReplacementURL()` — read-only accessor for the chat
//      coordinator's "do we have a warm one?" check.
//   4. `discardWarmReplacement()` — delete the warm image (called after
//      a swap, or before a fresh prepare).
//
// What this file DOES NOT ship (next-step list):
//
//   A. The actual swap. Needs `LinuxVMHost` to expose:
//        - `swapRootfs(to: URL) async throws` — pause, detach virtio-blk,
//          rewire the device's storage attachment, resume.
//      `VZVirtualMachine` does NOT support live attachment reconfiguration;
//      the only safe path is `requestStop()` → `boot()` with the new disk
//      URL. That means the swap is really a "fast reboot off a pre-cloned
//      rootfs," which is fine for the UX goal but isn't strictly "zero
//      latency." Document this trade-off when wiring the UI.
//   B. State carryover across the swap. `/workspace` survives (it's a
//      virtio-fs share mounted onto the host's Workspace folder; we re-
//      mount it on the new VM's setupGuestEnvironment). The agent's
//      in-VM home (`/home/agent/`) and any non-`/workspace` paths do
//      NOT survive — design the policy so the swap is acceptable.
//   C. Warm-pool sizing. Today we cap at 1 prepared image at a time. If
//      we ever want N > 1, the singleton needs an `[URL]` queue and a
//      bounded preparation worker.
//   D. Periodic preparation. Today a warm image is only prepared when
//      `prepareWarmReplacement` is called explicitly. Future work: a
//      background task that prepares one shortly after boot, replenishes
//      after a swap, and aborts if memory pressure is high.
//   E. Integrity check. On preparation we trust APFS clonefile's atomicity.
//      A future hardening pass should `sha256` the source before clone and
//      assert the clone hashes match.
//
// CONCURRENCY
// -----------
// `LinuxVMWarmPool` is an `actor`. The actor isolation gives us:
//   - Serialization of `prepareWarmReplacement` calls so two concurrent
//     callers don't both clone into the same target path.
//   - Safe access to `preparedURL` without locks.
//   - No MainActor coupling — preparation runs off the UI thread so a
//     400 ms clonefile on a slow disk doesn't stutter the chat view.
//
// FILESYSTEM SAFETY
// -----------------
// - Warm-replacement files live in `Application Support/Biscuits/v2/
//   LinuxVM-warmpool/`. Cleaned on actor init (cold start = empty pool)
//   and after `discardWarmReplacement`.
// - 0600 perms on the cloned file (the rootfs can transitively contain
//   anything the agent has written; treat it as sensitive).
// - Concurrent-prepare protection via the actor's serial executor — two
//   `prepareWarmReplacement` calls run back-to-back, not in parallel.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Concurrency
//
// `LinuxVMWarmPool` is an `actor`. Mutable state:
//   - `preparedURL: URL?` — set when a warm replacement is ready, nil
//     otherwise. Actor isolation serializes reads and writes.
//
// No `@unchecked Sendable` needed — `actor` is `Sendable` by definition.
actor LinuxVMWarmPool {

    // MARK: - Singleton

    /// The single warm-pool instance for the running app. Conform to the
    /// `actor`-singleton pattern established by `ConversationSearchIndex`.
    static let shared = LinuxVMWarmPool()

    // MARK: - State

    /// URL of the prepared warm-replacement rootfs, or `nil` if no warm
    /// image is currently ready. Updated by `prepareWarmReplacement` and
    /// `discardWarmReplacement`.
    private var preparedURL: URL?

    /// Set once `init` has run its cold-start cleanup. Used to no-op a
    /// second cleanup attempt (defensive — the singleton's `init` only
    /// runs once anyway).
    private var initialized: Bool = false

    // MARK: - Init

    init() {
        // Cold-start cleanup: wipe any stale warm-pool files left over
        // from a previous run. On a clean shutdown `discardWarmReplacement`
        // already removed these, but a crashed run could leave a half-
        // cloned file behind.
        Task.detached(priority: .background) { [weak self] in
            await self?.cleanWarmPoolDirectoryOnInit()
        }
    }

    // MARK: - Constants

    /// Directory name inside Application Support for warm-pool artifacts.
    /// Sibling of `LinuxVM-runtime/` and `LinuxVM-snapshots/` so a delete
    /// of the runtime directory doesn't wipe accumulated warm images, and
    /// vice versa.
    static let warmPoolDirectoryName: String = "LinuxVM-warmpool"

    /// Filename for the current prepared warm-replacement rootfs.
    /// Single-image-at-a-time scaffolding; if the pool is ever expanded
    /// to N>1, this becomes a per-image identifier instead.
    static let warmReplacementFilename: String = "warm-rootfs.img"

    // MARK: - Public API

    /// Read-only accessor for the URL of the currently-prepared warm
    /// replacement. Returns `nil` if no warm image is ready.
    func currentWarmReplacementURL() -> URL? { preparedURL }

    /// Prepare (or re-prepare) a warm replacement by cloning the given
    /// template rootfs into the warm-pool directory.
    ///
    /// This is the Phase 7 scaffolding entry point. It does NOT install
    /// the warm rootfs into the live VM — see file-header next-step (A).
    /// It just makes the file ready so the eventual swap is a hot-reboot
    /// against a pre-cloned disk rather than a full re-extract.
    ///
    /// - Parameter template: Source rootfs URL. Caller typically passes
    ///     the bundled `<.app>/Contents/Resources/LinuxVM/rootfs.img` so
    ///     the warm image is a clean factory-reset of the agent's
    ///     environment.
    /// - Throws: `WarmPoolError.templateMissing` if the source isn't
    ///     present; `WarmPoolError.cloneFailed` on FS error.
    func prepareWarmReplacement(template: URL) async throws {
        let fm = FileManager.default

        guard fm.fileExists(atPath: template.path) else {
            throw WarmPoolError.templateMissing(path: template.path)
        }

        let warmDir = Self.warmPoolDirectoryURL()
        try? fm.createDirectory(at: warmDir, withIntermediateDirectories: true)

        let dest = warmDir.appendingPathComponent(
            Self.warmReplacementFilename,
            isDirectory: false
        )

        // Sensitive-file write discipline. The clone is born 0600.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }

        // Idempotent: if a prior warm image is in place, discard it first
        // so the clone has a clean slot. Race-free under actor isolation.
        if fm.fileExists(atPath: dest.path) {
            try? fm.removeItem(at: dest)
        }
        preparedURL = nil

        // `copyItem` on APFS uses `clonefile(2)` under the hood, which is
        // a reflinking COW copy — the on-disk usage is bytes-changed-
        // since-source rather than full size. For an immutable bundled
        // rootfs that's ~890 MiB, the clone completes in ~80ms even on a
        // slow disk because no data actually moves.
        do {
            try fm.copyItem(at: template, to: dest)
        } catch {
            throw WarmPoolError.cloneFailed(
                source: template.path,
                dest: dest.path,
                underlying: error.localizedDescription
            )
        }

        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: dest.path
        )

        preparedURL = dest
        BiscuitsLog.vm.info(
            "LinuxVMWarmPool: prepared warm replacement at \(dest.path, privacy: .public)"
        )
    }

    /// Discard the currently-prepared warm replacement (if any). Safe to
    /// call when no warm image is ready (no-op). Returns `true` if a file
    /// was deleted, `false` otherwise.
    @discardableResult
    func discardWarmReplacement() -> Bool {
        let fm = FileManager.default
        let dest = Self.warmPoolDirectoryURL()
            .appendingPathComponent(Self.warmReplacementFilename, isDirectory: false)
        let exists = fm.fileExists(atPath: dest.path)
        if exists {
            try? fm.removeItem(at: dest)
            BiscuitsLog.vm.info(
                "LinuxVMWarmPool: discarded warm replacement at \(dest.path, privacy: .public)"
            )
        }
        preparedURL = nil
        return exists
    }

    /// True when a prepared warm replacement is ready for a swap.
    func hasWarmReplacement() -> Bool {
        guard let url = preparedURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - Internals

    /// Cold-start cleanup. Wipes any leftover warm-pool files from a
    /// previous run so the actor's `preparedURL` invariant matches disk
    /// state. Called from `init` via a detached Task because actor init
    /// is sync but `cleanWarmPoolDirectoryOnInit` may need to call into
    /// the actor's serial executor.
    private func cleanWarmPoolDirectoryOnInit() {
        guard !initialized else { return }
        initialized = true
        let fm = FileManager.default
        let warmDir = Self.warmPoolDirectoryURL()
        guard fm.fileExists(atPath: warmDir.path) else { return }
        let names = (try? fm.contentsOfDirectory(atPath: warmDir.path)) ?? []
        for name in names {
            let url = warmDir.appendingPathComponent(name, isDirectory: false)
            try? fm.removeItem(at: url)
        }
        if !names.isEmpty {
            BiscuitsLog.vm.info(
                "LinuxVMWarmPool: cleaned \(names.count, privacy: .public) stale warm-pool file(s) on init"
            )
        }
    }

    /// Stable Application-Support path for warm-pool artifacts. Created
    /// on demand. Matches the resolution strategy used by
    /// `LinuxVMOverlayDisk.runtimeDirectoryURL()` and
    /// `LinuxVMSnapshot.snapshotDirectoryURL()` for the same workspace-
    /// switch-survival reason.
    static func warmPoolDirectoryURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent(warmPoolDirectoryName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - Errors

enum WarmPoolError: Error, LocalizedError {
    case templateMissing(path: String)
    case cloneFailed(source: String, dest: String, underlying: String)

    var errorDescription: String? {
        switch self {
        case let .templateMissing(path):
            return "Warm-pool template rootfs not found at \(path)."
        case let .cloneFailed(source, dest, underlying):
            return "Warm-pool clone failed (\(source) → \(dest)): \(underlying)"
        }
    }
}
