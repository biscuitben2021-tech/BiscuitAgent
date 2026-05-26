// LinuxVMRuntime.swift — Phase 5 first-run UX runtime coordinator for the
// bundled agent environment (Alpine Linux VM).
// Location: Sources/Biscuits/LinuxVM/
//
// PURPOSE
// -------
// The Phase 5 first-run wizard (`Views/Setup/FirstRunSetupView.swift`) needs a
// single, stable entry point it can call on `.onAppear` to "begin preparing the
// agent environment". The wizard fires the call BEFORE the user has picked a
// workspace, so anything that requires `WorkspaceHandle` (= `LinuxVM` itself —
// constructed downstream by `WorkspaceBootstrap.build(...)` once a workspace
// is adopted) is out of reach at this point.
//
// What IS reachable pre-adoption and worth doing eagerly:
//
//   1. Pre-allocate the Phase 7 overlay disk under
//      `~/Library/Application Support/Biscuits/v2/LinuxVM-runtime/overlay.img`.
//      This is a 1 GiB *sparse* raw image — `dd if=/dev/zero seek=…` writes
//      no actual bytes, so the file occupies <100 KB on disk until the VM
//      starts writing to it. Doing this eagerly during the first-run wait
//      means the first `apk add` or first agent-side rootfs write doesn't
//      eat the 50–200ms `dd` cost mid-conversation. The allocation is
//      idempotent — second call is a cheap `fileExists` check — and uses
//      the canonical helper at `LinuxVMOverlayDisk.ensureOverlayDisk(at:)`.
//
//   2. Log the request so post-hoc os.log scraping of a confusing boot can
//      tell whether the wizard ever got to this point.
//
// What this file deliberately does NOT do:
//
//   * Copy the rootfs / kernel / initramfs out of the .app bundle. The
//     bundled images at `<.app>/Contents/Resources/LinuxVM/` already
//     occupy ~1.5 GiB; copying them to App Support during the first-run
//     wait would add 5–30s to the perceived setup time on a slow disk for
//     no benefit (see below). The runtime VM picks the images straight
//     from the bundle via `LinuxVM.init()`'s priority order, so a parallel
//     App-Support copy would be dead weight.
//
//   * Boot the VM. Boot is owned by `LinuxVM.bootInBackground(state:)`,
//     fired from `WorkspaceBootstrap.build(...)` AFTER workspace adoption.
//     The runtime here doesn't have a `LinuxVM` instance to drive.
//
//   * Manage `linuxVMBootState`. That's `VMState`'s job. The wizard reads
//     it directly via `LinuxVMSetupBanner(vmState:)`.
//
// WHY OUTCOME (a) NOT (b)
// -----------------------
// The brief offered two outcomes:
//   (a) Expansion is a no-op because `LinuxVMHost.start()` does it during
//       normal boot. Just observe / await boot start.
//   (b) Expansion is a separate step. Copy bundled images into a writable
//       location.
//
// We pick (a) for the rootfs/kernel/initramfs portion — `LinuxVM.init()`
// already prefers `<.app>/Contents/Resources/LinuxVM/` when complete, so a
// duplicate App-Support copy of the 1.5 GiB rootfs would never be read.
// But we mix in a *narrow* (b)-flavoured step for the genuinely-writable
// overlay disk via the existing `LinuxVMOverlayDisk` helper. That's real
// work (allocates 1 GiB sparse file), idempotent, fast, and aligns with
// Phase 7 polish (commit 54b2b8d, 2026-05-19) that's already on disk.
//
// CONCURRENCY
// -----------
// `LinuxVMRuntime` is `@MainActor` because:
//   1. It owns `@Published` UI state (`expansionState`) read by SwiftUI.
//   2. Its callers (the wizard's `.onAppear` and the failure sheet's
//      retry button) already run inside `MainActor.run { … }`.
// The actual `LinuxVMOverlayDisk.ensureOverlayDisk(...)` work is `async
// throws`, so `expandIfNeeded()` / `retry()` are synchronous trigger
// points that spawn a `Task` and return — the wizard never blocks on the
// disk allocation.
//
// the project guardrails DISCIPLINE
// --------------------
// * Sensitive file write — `LinuxVMOverlayDisk.ensureOverlayDisk(at:)`
//   already wraps the `dd` call in `umask(0o077)` + belt-and-suspenders
//   `setAttributes 0o600`. We don't need to re-implement that here.
// * Process spawning — `LinuxVMOverlayDisk` routes through
//   `ProcessRunner.runCapturing`. We never raw-`Process` from this file.
// * Logging — `BiscuitsLog.vm` only, matching `LinuxVMHost` /
//   `LinuxVMOverlayDisk` conventions.

import Foundation
import Combine

// MARK: - LinuxVMRuntime

/// Runtime coordinator for the bundled agent environment, invoked by the
/// first-run wizard before workspace adoption. Pre-allocates the Phase 7
/// overlay disk so the first agent-side rootfs write doesn't pay the
/// `dd`-allocation cost.
///
/// Singleton because the wizard's `.onAppear` and the failure sheet's
/// "Retry" button both need a stable, reachable entry point with no
/// `@EnvironmentObject` plumbing — the wizard is mounted at
/// `BiscuitsApp.body` BEFORE the standard environment-object chain
/// attaches (that chain only applies to `MainAppView` once a workspace is
/// adopted).
@MainActor
final class LinuxVMRuntime: ObservableObject {

    // MARK: - Singleton

    /// Shared instance. `static let` initializer is implicitly `@MainActor`
    /// because the enclosing type is `@MainActor`-isolated — Swift's
    /// concurrency model guarantees the first access happens on the main
    /// actor. Callers (the wizard and the failure sheet) are already
    /// `@MainActor`, so the access is direct.
    static let shared = LinuxVMRuntime()

    /// Private init keeps the singleton invariant. `LinuxVMRuntime()`
    /// outside this file is a compile error.
    private init() {}

    // MARK: - Published state

    /// Observable expansion lifecycle. Today this state is not yet wired
    /// into any view — `LinuxVMSetupBanner` reads boot progress from
    /// `VMState.linuxVMBootState`, not from this property — but the
    /// `@Published` surface is here so a future "preparing offline assets…"
    /// indicator can subscribe without an API change.
    ///
    /// Transitions:
    ///   * `.idle` → `.expanding` on the first `expandIfNeeded()` call.
    ///   * `.expanding` → `.ready` when the overlay disk allocation
    ///     completes successfully.
    ///   * `.expanding` → `.failed(_)` when the allocation throws.
    ///   * `retry()` flips `.failed(_)` back to `.expanding` then re-runs
    ///     the allocation.
    @Published private(set) var expansionState: ExpansionState = .idle

    /// Discrete states the bundled-environment expansion can be in.
    /// `Equatable` so SwiftUI can use `.onChange(of:)` against it.
    enum ExpansionState: Equatable {
        /// Initial state — `expandIfNeeded()` has not yet been called.
        case idle
        /// `ensureOverlayDisk(...)` is in flight. The wizard can render a
        /// soft "preparing offline assets…" hint while we're here.
        case expanding
        /// Overlay disk is allocated and on disk. Idempotent — re-calls
        /// to `expandIfNeeded()` from this state return immediately.
        case ready
        /// Allocation threw. The wrapped string is the
        /// `OverlayDiskError.errorDescription` payload (already
        /// user-friendly via `LocalizedError`); the failure sheet can
        /// surface it via the "Report issue" copy-to-clipboard action.
        case failed(String)
    }

    // MARK: - In-flight expansion task

    /// Handle to the active expansion Task. Stored so a re-entry to
    /// `expandIfNeeded()` while one is already running can short-circuit
    /// instead of spawning a parallel `dd`. `retry()` cancels this before
    /// re-firing the work.
    private var inflightTask: Task<Void, Never>?

    // MARK: - Public entry points

    /// Trigger the bundled-environment expansion if it hasn't run yet (or
    /// has already failed). Idempotent on `.ready` — repeated calls during
    /// `.ready` return immediately. On `.expanding` we attach to the
    /// existing in-flight Task rather than spawning a second one.
    ///
    /// **Synchronous-by-design.** The wizard's `.onAppear` calls this
    /// inside a `Task.detached { await MainActor.run { … } }` and treats
    /// the return as fire-and-forget. Making this `async` would require
    /// the wizard's call site to `await` it, which would either block the
    /// `.onAppear` (defeating the point of the detached spawn) or force
    /// us to add another inner `Task { }` (no improvement). The actual
    /// `async` work happens inside the spawned `Task` below.
    func expandIfNeeded() {
        switch expansionState {
        case .ready:
            // Already done — log at debug level so a noisy first-run wizard
            // doesn't spam .info every time the user re-opens it.
            BiscuitsLog.vm.debug("LinuxVMRuntime.expandIfNeeded: already ready, skipping")
            return
        case .expanding:
            // In-flight — let the existing Task finish.
            BiscuitsLog.vm.debug("LinuxVMRuntime.expandIfNeeded: expansion already in flight, skipping")
            return
        case .idle, .failed:
            // Fire the work. `.failed` re-triggers same as `.idle` so
            // `expandIfNeeded()` doubles as a "retry on transient error"
            // entry point without needing `retry()` explicitly.
            break
        }
        spawnExpansion()
    }

    /// Re-attempt expansion after a failure. Wired to the "Retry" button on
    /// `LinuxVMSetupErrorView`. Cancels any in-flight Task first so the
    /// re-attempt always starts from a clean state, then re-spawns the
    /// allocation work.
    ///
    /// **Synchronous-by-design** for the same reason as `expandIfNeeded()`.
    /// The failure sheet's onRetry closure dispatches into
    /// `Task.detached { await MainActor.run { LinuxVMRuntime.shared.retry() } }`
    /// — we never block the UI.
    func retry() {
        BiscuitsLog.vm.info("LinuxVMRuntime.retry: cancelling in-flight expansion and re-firing")
        inflightTask?.cancel()
        inflightTask = nil
        // Force the state machine back to `.idle` so `spawnExpansion`'s
        // pre-flight check doesn't skip on `.expanding` / `.ready` stale
        // state. Update via the published path so SwiftUI re-renders.
        expansionState = .idle
        spawnExpansion()
    }

    // MARK: - Internal expansion driver

    /// Spawn the async expansion Task. Updates `expansionState` as the
    /// work progresses. Caller must have already gated on the state
    /// machine — this method does not re-check `expansionState` before
    /// spawning (so `retry()` can force-restart from `.failed`).
    private func spawnExpansion() {
        expansionState = .expanding
        BiscuitsLog.vm.info("LinuxVMRuntime: starting overlay-disk pre-allocation")
        inflightTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Resolve the runtime directory + allocate the 1 GiB sparse
                // overlay disk. Both calls are idempotent and safe to repeat;
                // a re-run after a previous successful allocation is just a
                // `fileExists` check plus a `setAttributes` re-assert.
                let runtimeDir = LinuxVMOverlayDisk.runtimeDirectoryURL()
                let url = try await LinuxVMOverlayDisk.ensureOverlayDisk(at: runtimeDir)
                // Drop a successful-completion log with the URL so a future
                // maintainer reading os.log knows exactly where the file
                // landed.
                BiscuitsLog.vm.info(
                    "LinuxVMRuntime: overlay disk ready at \(url.path, privacy: .public)"
                )
                self.expansionState = .ready
            } catch is CancellationError {
                // `retry()` cancels the in-flight Task before re-firing —
                // the cancellation isn't a real failure. Leave the state
                // machine alone (the re-fire from `retry()` is already
                // setting it back to `.expanding`).
                BiscuitsLog.vm.info("LinuxVMRuntime: in-flight expansion cancelled")
            } catch {
                // Real failure. Capture the user-facing description (the
                // `OverlayDiskError` cases all implement `LocalizedError`,
                // so `localizedDescription` is the right surface).
                BiscuitsLog.vm.error(
                    "LinuxVMRuntime: overlay-disk allocation failed: \(error.localizedDescription, privacy: .public)"
                )
                self.expansionState = .failed(error.localizedDescription)
            }
            // Clear the inflight handle once the Task settles, so a
            // subsequent `expandIfNeeded()` can see we're no longer
            // expanding and act accordingly.
            self.inflightTask = nil
        }
    }
}
