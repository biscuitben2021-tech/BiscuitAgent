// LinuxVMSetupErrorView.swift — Phase 5 first-run UX failure modal for the
// bundled agent-environment (Alpine Linux VM) boot.
// Location: Sources/Biscuits/Views/Setup/
//
// Goal (LINUX_VM_GAPS.md Phase 5): when the bundled agent environment fails
// to start (rootfs copy fails, VM boot fails, smoke test fails, etc.) the
// user gets a clear, actionable modal sheet with three branches:
//   1. Retry — re-invoke the runtime expand + reboot.
//   2. Continue without — fall back to in-process AgentOSFilesystem mode
//      (flips `AgentOSBridge.vmMode = false`) and dismiss.
//   3. Report issue — copy the error payload to the clipboard so the user
//      can paste it into a bug report (no mailto launch — that would
//      require entitlements we don't currently hold for the AppKit URL
//      hand-off, and a copy-to-clipboard works in every environment).
//
// User-facing string discipline: this view never uses the words
// "Linux", "VM", "Alpine", "vmlinuz", or "rootfs". The user-facing label
// is "agent environment" / "agent runtime" only. Internal TYPE names
// (`LinuxVMBootState`, `LinuxVM`, `LinuxVMRuntime`) reference the Swift
// types and are invisible to the user.
//
// the project guardrails anti-pattern compliance:
//   - #2: no `.animation(value:)` on text. The view is shown via
//     `.sheet(isPresented:)` so SwiftUI owns the present/dismiss
//     transition.
//   - #5: the error payload (`reason`) is rendered inside a fixed-height
//     `ScrollView` with a hard character cap so an attacker- or
//     bug-generated megabyte error string can't blow up TextKit.
//   - #6: composed entirely of SwiftUI primitives — Image, Text,
//     ScrollView, Button, Divider. No third-party views, no animated
//     decorations, no `Canvas`.

import SwiftUI
import AppKit

@MainActor
struct LinuxVMSetupErrorView: View {
    /// Detailed failure reason captured from `LinuxVMBootState.failed(_)`.
    /// May contain multi-line content (the last 5 lines of the serial
    /// console buffer, plus the timeout / smoke-test message), so we
    /// render it inside a bounded scroll view rather than a free-flow
    /// `Text`.
    let reason: String

    /// Closure called when the user picks "Retry". `LinuxVMRuntime.retry()`
    /// is the canonical path (placeholder until Phase 1 / LinuxBootManager
    /// wires it). The parent presenter passes a closure that performs the
    /// retry and then dismisses the sheet if the retry kicks off cleanly.
    let onRetry: () -> Void

    /// Closure called when the user picks "Continue without". The parent
    /// presenter flips `AgentOSBridge.vmMode = false` (so file + shell ops
    /// stay in-process) and dismisses the sheet. Wrapped in a closure
    /// rather than a hardcoded reference so this view stays decoupled
    /// from `AppCoordinator` / `VMState` plumbing details.
    let onContinueWithout: () -> Void

    /// Closure called when the user dismisses the sheet entirely. By
    /// default the parent presenter binds `isPresented` and ignores this
    /// — it's exposed so future callers (e.g. a non-sheet inline use)
    /// can hook into the close action without re-implementing the
    /// button.
    let onDismiss: () -> Void

    /// Hard cap on the rendered reason payload — the project guardrails anti-pattern
    /// #5 protection. 4096 chars is comfortably larger than the
    /// "VM boot timed out after 90s\n\nLast serial output:\n…" augmented
    /// payload from `LinuxVMHost.augmentFailureWithBuffer`, but small
    /// enough that TextKit's measurement pass remains cheap even on
    /// a worst-case input.
    private static let reasonRenderCap = 4096

    /// Local copy-to-clipboard feedback. Flips `true` for ~1.5s after
    /// the user picks "Report issue" so the button copy changes from
    /// "Copy details" to "Copied!".
    @State private var didCopy: Bool = false

    /// Reason payload truncated to `reasonRenderCap`. We slice via
    /// `prefix(_:)` (returns a Substring) and check `count` on the
    /// bounded substring, so the cost is O(cap) regardless of the
    /// underlying string length.
    private var renderedReason: String {
        let bounded = reason.prefix(Self.reasonRenderCap + 1)
        if bounded.count > Self.reasonRenderCap {
            return String(bounded.dropLast()) + "\n\n[Truncated — use Copy details for full]"
        }
        return reason
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            Divider()
            reasonStrip
            Divider()
            actionFooter
        }
        .padding(24)
        .frame(width: 520)
        .frame(minHeight: 360)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Agent environment didn't start")
                    .font(.title3.bold())
                Text("We hit a snag setting things up. You can try again or continue without the sandboxed environment.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Reason strip

    private var reasonStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Details")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            ScrollView {
                // The bounded `renderedReason` is the only content here.
                // `.fixedSize(vertical: true)` is intentionally omitted —
                // the surrounding `ScrollView` provides bounded vertical
                // space, and unbounded text inside a ScrollView still
                // renders correctly because the ScrollView clips the
                // overflow.
                Text(renderedReason)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(AnthropicTheme.ink)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 130)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(.textBackgroundColor).opacity(0.5))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.secondary.opacity(0.2), lineWidth: 0.5)
            )
        }
    }

    // MARK: - Action footer

    private var actionFooter: some View {
        HStack(spacing: 10) {
            Button {
                copyDetailsToClipboard()
            } label: {
                Label(didCopy ? "Copied!" : "Copy details",
                      systemImage: didCopy ? "checkmark" : "doc.on.doc")
            }
            .controlSize(.regular)

            Spacer()

            Button("Continue without") {
                onContinueWithout()
            }
            .controlSize(.regular)
            .help("Skip the sandboxed agent environment. Files and shell commands will run directly inside the workspace folder.")

            Button {
                onRetry()
            } label: {
                Text("Retry")
                    .fontWeight(.semibold)
                    .padding(.horizontal, 6)
            }
            .controlSize(.regular)
            .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - Clipboard

    /// Copy the full reason payload (NOT the rendered/truncated one) to
    /// the system pasteboard so the user can paste it into a bug report.
    /// Flips the local `didCopy` flag for ~1.5s so the button label
    /// confirms the action. This is the "Report issue" branch — we
    /// deliberately use clipboard rather than a `mailto:` launch because
    /// the latter requires AppKit URL hand-off entitlements we don't
    /// hold inside the sandbox, and clipboard works in every environment.
    private func copyDetailsToClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(reason, forType: .string)
        didCopy = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            didCopy = false
        }
    }
}
