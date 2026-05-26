// LinuxVMOverlayDisk.swift — Phase 7 polish (LINUX_VM_GAPS.md line 737).
//
// PROBLEM
// -------
// The bundled `rootfs.img` lives inside `<.app>/Contents/Resources/LinuxVM/`,
// which is code-signed and read-only for any normal-rights process. Phase 4
// flipped the VZVirtioBlockDeviceConfiguration to `readOnly: false` so the
// in-app package installer (`apk add ...`) could write to the rootfs — but
// every successful write actually mutates the *bundled* image on disk. That
// works in dev but breaks two real-world scenarios:
//
//   1. The user installs a hardened/notarized build. The bundled rootfs is
//      inside a sealed app bundle that the kernel rejects writes against.
//   2. The user reinstalls / upgrades the app. The bundled rootfs is replaced
//      and every package the agent installed silently vanishes.
//
// The Phase 7 fix is the same trick every container runtime uses: layer a
// per-host copy-on-write (CoW) "overlay" disk on top of an immutable base.
// Writes land in the overlay; the bundled rootfs stays pristine. Resetting
// the agent's environment becomes "delete (or roll back) the overlay disk."
//
// SCOPE OF THIS FILE
// ------------------
// This file provides ONLY the host-side disk file. It:
//
//   - Resolves the runtime directory under Application Support.
//   - Creates a 1 GiB sparse raw disk at `LinuxVM-runtime/overlay.img` if
//     it doesn't already exist (idempotent — second call is a no-op).
//   - Reports the URL via `overlayDiskURL(at:)`.
//   - Forces the file's POSIX permissions to 0600 (the overlay can contain
//     in-VM secrets — agent shell history, captured stdout, partial Credentials
//     spill from a misconfigured tool — so we don't widen the access surface).
//
// MOUNT SEMANTICS
// ---------------
// This file only owns the host-side writable disk. The guest-side overlayfs
// setup is built into the custom Alpine initramfs by
// `Resources/LinuxVM-Dockerfile/initramfs-overlay-hook.sh`:
//
//   1. LinuxVMHost.bootBody() attaches the overlay disk as a SECOND
//      VZVirtioBlockDeviceConfiguration (so the guest sees /dev/vdb).
//      The bundled rootfs stays at /dev/vda and is `readOnly: true`.
//   2. The guest initramfs formats /dev/vdb as ext4 on first boot when
//      `blkid` sees no filesystem, mounts it at `/media/root-rw`, moves the
//      read-only `/sysroot` mount to `/media/root-ro`, and mounts overlayfs
//      back at `/sysroot` before Alpine's stock switch_root continues.
//      This runs only when the host injects `biscuits_overlay=1` on the
//      kernel cmdline, keeping the hook inert for non-overlay boots.
//
// CONCURRENCY
// -----------
// `LinuxVMOverlayDisk` is a stateless `enum` of static helpers. All file
// operations go through Foundation FileManager / Darwin `umask(2)` and
// ProcessRunner.runCapturing — none retain mutable state. No actor / no
// @MainActor coupling required. Callers may invoke from any thread; the
// `ensureOverlayDisk` call is `async throws` because the `dd` invocation
// must run off the calling thread (precondition in `ProcessRunner`).
//
// SENSITIVE FILE WRITE DISCIPLINE
// -------------------------------
// The overlay disk can host agent shell history / captured stdout / partial
// Credentials spill if a tool misbehaves. Treat it like a sensitive blob:
//   - `umask(0o077)` around the `dd` write so the file is born 0600.
//   - Belt-and-suspenders `setAttributes(.posixPermissions: 0o600)` after.
// Mirrors CredentialsLock.swift, CostGovernor, AutonomousStatePersistence, etc.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Concurrency
//
// `LinuxVMOverlayDisk` is a namespace of static functions. It holds no
// mutable state — every call resolves a URL, reads filesystem state, and
// either creates a file or exits. There are no stored properties to
// synchronize, so no `Sendable` / `@unchecked Sendable` / `@MainActor`
// annotation is required (an `enum` of static funcs is implicitly Sendable
// because it has no instance state).
enum LinuxVMOverlayDisk {

    // MARK: - Constants

    /// Capacity of the overlay disk. 1 GiB is the Phase 7 spec; it's enough
    /// for a few hundred `apk add` packages plus the agent's per-session
    /// scratch state. Sparse-allocated by `dd if=/dev/zero ...` so the file
    /// occupies far less than 1 GiB on disk until it's actually written to.
    static let overlayCapacityMiB: Int = 1024

    /// Filename inside the runtime directory. Plain raw image rather than
    /// qcow2 because Virtualization.framework's `VZDiskImageStorageDeviceAttachment`
    /// understands raw images natively; qcow2 would require a userland
    /// translator (e.g. qemu-nbd) we don't ship.
    static let overlayFilename: String = "overlay.img"

    /// Directory name for the per-host runtime artifacts (overlay disk,
    /// future snapshot/swap files). Lives under Application Support rather
    /// than the workspace `<parent>/Biscuits/` sibling because:
    ///   - The overlay disk is host-only state; it's not user content.
    ///   - It must survive workspace switches (the user's package installs
    ///     should not vanish when they pick a different workspace folder).
    ///   - It mirrors the precedent set by `LinuxVM.efiVariableStorePath()`,
    ///     which intentionally bypasses `BiscuitsStorage.directory(named:)`
    ///     for the same workspace-survival reason (see BUG-5 doc comment
    ///     in LinuxVMHost.swift).
    static let runtimeDirectoryName: String = "LinuxVM-runtime"

    // MARK: - Path resolution

    /// Stable Application-Support path for the per-host runtime directory.
    /// Created on demand. Returns the URL even if the parent had to be made.
    ///
    /// Resolves to `~/Library/Application Support/Biscuits/v2/LinuxVM-runtime/`.
    /// Bypasses `BiscuitsStorage.directory(named:)` deliberately — that helper
    /// redirects to `<parent>/Biscuits/v2/...` when a workspace is configured,
    /// which would orphan the overlay disk every time the user picks a new
    /// workspace folder.
    static func runtimeDirectoryURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent(runtimeDirectoryName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// URL of the overlay disk file. Does NOT verify existence — call
    /// `ensureOverlayDisk(at:)` first if you need a file that's known to exist.
    static func overlayDiskURL(at runtimeDir: URL) -> URL {
        runtimeDir.appendingPathComponent(overlayFilename, isDirectory: false)
    }

    // MARK: - Disk creation

    /// Create the overlay disk file if it doesn't already exist, then return
    /// its URL. Idempotent — a second call after a successful first call is
    /// a cheap `fileExists` check that returns the same URL.
    ///
    /// - Parameter runtimeDir: Directory the file should live in. Caller
    ///     typically passes `runtimeDirectoryURL()`; the parameter is broken
    ///     out so test code can point this at a temp directory.
    /// - Returns: URL of the (newly-created or pre-existing) overlay disk.
    /// - Throws: `OverlayDiskError.createFailed` if `dd` fails to allocate
    ///     the file, or `OverlayDiskError.directoryUnreachable` if the
    ///     runtime directory could not be created.
    ///
    /// FORMAT NOTE — the disk is raw zero-filled. The actual ext4 format
    /// step happens INSIDE the VM on first boot, via the initramfs hook
    /// described in the file-header comment. The host doesn't run `mkfs`
    /// here because:
    ///   1. We don't ship a Linux `mkfs.ext4` binary on the host.
    ///   2. The guest knows the right block size + journaling options.
    ///   3. macOS's mkext4 hdiutil path produces an image with an HFS+
    ///      wrapper, which the VM kernel can't parse.
    @discardableResult
    static func ensureOverlayDisk(at runtimeDir: URL) async throws -> URL {
        let fm = FileManager.default

        // Belt-and-suspenders: the caller usually passes `runtimeDirectoryURL()`
        // which has already created the directory, but a test caller passing
        // a fresh temp URL might skip that. Idempotent createDirectory.
        do {
            try fm.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        } catch {
            throw OverlayDiskError.directoryUnreachable(
                path: runtimeDir.path,
                underlying: error.localizedDescription
            )
        }

        let url = overlayDiskURL(at: runtimeDir)
        if fm.fileExists(atPath: url.path) {
            // Idempotent fast path. Re-assert the 0600 permission in case a
            // previous build wrote it under a more permissive umask (we've
            // shipped without the umask-narrowing for parts of the Phase
            // 7 cycle).
            try? fm.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: url.path
            )
            BiscuitsLog.vm.info(
                "LinuxVMOverlayDisk: overlay already present at \(url.path, privacy: .public)"
            )
            return url
        }

        // Sensitive-file write discipline (matches CredentialsLock,
        // CostGovernor, AutonomousStatePersistence). The `dd` subprocess
        // inherits the parent process's umask, so flipping it here BEFORE
        // the subprocess spawn makes the resulting file 0600 from birth.
        // The `defer { umask(oldMask) }` restores the process-wide umask
        // even if `ProcessRunner.runCapturing` throws — failing to restore
        // would leave every subsequent file the parent writes at 0600,
        // which would break a long laundry list of `0644`-expecting paths.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }

        // `dd if=/dev/zero of=<path> bs=1M count=<N>` is the canonical "make
        // a zero-filled raw image" incantation. macOS BSD `dd` accepts `1M`
        // as "1 mebibyte" (1024×1024 bytes). count=overlayCapacityMiB gives
        // exactly 1 GiB. The file is sparse on APFS — `du -h` of a fresh
        // overlay disk reports a few KB even though `ls -l` shows 1 GiB.
        let result = try await ProcessRunner.runCapturing(
            executable: "/bin/dd",
            arguments: [
                "if=/dev/zero",
                "of=\(url.path)",
                "bs=1M",
                "count=\(overlayCapacityMiB)"
            ],
            timeout: 60
        )
        guard result.exitCode == 0, !result.timedOut else {
            // Best-effort cleanup of a half-written file so a subsequent
            // retry sees a clean fileExists=false state.
            try? fm.removeItem(at: url)
            throw OverlayDiskError.createFailed(
                exitCode: Int(result.exitCode),
                stderr: result.stderrString.trimmingCharacters(in: .whitespacesAndNewlines),
                timedOut: result.timedOut
            )
        }

        // Belt-and-suspenders chmod 0600. The umask narrowing above already
        // covered this, but `dd` on macOS BSD has historically had edge
        // cases where the destination file is `open(2)`d before the umask
        // takes effect. Mirrors the explicit setAttributes call in
        // CostGovernor, AutonomousStatePersistence, AgentOSSandbox, etc.
        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path
        )

        BiscuitsLog.vm.info(
            "LinuxVMOverlayDisk: created \(overlayCapacityMiB, privacy: .public) MiB overlay disk at \(url.path, privacy: .public)"
        )
        return url
    }

    // MARK: - Reset / rollback

    /// Delete the overlay disk file so the next `ensureOverlayDisk` call
    /// creates a fresh, empty one. Used by:
    ///   - The "reset agent environment" UI affordance (Phase 7).
    ///   - The `LinuxVMSnapshot.restoreSnapshot` path BEFORE copying a
    ///     snapshot back over the canonical location (so a partial copy
    ///     doesn't get interpreted as a valid overlay disk).
    ///
    /// Must run while the VM is stopped — Virtualization.framework holds
    /// an open file descriptor on the overlay disk while the VM is running
    /// and deletion will fail (or worse, succeed and leave dangling FDs).
    /// Caller responsibility to verify; this function does not check.
    ///
    /// Returns `true` if a file was deleted, `false` if no overlay was
    /// present. Either is success — only an actual deletion failure
    /// (permission error, etc.) throws.
    @discardableResult
    static func deleteOverlayDisk(at runtimeDir: URL) throws -> Bool {
        let fm = FileManager.default
        let url = overlayDiskURL(at: runtimeDir)
        guard fm.fileExists(atPath: url.path) else { return false }
        try fm.removeItem(at: url)
        BiscuitsLog.vm.info(
            "LinuxVMOverlayDisk: deleted overlay disk at \(url.path, privacy: .public)"
        )
        return true
    }

    // MARK: - Status

    /// On-disk size (in bytes) of the overlay file as reported by `stat(2)`.
    /// Returns `nil` if the file doesn't exist. Note this is the LOGICAL
    /// size (always `overlayCapacityMiB` MiB once allocated, even though
    /// the file is sparse on APFS) — for the physical "how much disk is
    /// this actually using" number, prefer `du -h` or the `physicalSize`
    /// extended attribute lookup, neither of which is in scope here.
    static func overlayDiskSize(at runtimeDir: URL) -> Int64? {
        let fm = FileManager.default
        let url = overlayDiskURL(at: runtimeDir)
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    /// True when the overlay disk exists at the canonical path.
    static func overlayDiskExists(at runtimeDir: URL) -> Bool {
        FileManager.default.fileExists(atPath: overlayDiskURL(at: runtimeDir).path)
    }
}

// MARK: - Errors

/// Errors emitted by `LinuxVMOverlayDisk` itself — distinct from the file-
/// not-found / permission errors that bubble out of FileManager. Conforms
/// to `LocalizedError` so a chat-pill / failure-banner can surface the
/// underlying detail without unwrapping.
enum OverlayDiskError: Error, LocalizedError {
    /// The runtime directory couldn't be created or made writable. Carries
    /// the path and the underlying FileManager error description.
    case directoryUnreachable(path: String, underlying: String)
    /// `dd` exited non-zero or timed out while allocating the file.
    case createFailed(exitCode: Int, stderr: String, timedOut: Bool)

    var errorDescription: String? {
        switch self {
        case let .directoryUnreachable(path, underlying):
            return "Could not create LinuxVM runtime directory at \(path): \(underlying)"
        case let .createFailed(exitCode, stderr, timedOut):
            if timedOut {
                return "Overlay disk creation timed out after 60s (dd exit \(exitCode)). stderr: \(stderr)"
            }
            return "Overlay disk creation failed (dd exit \(exitCode)). stderr: \(stderr)"
        }
    }
}
