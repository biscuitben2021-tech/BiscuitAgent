import SwiftUI

// MARK: - Preview Side Chat
//
// Right-hand chat panel inside the Preview app. Shares the active
// conversation with the main `ChatView` — sends typed here land in
// `chatVM.activeConversation` so the main chat shows them too. Cursor-style:
// you're previewing what the agent built, you ask a question right next to
// what you're looking at, the agent picks it up.
//
// Surfaces:
//   * Live message list (`ChatMessageRow`) keyed off `chatVM.currentMessages`.
//   * Input bar with text field, send button, screenshot button.
//   * When the user grabs a screenshot of the preview area, it stages as an
//     attachment (mirrors the main chat's attachment flow) and is passed
//     to the agent on the next send.

struct PreviewSideChatView: View {
    @ObservedObject var chatVM: ChatViewModel
    @ObservedObject var vmState: VMState
    /// Workspace files URL — needed to copy a screenshot into
    /// `<workspace>/Files/Chat/<convID>/`. Nil before workspace adoption,
    /// in which case the screenshot button is disabled.
    var workspaceFilesURL: URL?
    /// Callback the side chat fires when the user clicks the screenshot
    /// icon — `PreviewAppView` flips into "drag a region" mode so the
    /// next mouse-drag becomes a marquee selection over the preview pane.
    /// When the marquee finishes, the parent feeds the PNG bytes back
    /// through the `incomingScreenshot` prop below.
    var onRequestRegionCapture: () -> Void
    /// Pending screenshot bytes pushed in by the parent after a region
    /// capture finishes. Triggers `attachPendingScreenshot(...)` via
    /// `.onChange` — keeps the side chat as a pure value-type view and
    /// avoids method-call gymnastics across the SwiftUI boundary.
    var incomingScreenshot: Data?
    /// Called once the side chat consumes `incomingScreenshot`, so the
    /// parent can clear its state and arm a fresh capture later.
    var onConsumedScreenshot: () -> Void

    @State private var inputText: String = ""
    @State private var pendingScreenshotURL: URL?
    @State private var pendingScreenshotPreview: NSImage?
    /// True when the user clicks the pen icon — surfaces a focused text
    /// field next to the screenshot thumbnail so the user can annotate
    /// with a question. Auto-sends on Enter or focus-loss.
    @State private var annotationActive: Bool = false
    @FocusState private var inputFocused: Bool
    @FocusState private var annotationFocused: Bool

    private var messages: [AssistantMessage] {
        chatVM.currentMessages
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            messageList
            Divider()
            inputBar
        }
        .background(Color(.windowBackgroundColor))
        .frame(minWidth: 280, idealWidth: 340, maxWidth: 480)
        .onChange(of: incomingScreenshot) { newValue in
            guard let data = newValue else { return }
            attachPendingScreenshot(pngData: data)
            onConsumedScreenshot()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "bubble.left.and.bubble.right.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.accentColor)
            Text("Chat")
                .font(.system(size: 12, weight: .semibold))
            if let conv = chatVM.activeConversation {
                Text("·  \(conv.title.prefix(40))")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            if chatVM.isProcessing {
                HStack(spacing: 4) {
                    ProgressView().scaleEffect(0.5)
                    Text("Thinking…")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.controlBackgroundColor).opacity(0.6))
    }

    // MARK: - Message list

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if messages.isEmpty {
                        emptyState
                            .padding(.top, 40)
                    } else {
                        ForEach(messages) { message in
                            ChatMessageRow(
                                message: message,
                                assistantName: chatVM.assistantName,
                                agentStatus: vmState.session.agentState.status,
                                hideToolDetails: true
                            )
                            .id(message.id)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .onChange(of: messages.count) { _ in
                if let last = messages.last {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onAppear {
                if let last = messages.last {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "bubble.left.and.text.bubble.right")
                .font(.system(size: 28))
                .foregroundColor(.secondary.opacity(0.5))
            Text("No messages yet")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.secondary)
            Text("Ask a question about what you're previewing.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Input bar

    private var inputBar: some View {
        VStack(spacing: 6) {
            if let preview = pendingScreenshotPreview {
                screenshotChip(preview: preview)
            }
            HStack(spacing: 6) {
                Button {
                    onRequestRegionCapture()
                } label: {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(workspaceFilesURL == nil ? .secondary.opacity(0.5) : .accentColor)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.secondary.opacity(0.10))
                        )
                }
                .buttonStyle(.plain)
                .disabled(workspaceFilesURL == nil)
                .help(workspaceFilesURL == nil
                      ? "Workspace not adopted — set one in Settings to enable screenshots"
                      : "Drag a region of the preview to attach a screenshot")

                TextField("Ask about what you're previewing…", text: $inputText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .focused($inputFocused)
                    .lineLimit(1...4)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(.textBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.5)
                    )
                    .onSubmit { sendMessage() }

                Button {
                    sendMessage()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(canSend ? .accentColor : .secondary.opacity(0.5))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: [.command])
                .help("Send (⌘↵)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(.controlBackgroundColor).opacity(0.4))
    }

    /// Thumbnail + pen-annotation row that surfaces above the input bar
    /// while a screenshot is staged. Tapping the pen swaps the row's
    /// secondary label for an inline TextField; pressing Enter or
    /// blurring the field triggers `sendMessage()` so the user's
    /// annotation + screenshot land on the agent in one shot.
    private func screenshotChip(preview: NSImage) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: preview)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 56, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.secondary.opacity(0.3), lineWidth: 0.5)
                )
            if annotationActive {
                TextField("Type a question and press Enter…", text: $inputText)
                    .textFieldStyle(.plain)
                    .focused($annotationFocused)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color(.textBackgroundColor))
                    )
                    .onSubmit { sendMessage() }
                    .onChange(of: annotationFocused) { focused in
                        // Enter clears focus AND submits via onSubmit; an
                        // explicit click-out (focus-loss without Enter)
                        // also auto-sends per the user's requested flow.
                        // Guard with a small delay so onSubmit's send
                        // doesn't double-fire after the focus drop.
                        if !focused, !inputText.trimmedBiscuitsValue.isEmpty {
                            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) {
                                if !inputText.trimmedBiscuitsValue.isEmpty {
                                    sendMessage()
                                }
                            }
                        }
                    }
            } else {
                Text("Screenshot ready · tap pen to annotate")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    annotationActive = true
                    DispatchQueue.main.async { annotationFocused = true }
                } label: {
                    Image(systemName: "pencil.tip")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.accentColor)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color.accentColor.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
                .help("Annotate this screenshot with a question")
            }
            Button(role: .cancel) {
                discardPendingScreenshot()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Discard screenshot")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.accentColor.opacity(0.06))
        )
        .padding(.horizontal, 8)
    }

    // MARK: - Send / cancel

    private var canSend: Bool {
        let hasText = !inputText.trimmedBiscuitsValue.isEmpty
        let hasShot = pendingScreenshotURL != nil
        return (hasText || hasShot) && !chatVM.isProcessing
    }

    private func sendMessage() {
        let text = inputText.trimmedBiscuitsValue
        // No text + no screenshot = nothing to send.
        if text.isEmpty && pendingScreenshotURL == nil { return }
        // Build the prompt. If a screenshot is staged, prepend the same
        // "I attached a file" note pattern the main chat uses so the
        // agent knows where the PNG lives. We use the workspace-relative
        // path so files_read can pick it up.
        var composed = text.isEmpty ? "Take a look at this screenshot." : text
        if let url = pendingScreenshotURL,
           let filesURL = workspaceFilesURL {
            guard let rel = workspaceVirtualFilesPath(for: url, filesDirectory: filesURL) else {
                BiscuitsLog.vm.error("PreviewSideChatView.sendMessage: screenshot path is outside Files directory: \(url.path, privacy: .public)")
                return
            }
            composed = "[Attached screenshot — readable via files_read]\n- \(rel)\n\n" + composed
        }
        chatVM.inputText = composed
        chatVM.send()
        // Reset local state. chatVM.send() already cleared chatVM.inputText.
        inputText = ""
        pendingScreenshotURL = nil
        pendingScreenshotPreview = nil
        annotationActive = false
    }

    private func discardPendingScreenshot() {
        // Best-effort delete of the staged file so we don't leave orphaned
        // bytes in the workspace if the user changes their mind. Failures
        // are silent — the file is small (< 1MB typical) and lives under
        // the agent's regular cleanup paths.
        if let url = pendingScreenshotURL {
            try? FileManager.default.removeItem(at: url)
        }
        pendingScreenshotURL = nil
        pendingScreenshotPreview = nil
        annotationActive = false
    }

    // MARK: - External hooks

    /// Called by `PreviewAppView` after the user finishes their region
    /// drag. The PNG bytes are written to
    /// `<workspace>/Files/Chat/<convID>/screenshot-<n>.png` so the agent
    /// can read it back via `files_read`. Sets the pending preview so the
    /// thumbnail row renders, and auto-focuses the annotation field so
    /// the user can type their question without an extra click.
    func attachPendingScreenshot(pngData: Data) {
        guard let filesURL = workspaceFilesURL else { return }
        let convID = chatVM.activeConversation?.id.uuidString ?? UUID().uuidString
        let chatDir = filesURL.appendingPathComponent("Chat", isDirectory: true)
            .appendingPathComponent(convID, isDirectory: true)
        let workspaceRoot = workspaceRootURL(forFilesDirectory: filesURL)
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = chatDir.appendingPathComponent("preview-screenshot-\(stamp).png")
        do {
            try WorkspaceSafeWriter.write(
                pngData,
                to: dest,
                workspaceRoot: workspaceRoot,
                permissions: 0o600
            )
        } catch {
            BiscuitsLog.vm.error("attachPendingScreenshot: write failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        pendingScreenshotURL = dest
        if let img = NSImage(data: pngData) {
            pendingScreenshotPreview = img
        }
        // Auto-pop the annotation field — the user wants a frictionless
        // "screenshot, type, send" loop, not "screenshot, click pen, type,
        // hit enter".
        annotationActive = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            annotationFocused = true
        }
    }

    private func workspaceRootURL(forFilesDirectory filesURL: URL) -> URL {
        let files = filesURL.standardizedFileURL
        let parent = files.deletingLastPathComponent()
        if files.lastPathComponent.lowercased() == "files",
           parent.lastPathComponent == ".biscuits" {
            return parent.deletingLastPathComponent()
        }
        return parent
    }

    private func workspaceVirtualFilesPath(for url: URL, filesDirectory: URL) -> String? {
        let filePath = url.standardizedFileURL.path
        let filesPath = filesDirectory.standardizedFileURL.path
        guard filePath == filesPath || filePath.hasPrefix(filesPath + "/") else {
            return nil
        }
        let suffix = String(filePath.dropFirst(filesPath.count))
        return "/Files" + suffix
    }
}
