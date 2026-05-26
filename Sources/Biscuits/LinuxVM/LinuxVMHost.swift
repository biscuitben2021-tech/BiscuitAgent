// LinuxVMHost.swift — Real Linux VM host for Biscuits Linux.
// Lifted from v1 `Sources/Biscuits/OS.swift` lines 14-407 and adapted for the
// Biscuits target. Boots vanilla Alpine 3.21.7 arm64 inside Apple's
// Virtualization.framework using a netboot kernel + initramfs and the live-mode
// ISO as a read-only virtio-blk disk.
//
// Phase 1 deliverable per LINUX_VM_GAPS.md:
//   - The VM boots silently in the background the moment the app launches.
//   - The agent can `echo hello` over the serial console once boot completes.
//   - The UI never blocks on boot — `bootInBackground(state:)` only spawns a
//     Task and returns immediately, so the synchronous bootstrap that runs
//     during `AppCoordinator.init()` is never blocked by the VM.
//
// Phase 1 INTENTIONAL non-goals:
//   - No agent-specific tweaks to the rootfs (no custom prompt, no agent
//     user, no locale). The image is vanilla Alpine. Tweaks live in Phase 4.
//   - No new MCP tools (no `linux_exec`). The agent reaches the shell
//     internally via `LinuxVM.runCommand`; tool surface comes in Phase 3.
//   - No replacement of `LinuxBridge` (still aliased to `AgentOSBridge` in
//     `AgentOSCompatibility.swift`). That swap is Phase 3.

import Foundation
import SwiftUI
import Virtualization
import os.log
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 1. Linux VM State

enum LinuxVMStatus: String, Equatable {
    case stopped, preparing, booting, running, shuttingDown, error
    var display: String {
        switch self {
        case .stopped: return "Stopped"
        case .preparing: return "Preparing..."
        case .booting: return "Booting..."
        case .running: return "Running"
        case .shuttingDown: return "Shutting down..."
        case .error: return "Error"
        }
    }
}

// MARK: - 2. Linux VM Delegate

// MARK: - Concurrency
// `LinuxVMDelegate` is intentionally NOT @MainActor. VZ invokes protocol
// methods on the queue passed to `VZVirtualMachine.init` (default: main
// queue on Apple Silicon). v1 used the same nonisolated pattern; switching
// to @MainActor was tried as part of the post-Phase-1 review pass and
// suspected of contributing to a runtime wedge in `start()`, so we keep
// the v1-shaped pattern. The closures are `@Sendable` because they may be
// invoked from any queue VZ chooses; their bodies hop to MainActor via
// `Task { @MainActor in ... }` so they can touch the VM's published state.
final class LinuxVMDelegate: NSObject, VZVirtualMachineDelegate {
    var onStop: (@Sendable () -> Void)?
    var onError: (@Sendable (Error) -> Void)?

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        onStop?()
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        onError?(error)
    }
}

// MARK: - 3. Linux VM Core

/// Manages the Virtualization.framework VM on the main thread (required by Apple).
/// All serial I/O and command execution is coordinated here.
/// Uses a marker-based protocol to reliably detect command output boundaries.
@MainActor
final class LinuxVM: ObservableObject {
    // VM
    private var vm: VZVirtualMachine?
    private let delegate = LinuxVMDelegate()
    private var serialInput: FileHandle?
    private var serialOutput: FileHandle?
    private var readSource: DispatchSourceRead?

    // State — all @Published, safe on MainActor
    @Published var status: LinuxVMStatus = .stopped
    @Published var outputBuffer: [String] = []
    @Published var errorMessage: String?

    private let maxOutputLines = 2000
    let vmDirectory: URL

    // MARK: - Phase 2b virtio-fs share
    //
    // Host URL of the directory that will appear inside the VM at `/workspace`.
    // Set BEFORE `bootInBackground(state:)` via `setWorkspaceShareURL(_:)` by
    // `WorkspaceBootstrap.build(...)` once the workspace handle has resolved.
    // When nil, no share is configured and `setupGuestEnvironment()` skips the
    // mount step — this is the Phase 1 behaviour and the path the fallback
    // `LinuxVM()` instances (e.g. inside `VMPackageManagerApp`'s fallback
    // bridge) take.
    //
    // Per the locked two-sibling layout (LINUX_VM_GAPS.md "Workspace Layout —
    // Revision 2026-05-17"), this URL MUST be the user's `<parent>/Workspace/`
    // (= `WorkspaceHandle.agentRootURL`). The sibling `<parent>/Biscuits/`
    // folder — which holds Credentials/, master.key, api.json, chat-history/,
    // skills/, etc. — sits OUTSIDE this share root by construction, so the
    // physical-exclusion requirement in Decision C is automatic.
    //
    // The virtio-fs tag is the constant string `"workspace"`. The guest-side
    // mount command (`mount -t virtiofs workspace /workspace`) references this
    // tag verbatim; changing the constant requires updating both ends.
    static let workspaceShareTag = "workspace"
    private var workspaceShareURL: URL?

    /// Configure the host-side virtio-fs share that will appear inside the VM
    /// at `/workspace`. Must be called BEFORE `bootInBackground(state:)` —
    /// setting it after a VZ configuration has already been built is a no-op.
    /// Pass `nil` to disable the share (Phase 1 behaviour).
    func setWorkspaceShareURL(_ url: URL?) {
        self.workspaceShareURL = url
    }

    /// Read-only accessor for the configured share URL. Internal-visibility
    /// (default access level) so `BiscuitsTests` can assert the share was
    /// pointed at the agent root and not the parent. Production callers
    /// have no legitimate reason to read this value — they should rely on
    /// observing `linuxVMBootState` instead.
    var configuredWorkspaceShareURL: URL? { workspaceShareURL }

    // Boot Task handle — stored so a future caller (e.g. a "retry boot"
    // affordance) can cancel an in-flight or wedged boot.
    private var bootTask: Task<Void, Never>?

    // BUG FIX 2026-05-21 (BH4): Watchdog Task handle. Stored so `cancelBoot()`
    // can cancel the stale watchdog before a second `bootInBackground` spawns
    // a fresh one. Previously, the watchdog Task was `Task.detached(...)` with
    // no stored handle — when `resetAgentEnvironment` triggered a cold reboot
    // it left the prior watchdog alive. The stale watchdog could trip
    // `elapsed >= bootTimeoutSeconds` against its OLD `bootStartedAt` and
    // flip `linuxVMBootState = .failed` while the fresh boot was still in
    // flight, corrupting the new boot's state.
    private var watchdogTask: Task<Void, Never>?

    // BUG FIX (C4-4, deep bug hunt): monotonic boot generation counter.
    // Each bootInBackground call increments this before spawning the
    // watchdog. The watchdog captures the generation at spawn time and
    // re-checks it before mutating state — if it doesn't match, a newer
    // boot has started and the old watchdog must exit silently. This closes
    // the race where an old watchdog's second MainActor.run hop sees
    // .booting from a NEW boot and torpedoes it.
    private var bootGeneration: Int = 0

    // Command execution — serialized queue prevents concurrent collision
    private var commandContinuation: CheckedContinuation<(stdout: String, exitCode: Int), Never>?
    private var commandOutputAccumulator = ""
    private var isCapturing = false
    // BUG FIX (C4-5, deep bug hunt): monotonic command generation counter.
    // Each drainCommandQueue call increments this when starting a new
    // command. The timeout Task captures its generation and checks it
    // before resuming the continuation — if the generation has advanced,
    // the timeout is stale (command A completed normally and command B is
    // now in flight) and must NOT resume B's continuation.
    private var commandGeneration: Int = 0
    private var pendingCommands: [(command: String, timeout: Int, continuation: CheckedContinuation<(stdout: String, exitCode: Int), Never>)] = []
    private var isExecutingCommand = false

    init() {
        // Resolve VM image directory in priority order:
        //   1. `<.app>/Contents/Resources/LinuxVM/` — the shipping path,
        //      populated by build.sh from `Resources/LinuxVM/`.
        //   2. `<App Support>/Biscuits/v2/LinuxVM/` — dev fallback so a
        //      developer can iterate on rootfs without rebuilding the bundle.
        //
        // We require the COMPLETE set (vmlinuz-extracted.bin + initramfs-virt
        // + rootfs.img) to be present — partial sets fall through to the
        // next candidate.
        if let bundledVM = Bundle.main.resourceURL?.appendingPathComponent("LinuxVM"),
           Self.hasCompleteImageSet(at: bundledVM) {
            self.vmDirectory = bundledVM
            BiscuitsLog.vm.info("LinuxVM: using bundled VM images at \(bundledVM.path, privacy: .public)")
        } else {
            let appSupportDir = BiscuitsStorage.directory(named: "v2/LinuxVM")
            self.vmDirectory = appSupportDir
            BiscuitsLog.vm.info("LinuxVM: using Application Support VM images at \(appSupportDir.path, privacy: .public)")
        }

        // Delegate is nonisolated (see concurrency comment above the type).
        // Hop closures to MainActor since they touch @MainActor-isolated state.
        delegate.onStop = { [weak self] in
            Task { @MainActor in self?.status = .stopped }
        }
        delegate.onError = { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.status = .error
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Returns true when all three required boot files are present at `dir`.
    /// Used by `init` to choose between the bundled and the dev-fallback
    /// directories. The runtime boot path no longer reads the raw `vmlinuz`
    /// zboot kernel — only the gzip-stripped `vmlinuz-extracted.bin` — so
    /// the raw form is intentionally excluded from this guard.
    private static func hasCompleteImageSet(at dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent("vmlinuz-extracted.bin").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("initramfs-virt").path)
            && fm.fileExists(atPath: dir.appendingPathComponent("rootfs.img").path)
    }

    /// Stable, lifetime-of-install path for the EFI variable store
    /// (BUG-5 fix). Writes to `<App Support>/Biscuits/v2/LinuxVMState/efi-vars.fd`
    /// regardless of whether the workspace has been adopted. The parent
    /// directory is created on demand. This deliberately bypasses
    /// `BiscuitsStorage.directory(named:)` because that helper relocates
    /// based on `AgentOSPaths.isConfigured`, which would orphan the previous
    /// EFI vars file the first time a returning user adopts a workspace.
    ///
    /// Currently unused — Phase 1.5 (2026-05-15) swapped `VZEFIBootLoader`
    /// for `VZLinuxBootLoader` so the EFI variable store is no longer part
    /// of the boot path. Kept on the type so a future EFI-fallback config
    /// can re-use the stable path without re-introducing BUG-5's
    /// configuration-time-dependent dual-store hazard.
    static func efiVariableStorePath() -> URL {
        let fm = FileManager.default
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = appSupport
            .appendingPathComponent("Biscuits", isDirectory: true)
            .appendingPathComponent("v2", isDirectory: true)
            .appendingPathComponent("LinuxVMState", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("efi-vars.fd")
    }

    // MARK: - Background Boot

    /// Outcome of a `boot()` call so `bootInBackground` can avoid lying to
    /// the published boot state when nothing actually happened (BUG-2 / BUG-7).
    enum BootResult: Equatable, Sendable {
        /// `boot()` ran the full boot path and the VM is now `.running` with
        /// a working shell. Callers should resolve `linuxVMBootState = .ready`.
        case newlyBooted
        /// `boot()` returned immediately because a previous boot is in flight
        /// or the VM is already running. Callers must NOT touch the published
        /// state — the in-flight boot will set it (success or failure).
        case alreadyBootingOrRunning
        /// A previous boot attempt threw and `boot()` will not retry without
        /// a manual reset (the in-process state machine has no retry path
        /// today). Callers should surface a "previous boot failed" message.
        case alreadyFailed
    }

    /// Kick off VM boot in a detached task; never blocks the caller. This is
    /// the entry point used from `WorkspaceBootstrap.build()` so the
    /// synchronous app-init phase returns without waiting for kernel boot.
    /// The supplied `state` is updated as the boot progresses so the chat
    /// view can render a "Warming up agent environment…" pill while we wait.
    ///
    /// The spawned Task is stored as `self.bootTask` so a future "retry boot"
    /// affordance can cancel it via `cancelBoot()` (BUG-19).
    ///
    /// Boot is wrapped in a 90-second wall-clock timeout (BUG-3): Alpine on
    /// Apple Silicon boots in ~5–15s, so 90s is comfortably more than 6× p99
    /// plus EFI probe time. If the timer wins, the in-flight boot Task is
    /// cancelled and `teardownPartialBootState()` releases pipes / VZ refs
    /// before the published state flips to `.failed("VM boot timed out…")`.
    func bootInBackground(state: VMState) {
        // Watchdog: a detached Task that polls the boot state at fixed
        // intervals and surfaces a `.failed(...)` if either of two
        // conditions trips:
        //   - The 90s absolute wall-clock cap (Alpine on Apple Silicon boots
        //     in 5–15s, so 90s is comfortably more than 6× p99 + EFI probe
        //     time).
        //   - The 30s "serial console silent" cap (Phase 7 BH2#2). If VZ
        //     accepted the boot but `/dev/hvc0` has emitted zero bytes for
        //     30 consecutive seconds AND we're still in `.booting`, we're
        //     wedged — either the kernel hung very early (before printk had
        //     anything to say) or the virtio-console route is broken.
        //     Either way, waiting the full 90s to fail is bad UX.
        //
        // We use Task.detached (not a MainActor Task) so the sleep wakes on
        // a background thread even if MainActor is held synchronously by
        // the VZ start() call — this is why the watchdog log fires even
        // when start() itself is wedged. Empirically verified: VZ on
        // macOS 26.2 with the Alpine 3.21.7 EFI ISO can leave start() hung
        // for >120s in some sandbox/runtime conditions; without this
        // watchdog the user would see "Warming up…" forever.
        let bootTimeoutSeconds: TimeInterval = 90
        let silenceTimeoutSeconds: TimeInterval = 30
        let pollIntervalSeconds: UInt64 = 2  // wake every 2s; gives sub-second resolution loss vs cap
        // Reset the heartbeat to the watchdog-start instant so a freshly-
        // created LinuxVM (whose readability handler hasn't yet produced
        // bytes) doesn't immediately trip the 30s silence rule.
        self.lastSerialActivity = Date()
        let bootStartedAt = Date()
        // BUG FIX 2026-05-21 (BH4): cancel the prior watchdog (if any) before
        // spawning a fresh one. Without this, two watchdogs race for the same
        // `state.linuxVMBootState` and the older one (with a stale
        // `bootStartedAt`) can immediately trip its 90s absolute cap against
        // a fresh boot, flipping state to `.failed` mid-boot.
        self.watchdogTask?.cancel()
        // BUG FIX (C4-4, deep bug hunt): increment the generation counter so
        // the watchdog can verify it's still the active generation before
        // mutating state. Cancellation alone is insufficient — the old
        // watchdog may already be past its Task.isCancelled check.
        self.bootGeneration += 1
        let myGeneration = self.bootGeneration
        self.watchdogTask = Task.detached(priority: .utility) { [weak self, weak state] in
            while true {
                try? await Task.sleep(nanoseconds: pollIntervalSeconds * 1_000_000_000)
                // BUG FIX 2026-05-21 (BH4): honour cancellation. `cancelBoot()`
                // cancels this Task; once cancelled, exit the loop so a stale
                // watchdog can't flip published state during a fresh boot.
                if Task.isCancelled { return }
                guard let self else { return }
                // Snapshot the published state + heartbeat under MainActor
                // so we make one consistent decision per wake-up.
                let snapshot = await MainActor.run { () -> (isBooting: Bool, silentFor: TimeInterval)? in
                    guard case .booting = state?.linuxVMBootState ?? .idle else { return nil }
                    let silentFor = Date().timeIntervalSince(self.lastSerialActivity)
                    return (isBooting: true, silentFor: silentFor)
                }
                guard let snap = snapshot, snap.isBooting else { return } // boot resolved
                let elapsed = Date().timeIntervalSince(bootStartedAt)
                let absoluteHit = elapsed >= bootTimeoutSeconds
                let silenceHit = snap.silentFor >= silenceTimeoutSeconds
                guard absoluteHit || silenceHit else { continue }

                let failureReason: String
                if silenceHit && !absoluteHit {
                    failureReason = "serial console silent for \(Int(snap.silentFor))s"
                    BiscuitsLog.vm.error(
                        "LinuxVM watchdog: serial console silent for \(Int(snap.silentFor), privacy: .public)s; attempting state cleanup"
                    )
                } else {
                    failureReason = "VM boot timed out after \(Int(bootTimeoutSeconds))s"
                    BiscuitsLog.vm.error(
                        "LinuxVM watchdog: boot did not resolve within \(Int(bootTimeoutSeconds), privacy: .public)s; attempting state cleanup"
                    )
                }
                await MainActor.run {
                    // Re-verify under MainActor isolation: status may have
                    // flipped between the snapshot read above and this hop.
                    guard case .booting = state?.linuxVMBootState ?? .idle else { return }
                    // BUG FIX (C4-4, deep bug hunt): verify this watchdog is
                    // still the active generation. A newer bootInBackground
                    // call may have incremented bootGeneration between our
                    // snapshot and this hop — if so, we're stale and must not
                    // touch state.
                    guard self.bootGeneration == myGeneration else { return }
                    self.cancelBoot()
                    self.teardownPartialBootState()
                    self.status = .error
                    self.errorMessage = failureReason
                    let augmented = Self.augmentFailureWithBuffer(failureReason,
                                                                  buffer: self.outputBuffer)
                    let old = state?.linuxVMBootState ?? .idle
                    BiscuitsLog.vm.info("LinuxVM state: \(Self.stateDescription(old), privacy: .public) → failed (\(failureReason, privacy: .public))")
                    state?.linuxVMBootState = .failed(augmented)
                }
                return
            }
        }

        // Phase 7 reliability fix BH2#1: cancel any prior in-flight boot
        // Task BEFORE reassigning `bootTask`. A second `bootInBackground`
        // call (today only reachable from a hypothetical "retry boot" UI
        // path, but defensive against future callers) would otherwise leak
        // the prior Task — it'd keep running in the background, racing the
        // new one for the same `bootTask` slot and for the same `state`
        // mutations. Cancellation is idempotent and safe if `bootTask` is
        // already nil.
        self.bootTask?.cancel()
        self.bootTask = Task { @MainActor [weak self, weak state] in
            guard let self else { return }
            let beforeBooting = state?.linuxVMBootState ?? .idle
            BiscuitsLog.vm.info("LinuxVM state: \(Self.stateDescription(beforeBooting), privacy: .public) → booting")
            // BUG FIX (C4-3, deep bug hunt): capture the prior state BEFORE
            // writing .booting so we can restore it if boot() returns
            // .alreadyBootingOrRunning (the VM was already .ready or .booting
            // from a prior successful boot). Without this, a second
            // bootInBackground against a running VM clobbers .ready → .booting
            // and never restores it — the pill gets stuck on "Warming up…"
            // indefinitely.
            let priorState = beforeBooting
            state?.linuxVMBootState = .booting
            let start = Date()
            do {
                let result = try await self.boot()
                switch result {
                case .newlyBooted:
                    let elapsed = Date().timeIntervalSince(start)
                    BiscuitsLog.vm.info("LinuxVM booted in \(String(format: "%.2f", elapsed), privacy: .public)s")
                    let beforeReady = state?.linuxVMBootState ?? .idle
                    BiscuitsLog.vm.info("LinuxVM state: \(Self.stateDescription(beforeReady), privacy: .public) → ready")
                    state?.linuxVMBootState = .ready
                case .alreadyBootingOrRunning:
                    BiscuitsLog.vm.info("LinuxVM bootInBackground: previous boot still in flight; restoring prior state")
                    // Restore the state that was in effect before we clobbered
                    // it to .booting. If the VM was already .ready, this puts
                    // it back. If it was .booting from a prior call, the prior
                    // boot Task owns the lifecycle and will eventually set
                    // .ready or .failed.
                    state?.linuxVMBootState = priorState
                case .alreadyFailed:
                    let beforeFailed = state?.linuxVMBootState ?? .idle
                    BiscuitsLog.vm.info("LinuxVM state: \(Self.stateDescription(beforeFailed), privacy: .public) → failed (already-failed sentinel)")
                    state?.linuxVMBootState = .failed("Previous boot attempt failed; restart the app to retry")
                }
            } catch {
                BiscuitsLog.vm.error("LinuxVM boot failed: \(error.localizedDescription, privacy: .public)")
                let beforeFailed = state?.linuxVMBootState ?? .idle
                BiscuitsLog.vm.info("LinuxVM state: \(Self.stateDescription(beforeFailed), privacy: .public) → failed (catch)")
                let augmented = Self.augmentFailureWithBuffer(error.localizedDescription,
                                                              buffer: self.outputBuffer)
                state?.linuxVMBootState = .failed(augmented)
            }
        }
    }

    /// One-line description for a `LinuxVMBootState` used in `os.log` lines.
    /// Avoids the default reflection-based `String(describing:)` for the
    /// `.failed(String)` case so we don't dump arbitrarily long payloads into
    /// the log; payloads are truncated at 80 chars on a single line.
    static func stateDescription(_ s: LinuxVMBootState) -> String {
        switch s {
        case .idle:    return "idle"
        case .booting: return "booting"
        case .ready:   return "ready"
        case .failed(let msg):
            let oneLine = msg.replacingOccurrences(of: "\n", with: " ")
            let cap = 80
            if oneLine.count <= cap { return "failed(\(oneLine))" }
            return "failed(\(oneLine.prefix(cap))…)"
        }
    }

    /// Tack the last 5 lines of the serial-console output buffer onto a
    /// failure payload as a multi-line string. `LinuxVMBootPill` renders
    /// the message via SwiftUI `.help()`, which accepts multi-line strings,
    /// so the user sees:
    ///
    ///     VM boot timed out after 90s
    ///
    ///     Last serial output:
    ///       [ 1.234] EXT4-fs (vda): mounted filesystem
    ///       [ 1.345] systemd[1]: Reached target Local File Systems.
    ///       ...
    ///
    /// when they hover the failure pill. We cap each line at 200 chars so
    /// an attacker-controlled serial-console line (e.g. a malicious binary
    /// inside the rootfs spamming megabytes of output) can't blow up the
    /// tooltip. Whole-payload cap is the pill's `.help()` 256-char cap.
    static func augmentFailureWithBuffer(_ baseMessage: String, buffer: [String]) -> String {
        let tail = buffer.suffix(5)
        if tail.isEmpty {
            return baseMessage
        }
        let perLineCap = 200
        let renderedLines: [String] = tail.map { line in
            let stripped = line.replacingOccurrences(of: "\r", with: "")
            if stripped.count <= perLineCap { return "  \(stripped)" }
            return "  \(stripped.prefix(perLineCap))…"
        }
        return "\(baseMessage)\n\nLast serial output:\n\(renderedLines.joined(separator: "\n"))"
    }

    /// Cancel an in-flight boot Task. Used by future "retry boot" UI paths
    /// and by app-shutdown code when the VM never finished initialising.
    func cancelBoot() {
        bootTask?.cancel()
        bootTask = nil
        // BUG FIX 2026-05-21 (BH4): cancel the watchdog Task so a stale
        // 90s/30s timer doesn't fire during the next boot attempt and flip
        // published state to `.failed` mid-boot.
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    // MARK: - Serial-activity heartbeat (Phase 7 reliability fix BH2#2)
    //
    // `lastSerialActivity` is stamped every time the readability handler
    // accumulates bytes from /dev/hvc0 into `outputBuffer`. The boot
    // watchdog (in `bootInBackground`) reads this on every wake to detect
    // "VZ.start() resolved but the kernel printed nothing for 30 seconds"
    // — a wedge that the 90s absolute timer would still eventually catch,
    // but waiting 90s for a clearly-dead VM is a poor user experience.
    //
    // CONCURRENCY: `lastSerialActivity` is implicitly `@MainActor` because
    // `LinuxVM` is a `@MainActor` class. Every writer (the readability
    // handler's `Task { @MainActor in ... }` closure) and every reader
    // (the watchdog's `await MainActor.run`) is MainActor-isolated, so
    // accesses serialize on the main actor without an explicit lock.
    private var lastSerialActivity: Date = Date()

    /// Release every resource that a partially-completed `boot()` may have
    /// allocated. Safe to call repeatedly (every assignment is idempotent).
    /// Used by:
    ///   1. The `boot()` do/catch wrapper, on every failure path past the
    ///      `status = .booting` flip (BUG-1).
    ///   2. The 90s boot timeout in `bootInBackground` (BUG-3).
    ///   3. Future "retry boot" code paths.
    func teardownPartialBootState() {
        // If a VZ subprocess was already started (smoke test failed after
        // `start()` resolved, or boot threw mid-`bootBody` after
        // `virtualMachine.start()`), best-effort request a stop so we don't
        // leak an orphan helper. `requestStop()` is async and may itself
        // throw; we ignore the result because we're cleaning up after a
        // failure already.
        if let vm = self.vm {
            try? vm.requestStop()
        }
        serialOutput?.readabilityHandler = nil
        try? serialInput?.close()
        try? serialOutput?.close()
        serialInput = nil
        serialOutput = nil
        readSource?.cancel()
        readSource = nil
        self.vm = nil
    }

    // MARK: - Boot

    func boot() async throws -> BootResult {
        try await boot(rootfsOverride: nil)
    }

    /// Internal boot entry that accepts a rootfs override URL. Public boot
    /// callers should use `boot()` (no args); `swapRootfs(to:)` is the only
    /// callsite that supplies an override.
    func boot(rootfsOverride: URL?) async throws -> BootResult {
        // Architecture + framework availability gate (BUG-12). Phase 1 ships
        // an arm64-only Alpine image; a clean error here is much more
        // actionable than a generic VZ failure mid-boot on Intel or on a
        // sandbox that strips the virtualization entitlement.
        #if !arch(arm64)
        throw LinuxVMError.unsupportedArchitecture
        #endif
        guard VZVirtualMachine.isSupported else {
            throw LinuxVMError.virtualizationUnavailable
        }

        // Re-entry guard: another boot is in flight, or the VM is already
        // running, or it's mid-shutdown. Return a sentinel so the caller
        // (`bootInBackground`) knows not to overwrite the published state
        // (BUG-2 / BUG-7).
        if status == .error {
            return .alreadyFailed
        }
        guard status == .stopped else {
            return .alreadyBootingOrRunning
        }
        status = .booting

        // BUG-1 wrap: every `try` past this point routes through the catch
        // so we always nil published state (`status = .error`,
        // `errorMessage = …`), tear down any half-initialized VZ resources,
        // and rethrow so the caller still observes the failure.
        do {
            try await bootBody(rootfsOverride: rootfsOverride)
            return .newlyBooted
        } catch {
            self.status = .error
            self.errorMessage = error.localizedDescription
            self.teardownPartialBootState()
            throw error
        }
    }

    /// Inner boot path. All allocation + start work lives here so the outer
    /// `boot()` can wrap it in a single `do/catch` without repeating the
    /// teardown logic at every throw site.
    ///
    /// `rootfsOverride` lets `swapRootfs(to:)` boot the VM against a
    /// pre-cloned rootfs from the warm-pool (or any caller-supplied
    /// disk image) instead of the bundled file in `vmDirectory`. When nil,
    /// boot against the canonical bundled rootfs.
    private func bootBody(rootfsOverride: URL? = nil) async throws {

        let initrdPath = vmDirectory.appendingPathComponent("initramfs-virt")
        let bundledRootFSPath = vmDirectory.appendingPathComponent("rootfs.img")
        let rootFSPath = rootfsOverride ?? bundledRootFSPath
        let extractedKernelPath = vmDirectory.appendingPathComponent("vmlinuz-extracted.bin")

        // We require the COMPLETE set of files: the gzip-stripped inner
        // kernel image (`vmlinuz-extracted.bin`), the Alpine initramfs, and
        // the Alpine live ISO. The raw zboot kernel (`vmlinuz`) is no
        // longer on the runtime path (see boot loader block below) — the
        // fetch script still produces it because the extraction reads from
        // it, but the build is allowed to omit it from the bundle. We
        // therefore do NOT include it in this guard.
        guard FileManager.default.fileExists(atPath: extractedKernelPath.path),
              FileManager.default.fileExists(atPath: initrdPath.path),
              FileManager.default.fileExists(atPath: rootFSPath.path) else {
            throw LinuxVMError.missingBootImages
        }

        // VM configuration
        let config = VZVirtualMachineConfiguration()

        // Boot loader — VZLinuxBootLoader on the gzip-stripped inner kernel.
        //
        // Updated 2026-05-15 (Phase 1.5 Sub-problem B): boot via direct-kernel
        // instead of VZEFIBootLoader so we can pass `console=hvc0` on the
        // kernel cmdline. Alpine 3.21.7's stock grub.cfg sets
        // `console=tty0 console=ttyAMA0`, neither of which routes printk to
        // the virtio-console pipe — the EFI path was therefore silent
        // end-to-end (verified in PHASE15-STANDALONE-VZ-TEST-RESULTS.md).
        // With the explicit `console=hvc0` cmdline, Alpine routes printk
        // to /dev/hvc0 and the marker-protocol shell becomes reachable
        // (verified in PHASE15-SUBPROBLEM-B-RESULTS.md and
        // PHASE15-RECOVERY-SHELL-VERIFICATION.md).
        //
        // VZLinuxBootLoader still rejects the raw zboot kernel (`vmlinuz`)
        // with "Internal Virtualization error" — that's a hard format
        // requirement, not a bug we can work around. We instead bundle the
        // gzip-stripped inner Image at `Resources/LinuxVM/vmlinuz-extracted.bin`,
        // produced and SHA-verified by `Scripts/fetch-alpine-arm64.sh` at
        // fetch time (sourced from `Scripts/StandaloneVZTest/extract-kernel.sh`).
        //
        // EFI variable store plumbing (`Self.efiVariableStorePath()`) is no
        // longer on the boot path. The helper is intentionally kept on the
        // type so a future EFI-fallback boot config can find it without
        // re-introducing the dual-store path concern from BUG-5.
        // Phase 4 (2026-05-18): rootfs is now a real ext4 disk image with
        // the Recommended package set pre-installed (was the Alpine 3.21.7
        // live ISO). Kernel cmdline updated to mount /dev/vda as ext4
        // root with rw — replaces the live-mode `modules=loop,squashfs,
        // sd-mod,usb-storage` which was for the live ISO's modloop
        // squashfs path. The `console=…` triple stays as-is so the
        // serial-console marker protocol from Phase 1.5 still works.
        //
        // Phase 7 (2026-05-20): added `biscuits_overlay=1` sentinel so the
        // custom initramfs hook can mount the second virtio-blk (/dev/vdb,
        // attached below) as an overlayfs upper over the now-read-only
        // bundled rootfs. The kernel itself ignores unknown cmdline tokens,
        // so this is a pure userspace sentinel. See
        // `Resources/LinuxVM-Dockerfile/initramfs-overlay-hook.sh` for the
        // guest-side wiring.
        // Phase 7: rootfs flips back to read-only (root=/dev/vda **ro**
        // before remount). With the overlay disk attached, writes from
        // `apk add` land on /dev/vdb (mounted at /overlay) so the
        // bundled rootfs.img stays pristine across reboots and app
        // upgrades. If the initramfs hook is unavailable or fails, the
        // post-boot mount in `setupGuestEnvironment()` still exposes
        // /dev/vdb at /overlay as a recovery path.
        let bootLoader = VZLinuxBootLoader(kernelURL: extractedKernelPath)
        bootLoader.initialRamdiskURL = initrdPath
        bootLoader.commandLine = "root=/dev/vda ro rootfstype=ext4 quiet console=tty0 console=ttyAMA0 console=hvc0 biscuits_overlay=1"
        config.bootLoader = bootLoader

        // CPU & Memory. Phase 1 bumps both above v1 defaults: 4 vCPUs (was 2)
        // and 1 GiB RAM (was 256 MiB). Alpine live mode loads its modloop
        // squashfs into RAM, so 256 MiB is too tight on arm64 — 1 GiB gives
        // headroom for boot + agent commands without thrashing.
        config.cpuCount = max(VZVirtualMachineConfiguration.minimumAllowedCPUCount, 4)
        config.memorySize = max(VZVirtualMachineConfiguration.minimumAllowedMemorySize, 1024 * 1024 * 1024)

        // Storage — Phase 7 (2026-05-20) wires two virtio-blk disks:
        //
        //   /dev/vda — the bundled rootfs.img, READ-ONLY. The Phase 4 build
        //     flipped this to readOnly:false so `apk add` could persist new
        //     packages; that decision turned out to be a footgun (Phase 7
        //     spec: "The bundled image must NOT be modified — that's the
        //     whole point of the overlay"). Notarized/hardened builds reject
        //     writes against the sealed app bundle, and an app upgrade
        //     silently replaces the rootfs and loses every package the agent
        //     installed. So we flip back to readOnly:true here and let
        //     the second disk absorb writes.
        //
        //   /dev/vdb — a 1 GiB sparse raw image at
        //     `~/Library/Application Support/Biscuits/v2/LinuxVM-runtime/overlay.img`,
        //     created (idempotently) by `LinuxVMOverlayDisk.ensureOverlayDisk`
        //     before the VZ config is built. This is the copy-on-write
        //     overlay disk: writes that would otherwise touch the bundled
        //     rootfs land here instead, preserved across VM reboots and app
        //     upgrades. The cmdline carries `biscuits_overlay=1` so the
        //     Alpine initramfs hook (see
        //     `Resources/LinuxVM-Dockerfile/initramfs-overlay-hook.sh`) can
        //     detect overlay mode and run the overlayfs switch_root setup.
        //
        // FALLBACK semantics if the initramfs hook is absent or fails: the
        // disk is still attached at /dev/vdb but is NOT used as an overlayfs
        // upper. `setupGuestEnvironment()` then mounts /dev/vdb at /overlay
        // post-boot so recovery/debugging flows can persist state without
        // modifying the bundled rootfs.
        //
        // The overlay disk creation may take ~50ms on a fresh install (sparse
        // dd of 1 GiB). It's idempotent — subsequent boots are a fileExists
        // check. We await this BEFORE config.validate() so an overlay-create
        // failure surfaces as a normal boot error, not a half-built VM.
        let overlayRuntimeDir = LinuxVMOverlayDisk.runtimeDirectoryURL()
        let overlayDiskURL = try await LinuxVMOverlayDisk.ensureOverlayDisk(at: overlayRuntimeDir)

        // ext4 mounts via initramfs as `ro` first then `remount,rw` later;
        // we keep `readOnly: true` at the VZ layer so the host can't be
        // tricked into mutating the bundled image even if a guest-side
        // remount fails open.
        let rootFSAttachment = try VZDiskImageStorageDeviceAttachment(url: rootFSPath, readOnly: true)
        // Overlay disk is writable — that's the whole point.
        let overlayAttachment = try VZDiskImageStorageDeviceAttachment(url: overlayDiskURL, readOnly: false)
        config.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: rootFSAttachment),
            VZVirtioBlockDeviceConfiguration(attachment: overlayAttachment)
        ]

        // Network — NAT for package installs (later phases). Phase 1 doesn't
        // require network for the `echo hello` smoke test, but it costs
        // nothing and Phase 4 will need it.
        let networkConfig = VZVirtioNetworkDeviceConfiguration()
        networkConfig.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [networkConfig]

        // Serial console via pipes
        // inputPipe: host writes -> VM reads (host writes to inputPipe.fileHandleForWriting, VM reads from inputPipe.fileHandleForReading)
        // outputPipe: VM writes -> host reads (VM writes to outputPipe.fileHandleForWriting, host reads from outputPipe.fileHandleForReading)
        let inputPipe = Pipe()   // Host -> VM
        let outputPipe = Pipe()  // VM -> Host

        let serialPort = VZVirtioConsoleDeviceSerialPortConfiguration()
        serialPort.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: inputPipe.fileHandleForReading,   // VM reads from here
            fileHandleForWriting: outputPipe.fileHandleForWriting   // VM writes to here
        )
        config.serialPorts = [serialPort]

        self.serialInput = inputPipe.fileHandleForWriting     // Host writes here -> VM
        self.serialOutput = outputPipe.fileHandleForReading   // Host reads here <- VM

        // Virtio-fs share — Phase 2b (2026-05-17).
        //
        // When `workspaceShareURL` is set, expose the host directory at
        // `/workspace` inside the VM. Per the two-sibling layout this is the
        // user's `<parent>/Workspace/` (= `WorkspaceHandle.agentRootURL`), and
        // the sibling `<parent>/Biscuits/` (which holds Credentials/, master.key,
        // api.json, chat-history/, skills/, etc.) sits OUTSIDE this share root
        // by construction — physical exclusion is automatic.
        //
        // Writable (`readOnly: false`): the agent must be able to save files
        // back into the user's workspace (downloads, generated documents,
        // project edits). The mount on the guest side happens post-boot in
        // `setupGuestEnvironment()` over the serial console.
        //
        // When `workspaceShareURL` is nil (e.g. the fallback `LinuxVM()`
        // instances used by VMPackageManagerApp), no share is configured. The
        // VM still boots, but `/workspace` will not exist inside it. The
        // mount step in `setupGuestEnvironment()` is also skipped.
        //
        // VZVirtioFileSystemDeviceConfiguration requires macOS 13+, which is
        // also the minimum-deployment-target for the SwiftPM target — no
        // availability gate needed.
        if let shareURL = workspaceShareURL {
            let shareConfig = VZVirtioFileSystemDeviceConfiguration(tag: Self.workspaceShareTag)
            shareConfig.share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: shareURL, readOnly: false)
            )
            config.directorySharingDevices = [shareConfig]
            BiscuitsLog.vm.info(
                "LinuxVM: configured virtio-fs share '\(Self.workspaceShareTag, privacy: .public)' → \(shareURL.path, privacy: .public)"
            )
        } else {
            BiscuitsLog.vm.info("LinuxVM: no workspace share configured — boot proceeds without /workspace mount")
        }

        // Entropy
        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        try config.validate()

        // Create and start VM — must be on main thread (we are @MainActor)
        let virtualMachine = VZVirtualMachine(configuration: config)
        virtualMachine.delegate = delegate
        self.vm = virtualMachine

        startReadingSerial()

        // `vm.start { ... }` (completion-handler form) rather than `try await vm.start()`:
        // the async overload wedges on macOS 26.2 from a @MainActor context (continuation
        // never resumes; MainActor is held synchronously and even Task.detached
        // `await MainActor.run` blocks). The completion-handler form on the exact same
        // rig fires `.success` in ~0.12–0.24s. Evidence in
        // `PHASE15-STANDALONE-VZ-TEST-RESULTS.md`. Don't revert without re-testing.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            virtualMachine.start { result in
                switch result {
                case .success:
                    continuation.resume()
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
        }
        status = .running

        // Wait for boot to settle, then setup environment. The 3s sleep is a
        // pragmatic floor — Alpine's netboot path typically reaches a usable
        // shell in 1.5–2.5s on Apple Silicon, so 3s gives a comfortable margin
        // before we start sending shell input. `setupGuestEnvironment` now
        // includes a smoke test that throws `.smokeTestFailed(...)` if the
        // marker-protocol shell never responds — that throw propagates up
        // through this function, into the outer `boot()` do/catch, and
        // surfaces as a clear failure in the chat pill.
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        try await setupGuestEnvironment()
    }

    // MARK: - Serial I/O

    private func startReadingSerial() {
        guard let output = serialOutput else { return }

        output.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }

            Task { @MainActor [weak self] in
                guard let self = self else { return }
                // Phase 7 reliability fix BH2#2: stamp the heartbeat BEFORE
                // line splitting so the watchdog sees any byte traffic at
                // all, even partial lines or pure whitespace from a noisy
                // kernel printk.
                self.lastSerialActivity = Date()
                let lines = text.components(separatedBy: .newlines)
                for line in lines where !line.isEmpty {
                    self.outputBuffer.append(line)
                }
                if self.outputBuffer.count > self.maxOutputLines {
                    self.outputBuffer.removeFirst(self.outputBuffer.count - self.maxOutputLines)
                }

                // Check for command markers if capturing
                if self.isCapturing {
                    self.commandOutputAccumulator += text
                    self.checkForCommandCompletion()
                }
            }
        }
    }

    // Echo-collision-safe marker parser.
    //
    // The recovery shell on /dev/hvc0 (and any future getty/inittab shell)
    // runs with terminal echo ON. The host writes the wrapped command line
    // `echo '<<START>>' ; <cmd> 2>&1 ; echo '<<EXIT:'$?'>>'\n` and the shell
    // echoes every byte back BEFORE expanding `$?`. The echo therefore
    // contains the literal bytes `<<EXIT:'$?'>>` (unexpanded), and a naive
    // first-match parser sees that echo, parses the payload `'$?'` as
    // non-Int (returning exit=-1), declares the command complete, and the
    // NEXT command is dispatched on top of a still-running shell.
    //
    // Reproduced in `Scripts/StandaloneVZTest/vztest-driven.log` and fixed
    // in `vztest-driven-v2.log`. Reference implementation lives in
    // `Scripts/StandaloneVZTest/main.swift` (`MarkerRunner.appendChunk`).
    // See `PHASE15-RECOVERY-SHELL-VERIFICATION.md` for the full evidence.
    //
    // Fix: scan forward through EVERY `<<EXIT:N>>` candidate, accept only
    // the first whose payload parses as a base-10 `Int`. Echo-collision
    // markers (payload `'$?'`) are skipped. Stdout extraction uses the
    // backward-search for `<<START>>` so we pick the LAST occurrence (the
    // one from the actual `echo '<<START>>'` execution), not the echo of
    // the wrapped command line.
    //
    // Note on the broader marker-collision risk (BUG-10): commands whose
    // stdout legitimately contains a base-10 `<<EXIT:N>>` substring will
    // still trip the parser. That's the same Phase-3 concern BUG-10 already
    // documented and is out of scope here.
    private func checkForCommandCompletion() {
        guard isCapturing else { return }

        // Scan forward for an integer-payload <<EXIT:N>> marker.
        var cursor = commandOutputAccumulator.startIndex
        var foundExitCode: Int? = nil
        while cursor < commandOutputAccumulator.endIndex {
            guard let exitRange = commandOutputAccumulator.range(
                of: "<<EXIT:",
                range: cursor..<commandOutputAccumulator.endIndex
            ) else { return }
            let afterMarker = commandOutputAccumulator[exitRange.upperBound...]
            guard let endRange = afterMarker.range(of: ">>") else { return } // wait for more
            let codeStr = String(afterMarker[afterMarker.startIndex..<endRange.lowerBound])
            if let exitCode = Int(codeStr) {
                foundExitCode = exitCode
                break
            }
            cursor = endRange.upperBound
        }
        guard let exitCode = foundExitCode else { return }

        // Extract stdout between the LAST <<START>> (the one from the real
        // echo execution, not the echo of the command line) and the
        // integer <<EXIT:N>> marker. Strip a trailing CR/LF/CRLF after
        // <<START>> so trimming whitespace later doesn't over-eat single
        // characters of legitimate output.
        var stdout = commandOutputAccumulator
        if let exitMarkerRange = stdout.range(of: "<<EXIT:\(exitCode)>>") {
            stdout = String(stdout[..<exitMarkerRange.lowerBound])
        }
        if let startRange = stdout.range(of: "<<START>>", options: .backwards) {
            var idx = startRange.upperBound
            if idx < stdout.endIndex {
                let c = stdout[idx]
                if c == "\n" || c == "\r" {
                    idx = stdout.index(after: idx)
                    if idx < stdout.endIndex && stdout[idx] == "\n" {
                        idx = stdout.index(after: idx)
                    }
                }
            }
            stdout = String(stdout[idx...])
        }

        isCapturing = false
        commandOutputAccumulator = ""
        commandContinuation?.resume(returning: (
            stdout: stdout.trimmingCharacters(in: .whitespacesAndNewlines),
            exitCode: exitCode
        ))
        commandContinuation = nil
        isExecutingCommand = false
        drainCommandQueue()
    }

    private func writeToSerial(_ text: String) {
        guard let input = serialInput, let data = text.data(using: .utf8) else { return }
        input.write(data)
    }

    // MARK: - Command Execution (Serialized Queue)

    /// Execute a command in the VM. Commands are queued and run one at a time to prevent
    /// marker collision. This is safe to call concurrently from multiple tools.
    func runCommand(_ command: String, timeout: Int = 30) async -> (stdout: String, exitCode: Int) {
        guard status == .running else {
            return (stdout: "Error: VM is not running (status: \(status.rawValue))", exitCode: -1)
        }

        return await withCheckedContinuation { continuation in
            pendingCommands.append((command: command, timeout: timeout, continuation: continuation))
            drainCommandQueue()
        }
    }

    private func drainCommandQueue() {
        guard !isExecutingCommand, let next = pendingCommands.first else { return }
        pendingCommands.removeFirst()
        isExecutingCommand = true

        let wrapped = "echo '<<START>>' ; \(next.command) 2>&1 ; echo '<<EXIT:'$?'>>'\n"
        commandContinuation = next.continuation
        commandOutputAccumulator = ""
        isCapturing = true
        // BUG FIX (C4-5, deep bug hunt): increment the command generation so
        // the timeout Task can verify it's still relevant before acting.
        commandGeneration += 1
        let myCommandGeneration = commandGeneration
        writeToSerial(wrapped)

        // Timeout safety
        // BUG FIX (C4-5, deep bug hunt): clamp timeout to >= 1 to prevent
        // UInt64(-1) trap (negative sentinel values crash the MainActor).
        let timeoutSec = max(1, next.timeout)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSec) * 1_000_000_000)
            guard let self = self, self.isCapturing else { return }
            // BUG FIX (C4-5, deep bug hunt): verify the timeout belongs to
            // the current command, not a stale one. If command A completed
            // normally and command B started, commandGeneration has advanced
            // past myCommandGeneration — resuming now would corrupt B's
            // continuation with A's timeout.
            guard self.commandGeneration == myCommandGeneration else { return }
            self.isCapturing = false
            let partial = self.commandOutputAccumulator
            self.commandOutputAccumulator = ""
            self.commandContinuation?.resume(returning: (
                stdout: partial.isEmpty ? "Command timed out after \(timeoutSec)s" : partial,
                exitCode: -1
            ))
            self.commandContinuation = nil
            self.isExecutingCommand = false
            self.drainCommandQueue()
        }
    }

    func sendInput(_ text: String) {
        writeToSerial(text)
    }

    // MARK: - Guest Setup

    private func setupGuestEnvironment() async throws {
        // Phase 1 keeps guest setup minimal — just enough to confirm the
        // shell is reachable. Agent-specific tweaks (predictable PS1, PATH
        // normalization, agent user) are intentionally deferred to Phase 4
        // per the LINUX_VM_GAPS.md "lean version" decision. Phase 2b
        // (2026-05-17) adds the virtio-fs `/workspace` mount step below the
        // smoke test.

        // Smoke test (BUG-16 / hallucination H1 fix). The Phase 1 boot
        // success criterion is "the agent can `echo hello` over the serial
        // console". This is the load-bearing check that the kernel cmdline,
        // initramfs init scripts, and getty-on-/dev/hvc0 path all work
        // end-to-end. The 30s timeout is conservative — typical response
        // is sub-second — so the only realistic way to fail it is for
        // Alpine's `setup_inittab_console` to not have spawned a getty on
        // the virtio-console device. If this fires, we surface a specific
        // error so the next maintainer knows exactly what to debug
        // (probably an explicit `console=hvc0` cmdline injection or a
        // change to Alpine's init scripts).
        let smoke = await runCommand("echo BISCUITS_SMOKE_OK", timeout: 30)
        guard smoke.exitCode == 0,
              smoke.stdout.contains("BISCUITS_SMOKE_OK") else {
            BiscuitsLog.vm.error(
                "LinuxVM smoke test failed: exit=\(smoke.exitCode), stdout=\(smoke.stdout, privacy: .public)"
            )
            throw LinuxVMError.smokeTestFailed(
                "getty did not respond on /dev/hvc0 within 30s — kernel cmdline may need an explicit `console=hvc0` flag, or the Alpine init may not have autodetected the virtio-console device."
            )
        }
        BiscuitsLog.vm.info("LinuxVM smoke test passed (echo round-trip OK)")

        // Phase 2b — virtio-fs `/workspace` mount.
        //
        // We use post-boot serial-console mount (Option B in the spec) rather
        // than pre-cooking the rootfs because the bundled rootfs is vanilla
        // Alpine 3.21.7 — modifying it would mean rebuilding the ISO on every
        // change, breaking the "drop-in upstream image" deliverable from
        // Phase 1. The mount adds ~50ms to boot time, which is acceptable.
        //
        // Skipped when no share was configured (e.g. fallback `LinuxVM()`
        // instances used by VMPackageManagerApp's fallback bridge).
        if workspaceShareURL != nil {
            try await mountWorkspaceShare()
        } else {
            BiscuitsLog.vm.info("LinuxVM: skipping /workspace mount — no share configured")
        }

        // Phase 7 — `/overlay` fallback mount.
        //
        // The initramfs overlay hook should consume /dev/vdb before
        // switch_root, making `/` an overlayfs mount. This fallback stays in
        // place as a recovery path for broken/missing custom initramfs builds:
        // it mounts /dev/vdb at /overlay after boot so diagnostics still have
        // a persistent scratch location without modifying the bundled rootfs.
        //
        // Failure here is logged but NON-fatal — boot still succeeds. A
        // missing /overlay just means cache files come back to ephemeral
        // tmpfs after a reboot. The Phase 1 smoke-test contract ("agent
        // can echo over the serial console") is unchanged.
        await mountOverlayFallback()
    }

    /// Mount /dev/vdb at /overlay so write-persistence patterns
    /// (e.g. `apk add --cache-dir /overlay/var/cache/apk`) survive reboots
    /// without modifying the read-only bundled rootfs.
    ///
    /// First-boot path: /dev/vdb is a zero-filled raw image (created by
    /// `LinuxVMOverlayDisk.ensureOverlayDisk`). The first thing this
    /// method does is detect "raw zero blocks at the start of the device"
    /// and run `mkfs.ext4 -F /dev/vdb` if needed. Subsequent boots see
    /// the ext4 superblock and skip the mkfs step.
    ///
    /// Idempotent: a second call after a successful first call observes
    /// the existing mount via /proc/mounts and returns cleanly.
    ///
    /// NON-fatal. This function logs problems to `os.log` but does NOT
    /// throw — overlay mount failure must not break boot. The rootfs is
    /// still usable read-only; only writes that depend on /overlay break.
    private func mountOverlayFallback() async {
        // If the initramfs hook succeeded, /dev/vdb is already the upperdir
        // backing `/`, so the fallback must be a no-op.
        let rootOverlayMounted = await runCommand(
            "awk '$2 == \"/\" && $3 == \"overlay\" { found=1 } END { exit found ? 0 : 1 }' /proc/mounts",
            timeout: 5
        )
        if rootOverlayMounted.exitCode == 0 {
            BiscuitsLog.vm.info("LinuxVM: root overlayfs active, skipping /overlay fallback mount")
            return
        }

        // Step 1 — already mounted? Skip.
        let alreadyMounted = await runCommand(
            "grep -q ' /overlay ext4 ' /proc/mounts",
            timeout: 5
        )
        if alreadyMounted.exitCode == 0 {
            BiscuitsLog.vm.info("LinuxVM: /overlay already mounted, skipping fallback mount")
            return
        }

        // Step 2 — does /dev/vdb exist? If the kernel didn't enumerate the
        // second virtio-blk for any reason (very unlikely — VZ guarantees
        // device enumeration order matches storageDevices), bail with a log.
        let deviceCheck = await runCommand("test -b /dev/vdb", timeout: 5)
        guard deviceCheck.exitCode == 0 else {
            BiscuitsLog.vm.error(
                "LinuxVM: /dev/vdb not present in guest — overlay disk did not enumerate. /overlay will be skipped. Writes via the in-app package installer will be ephemeral until next reboot."
            )
            return
        }

        // Step 3 — does /dev/vdb already have an ext4 superblock? `blkid`
        // returns 0 + prints `TYPE=...` when a recognised FS is present, and
        // exits non-zero when the device is raw / unknown. We only mkfs the
        // raw-zero case to avoid stomping a pre-existing FS.
        let probe = await runCommand("blkid /dev/vdb 2>/dev/null || true", timeout: 5)
        let needsFormat = !probe.stdout.contains("TYPE=\"ext4\"")
        if needsFormat {
            BiscuitsLog.vm.info("LinuxVM: formatting /dev/vdb as ext4 (first-boot overlay init)")
            // mkfs.ext4 -F suppresses the "are you sure?" prompt that would
            // otherwise hang on a fresh raw disk. -L tag for diagnostics.
            // The 90s timeout covers slow disks; a 1 GiB ext4 mkfs on Apple
            // Silicon typically completes in <3s.
            let mkfs = await runCommand(
                "mkfs.ext4 -F -L biscuits-overlay /dev/vdb",
                timeout: 90
            )
            guard mkfs.exitCode == 0 else {
                BiscuitsLog.vm.error(
                    "LinuxVM: mkfs.ext4 /dev/vdb failed (exit \(mkfs.exitCode)): \(mkfs.stdout)"
                )
                return
            }
        }

        // Step 4 — create the mount point + mount.
        let mkdir = await runCommand("mkdir -p /overlay", timeout: 5)
        guard mkdir.exitCode == 0 else {
            BiscuitsLog.vm.error(
                "LinuxVM: mkdir /overlay failed (exit \(mkdir.exitCode)): \(mkdir.stdout)"
            )
            return
        }
        let mount = await runCommand("mount -t ext4 /dev/vdb /overlay", timeout: 15)
        guard mount.exitCode == 0 else {
            BiscuitsLog.vm.error(
                "LinuxVM: mount /dev/vdb /overlay failed (exit \(mount.exitCode)): \(mount.stdout)"
            )
            return
        }

        // Step 5 — pre-create the apk cache directory so userspace doesn't
        // have to. Cheap and idempotent.
        _ = await runCommand("mkdir -p /overlay/var/cache/apk", timeout: 5)
        BiscuitsLog.vm.info("LinuxVM: /overlay (ext4 on /dev/vdb) mounted")
    }

    /// Mount the host-side virtio-fs share at `/workspace` inside the VM.
    /// Idempotent: a second call after a successful first call does NOT
    /// re-mount; it observes that `/workspace` is already mounted and returns
    /// cleanly. On any failure throws `LinuxVMError.workspaceMountFailed(...)`
    /// with the guest-side stderr appended so the chat-pill error message
    /// surfaces a concrete debugging hook.
    ///
    /// Command sequence sent over the serial console (each via the
    /// marker-protocol `runCommand`):
    ///   1. Check `/proc/mounts` for an existing `/workspace virtiofs` line.
    ///      Exit 0 → already mounted; skip the next two steps (idempotency).
    ///   2. `mkdir -p /workspace` — creates the mount point. Idempotent
    ///      by design (busybox mkdir).
    ///   3. `mount -t virtiofs <tag> /workspace` — performs the mount. The
    ///      tag MUST match `LinuxVM.workspaceShareTag` ("workspace") which
    ///      we set in `bootBody()`'s `VZVirtioFileSystemDeviceConfiguration`.
    ///   4. `ls /workspace > /dev/null` — sanity check the mount returns a
    ///      readable directory (catches "mount succeeded but is empty / wrong
    ///      kind" edge cases).
    ///
    /// Alpine 3.21.7's virt kernel ships virtiofs built-in (verified in the
    /// stock Alpine arm64 kernel config), so no `modprobe virtiofs` is needed.
    /// If a future Alpine version moves virtiofs to a loadable module, add
    /// `modprobe virtiofs` between steps 1 and 2.
    private func mountWorkspaceShare() async throws {
        let tag = Self.workspaceShareTag

        // Step 1 — idempotency check. `grep -q` returns 0 on match, 1 on no
        // match. Either is fine for us; we only skip if 0.
        let alreadyMounted = await runCommand(
            "grep -q ' /workspace virtiofs ' /proc/mounts",
            timeout: 5
        )
        if alreadyMounted.exitCode == 0 {
            BiscuitsLog.vm.info("LinuxVM: /workspace already mounted, skipping re-mount")
            // Still sanity-check that the directory is listable — catches the
            // "/proc/mounts says yes but the mount is dead" edge case.
            let ls = await runCommand("ls /workspace > /dev/null", timeout: 10)
            guard ls.exitCode == 0 else {
                throw LinuxVMError.workspaceMountFailed(
                    "Existing /workspace mount is unreadable: \(ls.stdout)"
                )
            }
            return
        }

        // Step 2 — create the mount point. Idempotent.
        let mkdir = await runCommand("mkdir -p /workspace", timeout: 5)
        guard mkdir.exitCode == 0 else {
            throw LinuxVMError.workspaceMountFailed(
                "mkdir /workspace failed (exit \(mkdir.exitCode)): \(mkdir.stdout)"
            )
        }

        // Step 3 — perform the mount. The tag is a Swift-controlled constant
        // (no user input), so plain string interpolation is safe.
        let mount = await runCommand(
            "mount -t virtiofs \(tag) /workspace",
            timeout: 15
        )
        guard mount.exitCode == 0 else {
            throw LinuxVMError.workspaceMountFailed(
                "mount -t virtiofs \(tag) /workspace failed (exit \(mount.exitCode)): \(mount.stdout). Likely cause: virtiofs kernel module missing, or the share tag in VZVirtioFileSystemDeviceConfiguration doesn't match the guest-side mount command."
            )
        }

        // Step 4 — sanity check. `ls /workspace > /dev/null` should exit 0 on
        // any directory we can read, even an empty one. Exit non-zero means
        // the mount succeeded but the directory is unreadable (permissions
        // mismatch, or a stale FS handle).
        let sanity = await runCommand("ls /workspace > /dev/null", timeout: 10)
        guard sanity.exitCode == 0 else {
            throw LinuxVMError.workspaceMountFailed(
                "post-mount sanity check failed: ls /workspace exit=\(sanity.exitCode), stdout=\(sanity.stdout)"
            )
        }

        BiscuitsLog.vm.info("LinuxVM: /workspace mount succeeded")
    }

    // MARK: - Shutdown

    func shutdown() async {
        guard let vm = vm, status == .running else { return }
        // BUG FIX 2026-05-21 (BH4): send `poweroff` BEFORE flipping `status`
        // to `.shuttingDown`. The previous order tripped `runCommand`'s
        // `guard status == .running` guard, so the poweroff was silently
        // never sent — every shutdown was hard-killed via `requestStop()`
        // after the 2s sleep, never giving Alpine a chance to flush
        // filesystems and unmount cleanly. We bypass the queue with a
        // direct serial write so we don't depend on the marker-protocol
        // round-trip (which is unreliable mid-shutdown anyway).
        writeToSerial("poweroff\n")
        status = .shuttingDown
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        if status != .stopped {
            try? vm.requestStop()
            status = .stopped
        }
        serialOutput?.readabilityHandler = nil
        readSource?.cancel()
        readSource = nil
        // Explicit `close()` (BUG-13). Setting the strong refs to nil drops
        // the FileHandle refcount, but the underlying pipe FDs may still be
        // held by the VZ subprocess via the `VZFileHandleSerialPortAttachment`.
        // `close()` ensures we release the host-side end immediately rather
        // than waiting for the descendant VZ helper to exit.
        try? serialInput?.close()
        try? serialOutput?.close()
        serialInput = nil
        serialOutput = nil
        self.vm = nil

        // BUG FIX 2026-05-21 (BH4): drain hanging command continuations so
        // callers awaiting `runCommand` don't deadlock across reboot. The
        // in-flight command's timeout Task will still fire and resume its
        // own continuation, but every other queued command's caller would
        // wait forever (or up to 30s × N until each timeout naturally
        // unwinds) without this drain. We also drop any in-flight capture
        // state so a stale marker accumulator can't contaminate the next
        // boot.
        let drained = pendingCommands
        pendingCommands.removeAll()
        for queued in drained {
            queued.continuation.resume(returning: (
                stdout: "Error: VM shut down before command completed",
                exitCode: -1
            ))
        }
        if isCapturing, let cont = commandContinuation {
            commandContinuation = nil
            isCapturing = false
            commandOutputAccumulator = ""
            isExecutingCommand = false
            cont.resume(returning: (
                stdout: "Error: VM shut down before command completed",
                exitCode: -1
            ))
        } else {
            isExecutingCommand = false
        }
    }

    // MARK: - Warm-pool rootfs swap (Phase 7)
    //
    // `swapRootfs(to:)` replaces the live VM's root disk with a different
    // rootfs image — typically a pre-cloned copy from `LinuxVMWarmPool` so
    // the "swap" is effectively a fast reboot off a hot image rather than
    // a full kernel cold boot.
    //
    // WHY THIS IS NOT TRULY LIVE: Virtualization.framework does not support
    // live storage reattachment. `VZVirtualMachineConfiguration` is read by
    // `VZVirtualMachine.init` once and frozen — there is no `replaceDisk(
    // at: with:)` API. The only safe path is:
    //   1. Stop the current VM (graceful poweroff + cleanup).
    //   2. Build a new VZVirtualMachineConfiguration with the new rootfs.
    //   3. Re-create VZVirtualMachine and call `start()`.
    //
    // Steps 1–3 sequenced sequentially. Expected wall-clock downtime is
    // 2–5 seconds on Apple Silicon — most of that is steps 1 (graceful
    // poweroff settle, ~2s) and 3 (Alpine boot, ~5–15s for a cold boot but
    // typically <8s with the warm-pool's already-paged-in disk).
    //
    // CALLER GUARDS:
    //   - Caller is responsible for `await LinuxVMWarmPool.shared
    //     .discardWarmReplacement()` after a successful swap so the next
    //     `prepareWarmReplacement` rebuilds against the current bundled
    //     rootfs.
    //   - Caller must not call `swapRootfs` concurrently with itself; the
    //     `@MainActor` isolation serializes calls but doesn't prevent
    //     a logical reentry where two callers see "running" before either
    //     completes step 1. In practice the chat-coordinator is the only
    //     caller and it gates against concurrent swap intent.
    //   - The new rootfs must exist on disk and be the same format as the
    //     bundled rootfs (ext4 with the expected layout). We don't sniff
    //     content — a corrupt warm clone would fail at boot.
    //
    // FAILURE: on any throw from `boot()` after the shutdown completes,
    // `status` reverts to `.error` and the catch block surfaces the
    // underlying error. The VM is NOT auto-rebooted against the bundled
    // rootfs — that's a policy decision for the chat coordinator
    // (retry-against-bundled vs surface-error-to-user).
    func swapRootfs(to newRootfsURL: URL) async throws {
        guard FileManager.default.fileExists(atPath: newRootfsURL.path) else {
            throw LinuxVMError.swapFailed(
                "new rootfs does not exist at \(newRootfsURL.path)"
            )
        }
        // Idempotency guard: if the VM is already stopped, just boot. This
        // covers the corner case where the caller polled `isRunning == false`
        // between deciding to swap and calling here.
        if status == .running {
            BiscuitsLog.vm.info("LinuxVM swapRootfs: stopping current VM before swap")
            await shutdown()
        }
        // After shutdown(), status should be .stopped. If it's stuck (e.g.
        // a wedged poweroff), `shutdown()` already forced .stopped, so the
        // boot guard below will accept.
        guard status == .stopped || status == .error else {
            throw LinuxVMError.swapFailed(
                "VM stuck in state \(status.rawValue) after shutdown — refusing to swap"
            )
        }
        // The boot guard rejects `.error` as `.alreadyFailed`, so if we got
        // here from an error state we need to manually clear it. `.stopped`
        // is the only state `boot()` accepts.
        if status == .error {
            status = .stopped
            errorMessage = nil
        }
        BiscuitsLog.vm.info(
            "LinuxVM swapRootfs: booting against new rootfs at \(newRootfsURL.path, privacy: .public)"
        )
        let result = try await boot(rootfsOverride: newRootfsURL)
        guard result == .newlyBooted else {
            throw LinuxVMError.swapFailed(
                "boot after swap did not result in newlyBooted (got \(result))"
            )
        }
        BiscuitsLog.vm.info("LinuxVM swapRootfs: complete")
    }

    var isRunning: Bool { status == .running }
}

enum LinuxVMError: LocalizedError {
    case missingBootImages
    case vmNotRunning
    case commandFailed(String)
    case timeout
    /// Phase 1 ships an arm64-only Alpine image. Surface a clean error on
    /// Intel rather than letting VZ throw a generic "Internal Virtualization
    /// error" when the EFI loader fails to recognise `bootaa64.efi`.
    case unsupportedArchitecture
    /// `VZVirtualMachine.isSupported == false` — the host either lacks the
    /// virtualization entitlement, is running inside a restricting sandbox,
    /// or is genuinely unsupported.
    case virtualizationUnavailable
    /// Boot wall-clock timer (90s) expired before `boot()` resolved. Surfaced
    /// from `bootInBackground`'s timeout race.
    case bootTimedOut
    /// `setupGuestEnvironment`'s post-boot smoke test failed. The detail
    /// string explains the most likely cause (kernel cmdline or initramfs
    /// init-script issue) so the next maintainer can debug without reading
    /// this file first.
    case smokeTestFailed(String)
    /// The virtio-fs `/workspace` mount step in `setupGuestEnvironment` failed
    /// (Phase 2b). Detail string carries the guest-side stderr from the failing
    /// step so the chat-pill error message has a concrete debugging hook.
    /// Common causes: the virtiofs kernel module is unavailable in the guest,
    /// the tag set in `VZVirtioFileSystemDeviceConfiguration` doesn't match
    /// the `mount -t virtiofs <tag>` command, or the post-mount `ls` returned
    /// non-zero (mount succeeded but the directory isn't readable).
    case workspaceMountFailed(String)
    /// `swapRootfs(to:)` could not complete the swap. Detail string carries
    /// the specific failure (missing rootfs file, wedged shutdown, boot
    /// rejection, etc.).
    case swapFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingBootImages: return "Linux boot images not found."
        case .vmNotRunning: return "Linux VM is not running."
        case .commandFailed(let msg): return "Command failed: \(msg)"
        case .timeout: return "Command timed out."
        case .unsupportedArchitecture:
            return "Phase 1 of the Linux VM requires an Apple Silicon Mac. Intel Macs are not currently supported."
        case .virtualizationUnavailable:
            return "Apple's Virtualization framework reports it is not available on this machine. Confirm the app has the com.apple.security.virtualization entitlement and is running outside a restricted sandbox."
        case .bootTimedOut:
            return "Linux VM boot exceeded the 90s wall-clock budget."
        case .smokeTestFailed(let detail):
            return "Linux VM boot started but the agent shell never responded over the serial console. Detail: \(detail)"
        case .workspaceMountFailed(let detail):
            return "workspace mount failed: \(detail)"
        case .swapFailed(let detail):
            return "rootfs swap failed: \(detail)"
        }
    }
}

