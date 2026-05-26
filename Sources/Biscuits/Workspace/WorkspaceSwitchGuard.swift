// WorkspaceSwitchGuard.swift — Phase 6 (LINUX_VM_GAPS.md line 727):
// "Add guard for workspace folder switching while VM is busy."
//
// The actual workspace-switch flow lives in `AppCoordinator.adoptWorkspace
// (...)` (which mutates `settingsStore.settings.parentRootPath` and
// `workspaceRootPath`). The contract: BEFORE that mutation happens, the
// UI layer must ask `WorkspaceSwitchGuard.canSwitchNow(...)` and, if the
// answer is false, surface the message returned by `confirmationMessage
// (...)` to the user and only proceed on explicit confirmation.
//
// Why a separate file instead of inlining the check at the call site?
//   1. The check is testable in isolation — given a `VMBusyGuard` with N
//      in-flight commands, this file's behaviour is fully deterministic.
//      The caller's flow (alert presentation, settings mutation, parent-
//      root flip, VM restart) is hard to unit-test. Splitting the
//      decision from the action keeps the decision a one-liner.
//   2. The "switch while VM is busy" question reappears in at least two
//      flows we already have or will add: the wizard's "pick a different
//      workspace" CTA on the recovery screen, and the settings sheet's
//      "change workspace" button. Centralizing the check means both
//      flows ask the same question and produce the same wording.
//   3. Future work (Phase 7's snapshot/rollback) will add a third busy
//      kind — a snapshot operation that isn't a `runCommand` but is
//      VM-bound. Routing those through `VMBusyGuard.begin()` / `end()`
//      means `WorkspaceSwitchGuard` automatically picks them up
//      without any changes here.
//
// This file is intentionally NOT wired into AppCoordinator yet — that's a
// separate, larger UI edit (settings sheet copy + alert presentation).
// Shipping the guard API first means the UI edit lands as a 2-line
// diff against `AppCoordinator.adoptWorkspace` rather than tangled with
// the policy decision.

import Foundation

@MainActor
enum WorkspaceSwitchGuard {
    /// Returns true iff it is safe to switch the workspace right now.
    /// Currently driven by `VMBusyGuard.isBusy` — if no commands are
    /// in-flight, switching is safe.
    static func canSwitchNow(busyGuard: VMBusyGuard) -> Bool {
        !busyGuard.isBusy
    }

    /// Message to show the user in a "Confirm" alert when `canSwitchNow`
    /// returns false. Returns `nil` when no confirmation is needed (the
    /// VM isn't busy) so callers can use it as the alert-trigger:
    ///
    ///     if let message = WorkspaceSwitchGuard.confirmationMessage(
    ///         busyGuard: vmBusyGuard
    ///     ) {
    ///         present alert with `message`; on Confirm → switch.
    ///     } else {
    ///         switch immediately.
    ///     }
    static func confirmationMessage(busyGuard: VMBusyGuard) -> String? {
        guard busyGuard.isBusy else { return nil }
        let count = busyGuard.inFlightCount
        let plural = count == 1 ? "command" : "commands"
        return "The agent is currently running \(count) \(plural) inside its environment. " +
               "Switching workspaces will interrupt them. Continue?"
    }
}
