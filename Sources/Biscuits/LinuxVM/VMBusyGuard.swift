// VMBusyGuard.swift — Tracks in-flight Linux VM commands so the rest of
// the app can answer "is the VM currently doing something the user would
// not want to lose?" without reaching into `LinuxVM`'s internals.
//
// Phase 6 of the LINUX_VM_GAPS.md plan (line 727: "Add guard for workspace
// folder switching while VM is busy"). The companion file is
// `Sources/Biscuits/Workspace/WorkspaceSwitchGuard.swift`, which calls
// into `isBusy` from the workspace-switch flow.
//
// Why a separate counter instead of polling `LinuxVM.status` or the
// internal `isExecutingCommand` flag in `LinuxVMHost`?
//   1. `status` is a coarse lifecycle state (.stopped / .starting /
//      .running / .stopping). It says nothing about whether a SPECIFIC
//      command is mid-flight.
//   2. `LinuxVM.isExecutingCommand` is `private` and the file owners
//      explicitly DO NOT want callers reaching into it (the queue is
//      serialized for a reason — marker-collision avoidance). Exposing
//      it would tempt callers to skip the queue.
//   3. A counter lets us serve callers other than `runCommand` — e.g.
//      future bulk transfers, snapshot operations, or warm-pool work
//      that doesn't go through `runCommand` but still wants to claim
//      "the VM is busy, don't yank the rug out".
//
// Wiring (caller pattern):
//
//     // From AgentOSBridge or any VM-bound tool path:
//     await VMState.current?.vmBusyGuard?.withBusy {
//         await linuxVM.runCommand("…")
//     }
//
// `withBusy` is `rethrows` so the closure can either throw or not — the
// counter is always restored via `defer` even if the closure throws.

import Foundation
import Combine

@MainActor
final class VMBusyGuard: ObservableObject {
    /// Number of in-flight VM commands (or VM-bound long-running tasks).
    /// `@Published` so SwiftUI overlays can show a busy spinner without
    /// polling.
    @Published private(set) var inFlightCount: Int = 0

    /// True iff at least one VM-bound command is mid-flight.
    var isBusy: Bool { inFlightCount > 0 }

    /// Increment the in-flight counter. Must be balanced with `end()`.
    /// Prefer the `withBusy(_:)` helper so the balance is automatic.
    func begin() {
        inFlightCount += 1
    }

    /// Decrement the in-flight counter. Clamped at zero so a buggy caller
    /// double-calling `end()` cannot push the count negative (which would
    /// flip `isBusy` to false while a sibling command was still running).
    func end() {
        inFlightCount = max(0, inFlightCount - 1)
    }

    /// Run `body` while the counter is incremented. The counter is
    /// restored via `defer` even if `body` throws. Use this in preference
    /// to manual `begin()` / `end()` pairs so the balance survives every
    /// early-return / throw path.
    ///
    /// Example:
    ///
    ///     let result = try await busyGuard.withBusy {
    ///         try await linuxVM.runCommand("ls /workspace")
    ///     }
    ///
    /// Naming note: the helper is `withBusy` rather than `wrap` or
    /// `track` so call sites read like English at the point of use
    /// (`withBusy { … }` ≈ "while busy, do this"). This matches the
    /// `WorkspaceHandle.withScope(...)` and `CredentialsLock.withUnlocked
    /// (...)` patterns already in the codebase.
    func withBusy<T>(_ body: () async throws -> T) async rethrows -> T {
        begin()
        defer { end() }
        return try await body()
    }
}
