// LinuxVMSetupBanner.swift — Phase 5 first-run UX toast for the bundled
// agent-environment (Alpine Linux VM) boot.
// Location: Sources/Biscuits/Views/Setup/
//
// Goal (LINUX_VM_GAPS.md Phase 5): VM setup is silent + invisible by
// default. This banner exists only to give the user a small dismissible
// "we're getting things ready" toast for the 2–5 seconds of boot, and to
// auto-dismiss as soon as boot resolves. Any kind of failure is handed off
// to `LinuxVMSetupErrorView` — this banner intentionally does NOT render
// inline errors so it stays out of the way during the happy path.
//
// User-facing string discipline: this view never uses the words
// "Linux", "VM", "Alpine", "vmlinuz", or "rootfs". The user-facing label
// is "agent environment" / "agent runtime" only. The TYPE NAMES in this
// file still contain "LinuxVM" because they refer to the internal Swift
// types (`LinuxVMBootState`, etc.) — those identifiers are invisible to
// the user.
//
// VMState wiring: the banner accepts a `VMState?` directly rather than
// using `@EnvironmentObject`. This matters because the first-run wizard
// is mounted at `BiscuitsApp.body` BEFORE the standard environment-
// object chain attaches (that chain only applies to `MainAppView` when
// a workspace is adopted). Passing the state in explicitly lets the
// banner be reachable from the wizard without requiring environment
// plumbing changes elsewhere. When `nil`, the banner renders nothing —
// the same as `.idle`.
//
// the project guardrails anti-pattern compliance:
//   - #2: no `.animation(value:)` on any text that streams. The only
//     animation is the implicit fade-in/out on the parent `if`-gated
//     mount-site, driven by SwiftUI's default transition.
//   - #3: no `TimelineView` and no `Canvas`. The `ProgressView` is the
//     single animated element; SwiftUI runs that for us.
//   - #5: no unbounded `Text`. The status string is a fixed-length
//     constant per state.
//   - #6: composed of SwiftUI primitives only (Image, Text, ProgressView,
//     RoundedRectangle background, Button).
//   - #7: explicit `.frame(maxWidth: .infinity)` is NOT used — this view
//     is INTENDED to size to its content so it floats as a toast rather
//     than filling the parent.

import SwiftUI
import Combine

/// Toast-style banner that surfaces the bundled agent-environment boot
/// progress during first launch (or any launch where the runtime is still
/// initialising). Observes `VMState.linuxVMBootState` and:
///   - `.idle`: renders nothing (no toast).
///   - `.booting`: renders "Preparing your agent's environment…" /
///     "Almost ready…" depending on whether the boot has been going long
///     enough to have likely finished the expand step.
///   - `.ready`: renders briefly, then auto-dismisses after a short dwell.
///   - `.failed(_)`: renders nothing (the failure path is owned by
///     `LinuxVMSetupErrorView`, which the parent presents as a sheet).
@MainActor
struct LinuxVMSetupBanner: View {
    /// Explicit reference to the VM-state observable. Optional because
    /// the first-run wizard may mount before the coordinator's state
    /// chain attaches to the view tree. When `nil`, the banner is
    /// inert (renders `EmptyView()`).
    @ObservedObject private var vmState: SafeVMState

    /// Public initializer accepting an optional `VMState`. The wrapper
    /// type is internal; `nil` collapses into a stub that always reports
    /// `.idle` so SwiftUI redraws are minimal.
    init(vmState: VMState? = nil) {
        self.vmState = SafeVMState(underlying: vmState)
    }

    /// Minimum dwell time after we observe `.ready` before the banner
    /// vanishes. Matches the parent `VMState.pillMinimumDwellSeconds`
    /// minimum-dwell rule — even a sub-second "I never saw the toast"
    /// boot still surfaces the message long enough for the user to
    /// register that something happened.
    private static let readyDwellSeconds: TimeInterval = 1.5

    /// Soft threshold past which the booting copy switches from
    /// "Preparing your agent's environment…" to "Almost ready…". The
    /// exact value is cosmetic — picked so a typical 5-15s boot shows
    /// "Almost ready…" for the second half of its dwell, giving the
    /// user a sense of progress without exposing the boot mechanics.
    private static let almostReadyThresholdSeconds: TimeInterval = 4.0

    /// Wall-clock instant the banner first observed `.ready`. Drives the
    /// post-ready auto-dismiss timer. `nil` until the first transition
    /// to `.ready` during this session.
    @State private var readyObservedAt: Date?

    /// When `true`, the post-ready dwell has elapsed and the banner
    /// should not render anything regardless of state. We deliberately
    /// keep this state-local rather than re-using the parent's pill
    /// timing helpers — the banner has different lifetime semantics
    /// (one-shot during first-run setup) than the persistent chat pill.
    @State private var dismissedAfterReady: Bool = false

    /// Wall-clock instant the banner first observed `.booting`. Used to
    /// decide between "Preparing…" and "Almost ready…" without needing
    /// a `TimelineView` or per-frame redraw.
    @State private var bootingStartedAt: Date?

    /// Re-evaluated on every state flip; controls the parent mount-site.
    private var shouldRender: Bool {
        if dismissedAfterReady { return false }
        switch vmState.bootState {
        case .idle:
            // Idle is the pre-boot quiescent state — nothing to surface yet.
            return false
        case .booting:
            return true
        case .ready:
            // Render briefly after ready, then auto-dismiss. The Task in
            // `.onChange` flips `dismissedAfterReady` once the dwell
            // window elapses.
            return readyObservedAt != nil
        case .failed:
            // Failure is handed off to `LinuxVMSetupErrorView`. The banner
            // gets out of the way so the error sheet has full focus.
            return false
        }
    }

    var body: some View {
        if shouldRender {
            // Outer container so the rendered content has a stable
            // top-anchor for the parent overlay — keeps the toast pinned
            // near the wizard's header rather than floating to the centre.
            content
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(AnthropicTheme.accent.opacity(0.35), lineWidth: 0.8)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 6, y: 2)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .onAppear {
                    if case .booting = vmState.bootState,
                       bootingStartedAt == nil {
                        bootingStartedAt = Date()
                    }
                    if case .ready = vmState.bootState,
                       readyObservedAt == nil {
                        readyObservedAt = Date()
                        scheduleAutoDismiss()
                    }
                }
                .onChange(of: vmState.bootState) { newValue in
                    handleStateChange(newValue)
                }
        }
    }

    /// Inner content — chosen to be three SwiftUI primitives in line with
    /// the project guardrails anti-pattern #6 ("If you removed every decorative child
    /// view, would the remaining SwiftUI primitives still render the
    /// screen meaningfully?"). Yes — Image / Text / Text would still
    /// communicate the toast even with the wash and stroke stripped.
    @ViewBuilder
    private var content: some View {
        HStack(spacing: 10) {
            switch vmState.bootState {
            case .booting:
                ProgressView()
                    .controlSize(.small)
                    .tint(AnthropicTheme.accent)
                Text(bootingCopy)
                    .font(AnthropicTheme.sans(13, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                    .lineLimit(1)
            case .ready:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(AnthropicTheme.accent)
                    .font(.system(size: 13))
                Text("Agent environment ready")
                    .font(AnthropicTheme.sans(13, weight: .semibold))
                    .foregroundColor(AnthropicTheme.ink)
                    .lineLimit(1)
            case .idle, .failed:
                // Unreachable — `shouldRender` gates these out before
                // `content` is evaluated. Return an `EmptyView` so the
                // switch is exhaustive without a layout side-effect.
                EmptyView()
            }
        }
    }

    /// Booting-state copy. We surface a second-stage string after the
    /// soft threshold so the user perceives progress without us having
    /// to expose the underlying boot phases (kernel boot → smoke test →
    /// virtio-fs mount). Both strings deliberately avoid the words
    /// "Linux", "VM", "Alpine".
    private var bootingCopy: String {
        if let started = bootingStartedAt,
           Date().timeIntervalSince(started) >= Self.almostReadyThresholdSeconds {
            return "Almost ready…"
        }
        return "Preparing your agent's environment…"
    }

    /// Apply a state transition by updating local timestamps and
    /// scheduling the auto-dismiss timer when appropriate.
    private func handleStateChange(_ newValue: LinuxVMBootState) {
        switch newValue {
        case .booting:
            if bootingStartedAt == nil {
                bootingStartedAt = Date()
            }
            // Booting reasserts the "still working" state. Cancel any
            // previous post-ready dismissal so a `.booting → .ready →
            // .booting` flip (e.g. a reboot during setup) re-displays
            // the toast correctly.
            readyObservedAt = nil
            dismissedAfterReady = false
        case .ready:
            if readyObservedAt == nil {
                readyObservedAt = Date()
                scheduleAutoDismiss()
            }
        case .idle, .failed:
            // No-op: `shouldRender` already hides the banner for these
            // states. Auto-dismiss is unnecessary because the parent
            // mount-site removes us from the view tree.
            break
        }
    }

    /// Fire a one-shot Task that flips `dismissedAfterReady` after the
    /// minimum dwell window. We use `Task` (not `Timer`) so the closure
    /// runs on the MainActor without an explicit `RunLoop.add` call, and
    /// so cancellation happens naturally if the view unmounts.
    private func scheduleAutoDismiss() {
        let dwellNs = UInt64(Self.readyDwellSeconds * 1_000_000_000)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: dwellNs)
            // Only auto-dismiss if we're still in `.ready` — a flip back
            // to `.booting` between schedule + fire should NOT silently
            // collapse the banner.
            if case .ready = vmState.bootState {
                dismissedAfterReady = true
            }
        }
    }
}

// MARK: - SafeVMState (nil-tolerant wrapper)
//
// Internal-only wrapper that gives the banner a stable `ObservableObject`
// to bind against even when the caller passes `nil`. When `underlying` is
// nil, `bootState` is hard-coded to `.idle` so the banner stays inert. When
// it's non-nil, every `objectWillChange` from the underlying `VMState`
// flows through this wrapper so SwiftUI redraws the banner on each
// `linuxVMBootState` transition.
//
// We use this pattern rather than `Optional<VMState>` directly because
// SwiftUI's `@ObservedObject` requires a concrete `ObservableObject`
// reference at all times — making the state-binding optional would force
// every render path through an `if let`, complicating the View body.
@MainActor
final class SafeVMState: ObservableObject {
    private let underlying: VMState?
    private var cancellable: AnyCancellable?

    var bootState: LinuxVMBootState {
        underlying?.linuxVMBootState ?? .idle
    }

    init(underlying: VMState?) {
        self.underlying = underlying
        // Forward the underlying's objectWillChange so SwiftUI redraws
        // the banner whenever `linuxVMBootState` flips. Stored as an
        // `AnyCancellable` so the subscription tears down when this
        // wrapper deinits — no leak.
        if let underlying {
            self.cancellable = underlying.objectWillChange
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
        }
    }
}

// MARK: - LinuxVMRuntime
//
// The runtime coordinator lives in its own file at
// `Sources/Biscuits/LinuxVM/LinuxVMRuntime.swift`. The placeholder
// struct that previously sat at the bottom of this file was extracted
// + reimplemented (2026-05-20) — `expandIfNeeded()` now pre-allocates
// the Phase 7 overlay disk via `LinuxVMOverlayDisk.ensureOverlayDisk(...)`
// so the first agent-side rootfs write doesn't pay the `dd`-allocation
// cost mid-conversation. See the new file's header comment for the
// rationale and concurrency model.
