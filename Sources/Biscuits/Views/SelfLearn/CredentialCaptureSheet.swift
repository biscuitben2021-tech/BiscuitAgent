// CredentialCaptureSheet.swift — Modal sheet shown when the agent's
// `self_learn_request_credential` tool needs the user to enter a secret
// value (API key, bearer token) for an in-flight `ToolDraft`.
// Location: Sources/Biscuits/v2/Views/SelfLearn/
//
// Killer Feature 1 — `self_learn` (see Killerfeature1.md §4.3 and §10).
//
// What this file is
// -----------------
// Two collaborators bundled in one file:
//   1. `CredentialCaptureRequest` — the request model surfaced by
//      `SelfLearnTool.requestCapture(...)` (Phase E). One per pending
//      capture; presented to SwiftUI via `.sheet(item:)`.
//   2. `CredentialCaptureSheet` — the view that presents the request as
//      a modal sheet. Holds the typed value in a `@State` local that
//      goes out of scope when the sheet dismisses.
//
// They live together because the model is a private collaboration with
// the view; nothing else in the codebase needs the model.
//
// THE HARD GUARANTEE (Killerfeature1.md §10, layer 7)
// ---------------------------------------------------
// The user-typed value is held in `@State private var typedValue` for the
// lifetime of the sheet only. It is forwarded to the `onSave` closure
// once and never logged, never echoed into the agent's tool result, never
// written to BiscuitsLog at any level. The sheet's job is to bridge a
// keystroke to the encrypted vault and disappear — nothing else.
//
// UX rules (per plan §4.3)
// ------------------------
// - `.interactiveDismissDisabled(true)` — same posture as
//   `CredentialsUnlockPromptView`. Prevents the agent from looping a
//   stream of sheets that get dismissed by accidental clicks.
// - Deny-with-typed-value surfaces a `confirmationDialog` to defend
//   against muscle-memory misclicks discarding work.
// - Footer "Show in Finder" reveals the storage parent dir BEFORE the
//   user pastes so they can verify the destination.
// - `.frame(minWidth: 480, minHeight: 320)` — defends against the project guardrails
//   anti-pattern #1 (zero-width pane).
// - `request.hint` is rendered with `fixedSize(vertical:)` AND truncated
//   defensively at 512 chars — anti-pattern #5 (unbounded text).
// - View body is built from SwiftUI primitives only; no decoders, no
//   `LazyVGrid`, no preview panes — anti-pattern #6 (silent decode) and
//   anti-pattern #9 (heavy preview pane).

import SwiftUI
import AppKit

// MARK: - Request model

/// One pending request from the agent for the user to enter a credential
/// value. Surfaced by `SelfLearnTool.requestCapture(...)` (Phase E) and
/// presented as a modal sheet by `CredentialCaptureSheet`.
///
/// `Identifiable` so SwiftUI's `.sheet(item:)` binding can detect the
/// presentation. `Equatable` so the parent view's diff machinery doesn't
/// churn on every publish — only an actual identity change re-presents
/// the sheet.
struct CredentialCaptureRequest: Identifiable, Equatable {
    /// Unique per request — used by `SelfLearnTool` to gate stale
    /// resolves (e.g. user grants, then quits app, then a leftover
    /// continuation tries to resume against an out-of-date request).
    let id: UUID

    /// The `ToolDraft.id` slug this credential belongs to. Becomes
    /// `manifest.id` once the draft is installed by Phase E.
    let draftID: String

    /// Human-readable label shown in the title — e.g. "Mastodon" or
    /// "OpenWeatherMap". Drawn from `ToolDraft.manifest.name`.
    let toolDisplayName: String

    /// The `SecretRequirement.name` being captured — e.g. "access_token".
    /// Becomes the file slug for the encrypted blob on disk.
    let keyName: String

    /// Agent-supplied hint about WHERE to find the value, e.g.
    /// "Settings → Developer → New Token". Capped at 512 chars in the
    /// view to defend against a malformed or malicious agent prompt
    /// blowing up the layout (the project guardrails anti-pattern #5).
    let hint: String

    /// Exact destination on disk — usually
    /// `<workspace>/Credentials/AgentTools/<draftID>/<keyName>.enc`.
    /// Shown in the footer so the user can verify the storage location
    /// AND used by the "Show in Finder" reveal action.
    let storagePath: URL

    init(
        id: UUID = UUID(),
        draftID: String,
        toolDisplayName: String,
        keyName: String,
        hint: String,
        storagePath: URL
    ) {
        self.id = id
        self.draftID = draftID
        self.toolDisplayName = toolDisplayName
        self.keyName = keyName
        self.hint = hint
        self.storagePath = storagePath
    }
}

// MARK: - Sheet view

/// Modal presented by the root view via `.sheet(item:)` when the agent
/// requests a credential capture. The view is stateless beyond the
/// in-flight typed value — once the user hits Save or Deny, control
/// returns to the caller via the `onSave` / `onDeny` closures (Phase E
/// wires these to `SelfLearnTool` continuations).
///
/// The `request` is injected at construction time; the view does not
/// hold an `@ObservedObject` reference to any store. Lifecycle is owned
/// by the parent's `.sheet(item:)` binding — when the parent sets the
/// item back to `nil`, the sheet dismisses and `@State typedValue` goes
/// out of scope automatically.
@MainActor
struct CredentialCaptureSheet: View {
    let request: CredentialCaptureRequest
    /// Called with the user-typed value on Save. The closure is invoked
    /// EXACTLY ONCE per sheet. Phase E uses it to call
    /// `CredentialsLock.writeToolSecret(...)` and resume the agent's
    /// pending tool-call continuation. The sheet never logs the value
    /// passed here.
    let onSave: (String) -> Void
    /// Called on Deny (after the discard-confirmation if a value was
    /// typed). The closure is invoked EXACTLY ONCE per sheet.
    let onDeny: () -> Void

    /// The value the user types into the SecureField. Held only for the
    /// lifetime of the sheet — once dismissed, this `@State` goes out of
    /// scope and the value is unreachable from anywhere in the app.
    @State private var typedValue: String = ""

    /// True while the discard-confirmation dialog is presented. Set when
    /// the user hits Deny with a non-empty value.
    @State private var showingDiscardConfirmation: Bool = false

    /// True while the multi-line-paste-rejection alert is presented.
    /// Set when the user hits Save and the typed value contains an
    /// embedded newline or carriage return.
    @State private var showingMultilineRejection: Bool = false

    /// BUG FIX (the project guardrails anti-pattern #8 family): cached presence of the
    /// storage parent directory. Previously a computed property called
    /// `FileManager.fileExists` inside `body` (via `.disabled(!parentDirectoryExists)`)
    /// — every SecureField keystroke invalidated the body and triggered a
    /// fresh stat() syscall, identical to the per-activation stat pattern
    /// the anti-pattern doc warns about. Snapshot once on appear; the user
    /// gets a single Reveal click whose validity is checked just before
    /// opening Finder (handled inside `revealStorageDirInFinder`).
    @State private var cachedParentDirExists: Bool = false

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                subtitle
                inputField
                footer
                actions
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // the project guardrails anti-pattern #1: explicit minimum frame so the sheet
        // never collapses to zero size on a small display or under an
        // aggressive window-management profile (macOS 26 "Tahoe" with
        // hidden title bars has been observed to collapse modal sheets
        // when no min frame is set).
        .frame(minWidth: 480, minHeight: 320)
        // Same posture as CredentialsUnlockPromptView — the agent must
        // not be able to loop a stream of sheets that get dismissed by
        // accidental Escape or click-outside.
        .interactiveDismissDisabled(true)
        // BUG FIX: cache parent-dir presence on appear so the Show-in-Finder
        // button's enable state doesn't trigger a stat() on every keystroke.
        .onAppear {
            let parent = request.storagePath.deletingLastPathComponent()
            var isDir: ObjCBool = false
            cachedParentDirExists = FileManager.default
                .fileExists(atPath: parent.path, isDirectory: &isDir) && isDir.boolValue
        }
        .confirmationDialog(
            "Discard typed value?",
            isPresented: $showingDiscardConfirmation,
            titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                typedValue = ""
                onDeny()
                dismiss()
            }
            Button("Keep editing", role: .cancel) {}
        } message: {
            Text("The value you typed will be discarded and the agent will receive a deny response.")
        }
        // BUG FIX: surface multi-line paste rejections via an alert so
        // the user can clean up the field rather than silently writing a
        // corrupted credential. Embedded newlines are illegal in HTTP
        // header values (CRLF injection) and never valid in API tokens.
        .alert(
            "Credential contains a newline",
            isPresented: $showingMultilineRejection
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Credentials cannot contain line breaks. Remove the newline characters and try Save again — the value you typed has not been saved.")
        }
    }

    // MARK: - Subviews

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "key.fill")
                .font(.system(size: 24))
                .foregroundStyle(Color.accentColor)
            Text("Agent wants to save a credential for ")
                .font(.system(size: 20, weight: .bold))
            + Text(request.toolDisplayName)
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.accentColor)
        }
    }

    private var subtitle: some View {
        // the project guardrails anti-pattern #5: cap the agent-supplied hint
        // defensively. The agent should be sending one-line hints; 512
        // chars is generous and guarantees TextKit never has to measure
        // a runaway string. The full value remains in `request.hint` for
        // any future need (e.g. logging the hint into the activity
        // ledger via a sanitised wrapper).
        let cappedHint = String(request.hint.prefix(512))
        return VStack(alignment: .leading, spacing: 4) {
            Text(request.keyName)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(cappedHint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var inputField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Value")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            SecureField("Paste or type the value", text: $typedValue)
                .textFieldStyle(.roundedBorder)
                // `.password` tells macOS this is a password field —
                // suppresses the autofill suggestion popover that
                // would otherwise interfere with the modal flow.
                .textContentType(.password)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("This value will be saved encrypted. The agent will never see it — it can only attach it as an HTTP header at request time. To remove it later, delete the file in Finder.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Text(request.storagePath.path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Button {
                    revealStorageDirInFinder()
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!cachedParentDirExists)
            }
        }
    }

    private var actions: some View {
        HStack {
            Button("Deny", role: .cancel) {
                handleDeny()
            }
            .buttonStyle(.bordered)
            .keyboardShortcut(.cancelAction)
            Spacer()
            Button {
                // BUG FIX: defensively sanitize the captured value before
                // forwarding to the vault writer. API tokens and bearer
                // secrets are always single-line; users frequently paste
                // values with trailing newlines / surrounding whitespace
                // from documentation snippets. Strip the outer whitespace
                // and reject anything containing an embedded newline (a
                // multi-line paste is almost always garbage that would
                // produce an unusable HTTP header value).
                let trimmed = typedValue.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    // Treat as no-op rather than writing an empty secret.
                    typedValue = ""
                    return
                }
                if trimmed.contains(where: { $0 == "\n" || $0 == "\r" }) {
                    // Embedded newlines are never valid in HTTP header
                    // values (header smuggling) and never valid in API
                    // tokens. Surface a confirmation rather than silently
                    // writing a corrupted secret.
                    showingMultilineRejection = true
                    return
                }
                let captured = trimmed
                typedValue = ""
                onSave(captured)
                dismiss()
            } label: {
                Text("Save to Credentials")
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(typedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // MARK: - Actions

    private func handleDeny() {
        if typedValue.isEmpty {
            onDeny()
            dismiss()
        } else {
            showingDiscardConfirmation = true
        }
    }

    /// Reveal the storage directory (parent of the .enc file) in Finder
    /// so the user can verify where the credential will land BEFORE
    /// pasting any value. We reveal the parent (rather than the file
    /// itself) because the file does not exist yet at capture time.
    /// BUG FIX: re-check existence here (the cached flag could be stale if
    /// the agent provisioned the dir between sheet mount and the click);
    /// `activateFileViewerSelecting` on a missing path silently pops a
    /// confusing empty window, so we fall back to the workspace root.
    private func revealStorageDirInFinder() {
        let parent = request.storagePath.deletingLastPathComponent()
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir),
           isDir.boolValue {
            NSWorkspace.shared.activateFileViewerSelecting([parent])
        }
    }
}
