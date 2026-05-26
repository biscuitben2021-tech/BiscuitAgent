// LinuxVMSnapshot.swift — Phase 7 polish (LINUX_VM_GAPS.md line 737).
//
// PROBLEM
// -------
// One of Phase 7's deliverables is "let the user 'reset the agent's
// environment' with one click." A clean state restore is also useful for
// agent-side eval harnesses that want to revert package installs / config
// drift between runs.
//
// Apple's `Virtualization.framework` does NOT ship a full VM state-snapshot
// API on macOS 13–26. `VZVirtualMachine` has `pause()` / `resume()` /
// `requestStop()`, but no `saveState(to:)` / `restoreState(from:)`. The
// closest production-grade snapshotting is qemu's `savevm` / `loadvm`, which
// requires running qemu inside our app — out of scope.
//
// What we CAN do (and what covers ~90% of the "reset the agent's
// environment" use case): copy the overlay disk image to a timestamped
// snapshot file while the VM is stopped, and later copy it back. Since the
// bundled rootfs is immutable (Phase 7 overlay design) and all post-install
// state lives on the overlay disk, restoring the overlay restores everything
// the agent has accumulated since boot. CPU state / open file handles /
// running processes don't survive, but a fresh boot picks up the restored
// filesystem the same way it would after a power cycle.
//
// SCOPE OF THIS FILE
// ------------------
// Static helpers to:
//   1. List all snapshot files (name, date, sizeBytes).
//   2. Save the current overlay disk to a timestamped snapshot file.
//   3. Restore a named snapshot by copying it back over the overlay disk.
//
// All operations are file-level — no VZ API entanglement. The caller must
// ensure the VM is STOPPED before save/restore; Virtualization.framework
// holds an open FD on the overlay disk while running, and copy-while-open
// produces a torn snapshot (some sectors from one VM-side write barrier,
// some from the next).
//
// SNAPSHOT FILE FORMAT
// --------------------
// A snapshot is a byte-for-byte copy of the overlay raw disk image. Naming:
//
//   snapshot-<ISO8601-basic>-<label>.img
//
// where:
//   - `ISO8601-basic` = `20260519T142233Z` (UTC, no separators — filesystem-
//     safe across Mac/Linux/Windows).
//   - `<label>` is a caller-supplied human tag (slug-sanitized to
//     `[A-Za-z0-9_-]`); empty → `snapshot`.
//
// Examples:
//   snapshot-20260519T142233Z-pre-experiment.img
//   snapshot-20260519T150000Z-snapshot.img
//
// CONCURRENCY
// -----------
// Stateless `enum` of static helpers. No mutable state, no actor isolation.
// `saveSnapshot` and `restoreSnapshot` are `async throws` because the
// underlying file copy can take long enough on a 1 GiB image (~hundreds of
// ms on APFS, longer if the user is also doing heavy IO) that blocking the
// MainActor would stutter the UI.
//
// FILESYSTEM SAFETY DISCIPLINE
// ----------------------------
// - Snapshot writes go through `umask(0o077)` so files are born 0600.
// - `setAttributes(.posixPermissions: 0o600)` belt-and-suspenders after.
//   The overlay disk can contain agent shell history / partial captured
//   secrets / Credentials spill; the snapshot inherits that sensitivity.
// - Copies use `FileManager.copyItem(at:to:)` rather than `dd` because (a)
//   it preserves sparseness on APFS via clonefile(2), and (b) it's
//   atomic-from-the-caller's-POV (success is fully written, failure leaves
//   no partial file at the destination).
// - Restore is a two-step: copy snapshot to a `<dest>.restoring` temp,
//   then `rename(2)` over the canonical path. This is the standard atomic-
//   replace trick — a crash mid-restore leaves either the old overlay or
//   a `.restoring` orphan, never a half-written canonical file.
//
// FUTURE WORK
// -----------
// - Snapshot retention policy (auto-delete > N or > N MiB).
// - Snapshot metadata sidecar (`.json` with VM build, rootfs sha256,
//   creation reason) so the snapshot list view can show richer context.
// - Snapshot of EFI variable store + initramfs cmdline so a snapshot
//   restore can survive a rootfs-format change.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Concurrency
//
// `LinuxVMSnapshot` is a namespace of static funcs. No instance state, no
// mutable static state — every public entry point reads/writes the
// filesystem and returns. Implicit `Sendable` by virtue of being an `enum`
// without stored properties. Safe to call from any thread/actor.
enum LinuxVMSnapshot {

    // MARK: - Public types

    /// Lightweight summary of a snapshot file. Returned by `listSnapshots()`
    /// in newest-first order so a UI table can show it without further
    /// sorting.
    struct Entry: Equatable, Sendable {
        /// Filename including extension. Use this when calling
        /// `restoreSnapshot(name:to:)`.
        let name: String
        /// Creation date, parsed from the ISO8601-basic timestamp in the
        /// filename. Falls back to `attributesOfItem`'s `creationDate` if
        /// the filename can't be parsed (defensive — every snapshot we
        /// create has a parseable name, but a user-renamed file shouldn't
        /// break listing).
        let date: Date
        /// On-disk LOGICAL size in bytes. For a sparse overlay this is
        /// `LinuxVMOverlayDisk.overlayCapacityMiB * 1024 * 1024` even
        /// though the physical size on APFS may be a fraction of that.
        let sizeBytes: Int64
    }

    // MARK: - Constants

    /// Directory name inside Application Support for snapshot files.
    /// Sibling of `LinuxVM-runtime/` so deleting the runtime directory
    /// doesn't wipe accumulated snapshots, and vice versa.
    static let snapshotDirectoryName: String = "LinuxVM-snapshots"

    /// Filename prefix shared by every snapshot we create. Used to filter
    /// `listSnapshots()` output so a user-dropped file in the directory
    /// (or a leftover `.restoring` orphan from a crashed restore) doesn't
    /// appear in the UI.
    static let snapshotPrefix: String = "snapshot-"

    /// File extension we use for snapshots. Matches the overlay disk's
    /// `.img` so the snapshot is byte-compatible if a user wants to mount
    /// it directly with hdiutil for forensic recovery.
    static let snapshotExtension: String = "img"

    /// Temp-file suffix used during the atomic-replace dance in
    /// `restoreSnapshot`. The `listSnapshots()` filter rejects any name
    /// ending with this suffix so a crashed restore doesn't surface as a
    /// "ghost" snapshot.
    static let restoringSuffix: String = ".restoring"

    // MARK: - Path resolution

    /// Stable Application-Support path for snapshot files. Created on
    /// demand. Matches the resolution strategy used by
    /// `LinuxVMOverlayDisk.runtimeDirectoryURL()` — Application Support
    /// rather than `<parent>/Biscuits/v2/` because snapshots are host-
    /// only state that must survive workspace switches.
    static func snapshotDirectoryURL() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent(snapshotDirectoryName, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Save

    /// Save the current overlay disk to a timestamped snapshot file. Must
    /// be called while the VM is STOPPED — see file-header comment for why.
    ///
    /// - Parameters:
    ///   - vm: A `LinuxVM` instance. Accepted as `Any` so this file does
    ///     not need to import LinuxVMHost — Swift bridges every type into
    ///     `Any`, including optionals (`Any` can hold `nil`-as-Optional
    ///     wrapped value). Pass the live `LinuxVM` if you have one; pass
    ///     `Optional<LinuxVM>.none as Any` (or any sentinel) from
    ///     scaffolding contexts where no VM has been constructed yet.
    ///     Currently used only to surface a clearer error when the VM
    ///     looks like it's still running, via reflection on a `status`
    ///     property.
    ///   - url: Destination URL. Use `defaultSnapshotURL(label:)` to construct
    ///     a canonical filename, or pass a fully custom URL for tests.
    /// - Throws: `SnapshotError.overlayMissing` if no overlay disk exists,
    ///     `SnapshotError.vmStillRunning` if the VM-status check on `vm`
    ///     suggests it's not stopped, `SnapshotError.copyFailed` on FS error.
    static func saveSnapshot(vm: Any, to url: URL) async throws {
        let fm = FileManager.default
        let overlayURL = LinuxVMOverlayDisk.overlayDiskURL(at: LinuxVMOverlayDisk.runtimeDirectoryURL())

        guard fm.fileExists(atPath: overlayURL.path) else {
            throw SnapshotError.overlayMissing(path: overlayURL.path)
        }

        // Soft-check VM running status. We accept `Any` to keep this file
        // independent of `LinuxVM`'s concrete type so cross-file build
        // ordering doesn't matter — but if the caller does pass a real
        // `LinuxVM`, we use reflection to inspect its `status` enum. The
        // alternative would be to require a protocol; we don't add one
        // because there's exactly one consumer. Reflection over `Any`
        // unwraps the Mirror; `nil`-as-Optional<T> is a Mirror with
        // displayStyle `.optional` and no `status` child, so the check
        // is a no-op (= treated as not-running) in scaffolding cases.
        let mirror = Mirror(reflecting: vm)
        if let runningChild = mirror.children.first(where: { $0.label == "status" }),
           let statusString = "\(runningChild.value)".components(separatedBy: ".").last,
           statusString == "running" {
            throw SnapshotError.vmStillRunning
        }

        // Ensure the snapshot directory exists. `snapshotDirectoryURL` does
        // this but a caller passing a custom URL might be writing into a
        // sibling directory we haven't touched yet.
        let destDir = url.deletingLastPathComponent()
        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        // Sensitive-write umask discipline. The file is born 0600.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }

        // If a stale destination exists (collision on millisecond timestamps,
        // unlikely but possible in scripted tests) FileManager.copyItem will
        // throw NSFileWriteFileExistsError. Pre-clear so the call always
        // proceeds; the caller chose the timestamped name so they own the
        // "overwrite or not" question at the construction site.
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }

        do {
            try fm.copyItem(at: overlayURL, to: url)
        } catch {
            throw SnapshotError.copyFailed(
                source: overlayURL.path,
                dest: url.path,
                underlying: error.localizedDescription
            )
        }

        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path
        )

        BiscuitsLog.vm.info(
            "LinuxVMSnapshot: saved snapshot \(url.lastPathComponent, privacy: .public)"
        )
    }

    /// Convenience builder for a canonical snapshot URL with a UTC
    /// ISO8601-basic timestamp + sanitized label. See file-header for format.
    static func defaultSnapshotURL(label: String) -> URL {
        let dir = snapshotDirectoryURL()
        let timestamp = isoBasicTimestamp(Date())
        let sanitized = sanitizeLabel(label)
        let filename = "\(snapshotPrefix)\(timestamp)-\(sanitized).\(snapshotExtension)"
        return dir.appendingPathComponent(filename, isDirectory: false)
    }

    // MARK: - List

    /// Enumerate snapshot files under `snapshotDirectoryURL()`, newest-first.
    /// Files whose name doesn't match the `snapshot-<timestamp>-<label>.img`
    /// pattern are filtered out (so a user-dropped junk file or a
    /// `.restoring` orphan from a crashed restore doesn't appear in the UI).
    static func listSnapshots() -> [Entry] {
        let fm = FileManager.default
        let dir = snapshotDirectoryURL()
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else {
            return []
        }

        var entries: [Entry] = []
        for name in names {
            // Filter: must start with `snapshot-`, must end with `.img`,
            // must NOT end with `.restoring`.
            guard name.hasPrefix(snapshotPrefix),
                  name.hasSuffix(".\(snapshotExtension)"),
                  !name.hasSuffix(restoringSuffix) else {
                continue
            }
            let url = dir.appendingPathComponent(name, isDirectory: false)
            let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let creationDate = (attrs[.creationDate] as? Date)
                ?? (attrs[.modificationDate] as? Date)
                ?? Date(timeIntervalSince1970: 0)

            // Prefer the timestamp parsed from the filename — it's the
            // moment we MEANT to snapshot, while attrs reflect the actual
            // write time which may be off by tens of ms on a slow disk.
            let date = parseTimestampFromName(name) ?? creationDate

            entries.append(Entry(name: name, date: date, sizeBytes: size))
        }
        return entries.sorted { $0.date > $1.date }
    }

    // MARK: - Restore

    /// Restore a named snapshot by copying it back over the overlay disk.
    /// Must be called while the VM is STOPPED.
    ///
    /// - Parameters:
    ///   - name: Snapshot filename as reported by `listSnapshots()`.
    ///   - runtimeDir: Runtime directory containing the canonical overlay
    ///     disk. Caller typically passes `LinuxVMOverlayDisk.runtimeDirectoryURL()`.
    /// - Throws: `SnapshotError.snapshotMissing` if `name` is not present,
    ///     `SnapshotError.copyFailed` if the FS copy / rename fails.
    static func restoreSnapshot(name: String, to runtimeDir: URL) async throws {
        let fm = FileManager.default
        // BUG FIX 2026-05-21 (BH4): reject names that include path separators
        // or `..` so a caller can't traverse outside `snapshotDirectoryURL()`.
        // `appendingPathComponent(name)` does NOT validate — a name like
        // `../../../etc/passwd` resolves to a path outside the snapshot
        // directory, which would let restoreSnapshot overwrite the overlay
        // disk with arbitrary host file content. No production caller does
        // this today (the only source is `listSnapshots()`, which filters by
        // prefix/suffix), but defense-in-depth before the UI wiring lands.
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              name != ".",
              name != "..",
              !name.hasPrefix(".") else {
            throw SnapshotError.snapshotMissing(name: name)
        }
        let snapshotURL = snapshotDirectoryURL()
            .appendingPathComponent(name, isDirectory: false)
        guard fm.fileExists(atPath: snapshotURL.path) else {
            throw SnapshotError.snapshotMissing(name: name)
        }

        let overlayURL = LinuxVMOverlayDisk.overlayDiskURL(at: runtimeDir)
        let tempURL = overlayURL.appendingPathExtension(
            // ".img.restoring" — the `restoringSuffix` is the dot-prefixed
            // form so we strip the leading "." here.
            String(restoringSuffix.dropFirst())
        )

        // Sensitive-write discipline.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }

        // Stage 1: copy snapshot to a .restoring temp inside the runtime
        // directory. If the destination filesystem differs (it doesn't —
        // both URLs are under Application Support — but defensive), this
        // is the only step that could fail mid-write.
        if fm.fileExists(atPath: tempURL.path) {
            // Crashed prior restore — clean up before retrying.
            try fm.removeItem(at: tempURL)
        }
        do {
            try fm.copyItem(at: snapshotURL, to: tempURL)
        } catch {
            throw SnapshotError.copyFailed(
                source: snapshotURL.path,
                dest: tempURL.path,
                underlying: error.localizedDescription
            )
        }

        // Stage 2: atomic-replace the canonical overlay disk. `replaceItem`
        // does a `rename(2)`-or-equivalent under the hood; the canonical
        // overlay disk URL never has a torn-write window.
        do {
            if fm.fileExists(atPath: overlayURL.path) {
                _ = try fm.replaceItemAt(
                    overlayURL,
                    withItemAt: tempURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                // No existing overlay — just rename the temp into place.
                try fm.moveItem(at: tempURL, to: overlayURL)
            }
        } catch {
            // Best-effort: drop the temp if rename failed so a retry isn't
            // confused by leftover state.
            try? fm.removeItem(at: tempURL)
            throw SnapshotError.copyFailed(
                source: tempURL.path,
                dest: overlayURL.path,
                underlying: error.localizedDescription
            )
        }

        try? fm.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: overlayURL.path
        )

        BiscuitsLog.vm.info(
            "LinuxVMSnapshot: restored snapshot \(name, privacy: .public)"
        )
    }

    // MARK: - Delete

    /// Delete a snapshot file. Returns `true` if the file was removed,
    /// `false` if it didn't exist. Throws on permission / FS errors.
    @discardableResult
    static func deleteSnapshot(name: String) throws -> Bool {
        let fm = FileManager.default
        // BUG FIX 2026-05-21 (BH4): same traversal hardening as
        // `restoreSnapshot`. Without this, a name like `../../foo.img` would
        // delete arbitrary files reachable from `snapshotDirectoryURL()`.
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              name != ".",
              name != "..",
              !name.hasPrefix(".") else {
            return false
        }
        let url = snapshotDirectoryURL()
            .appendingPathComponent(name, isDirectory: false)
        guard fm.fileExists(atPath: url.path) else { return false }
        try fm.removeItem(at: url)
        BiscuitsLog.vm.info(
            "LinuxVMSnapshot: deleted snapshot \(name, privacy: .public)"
        )
        return true
    }

    // MARK: - Helpers (private)

    /// `YYYYMMDDTHHmmssZ` UTC — ISO 8601 basic format, no separators.
    /// Filename-safe across mac/linux/windows. Stable lexicographic sort
    /// matches chronological sort.
    private static func isoBasicTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    /// Parse the timestamp out of a canonical snapshot filename. Returns
    /// `nil` if the format doesn't match — caller falls back to filesystem
    /// metadata.
    static func parseTimestampFromName(_ name: String) -> Date? {
        // Expected: snapshot-YYYYMMDDTHHmmssZ-<label>.img
        guard name.hasPrefix(snapshotPrefix) else { return nil }
        let afterPrefix = name.dropFirst(snapshotPrefix.count)
        guard let firstDashAfterTs = afterPrefix.range(of: "-") else { return nil }
        let timestampStr = String(afterPrefix[afterPrefix.startIndex..<firstDashAfterTs.lowerBound])
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.date(from: timestampStr)
    }

    /// Reduce an arbitrary user-supplied label to `[A-Za-z0-9_-]` so the
    /// final filename is filesystem-safe and shell-safe. Trims to 32 chars.
    /// Empty input → `"snapshot"`.
    static func sanitizeLabel(_ raw: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        let scalars = raw.unicodeScalars.filter { allowed.contains($0) }
        let cleaned = String(String.UnicodeScalarView(scalars))
        let truncated = String(cleaned.prefix(32))
        return truncated.isEmpty ? "snapshot" : truncated
    }
}

// MARK: - Errors

enum SnapshotError: Error, LocalizedError {
    case overlayMissing(path: String)
    case snapshotMissing(name: String)
    case vmStillRunning
    case copyFailed(source: String, dest: String, underlying: String)

    var errorDescription: String? {
        switch self {
        case let .overlayMissing(path):
            return "No overlay disk to snapshot at \(path)."
        case let .snapshotMissing(name):
            return "Snapshot '\(name)' not found."
        case .vmStillRunning:
            return "Cannot snapshot or restore while the VM is running. Stop it first."
        case let .copyFailed(source, dest, underlying):
            return "Snapshot file copy failed (\(source) → \(dest)): \(underlying)"
        }
    }
}
