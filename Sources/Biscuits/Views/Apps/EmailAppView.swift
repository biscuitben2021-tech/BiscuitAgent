import SwiftUI

struct EmailAppView: View {
    @EnvironmentObject var emailProvider: EmailToolProvider
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore

    @State private var emails: [EmailListItem] = []
    @State private var selectedEmail: EmailListItem?
    @State private var emailBody: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var currentFolder: String = "INBOX"
    @State private var folders: [String] = ["INBOX"]
    @State private var showCompose = false
    @State private var showSettings = false

    private let accentBlue = Color(hex: "#3B82F6")

    var body: some View {
        Group {
            if emailProvider.config.isConfigured {
                connectedView
            } else {
                connectPromptView
            }
        }
    }

    // MARK: - Connect Prompt

    private var connectPromptView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "envelope.badge.shield.half.filled")
                .font(.system(size: 48))
                .foregroundColor(accentBlue.opacity(0.4))

            Text("No Email Account Connected")
                .font(.title3.weight(.medium))

            Text("Connect your email account to read, search, and send emails right from here.")
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)

            Button(action: { showSettings = true }) {
                HStack(spacing: 6) {
                    Image(systemName: "gear")
                    Text("Open Settings")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(accentBlue)

            Text("Or ask the assistant: \"Connect my email\"")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.7))

            Spacer()
        }
        .onChange(of: showSettings) { open in
            if open {
                showSettings = false
                NotificationCenter.default.post(name: .init("OpenSettings"), object: nil)
            }
        }
    }

    // MARK: - Connected View

    private var connectedView: some View {
        HSplitView {
            // Sidebar: folders + email list
            VStack(spacing: 0) {
                // Toolbar
                HStack(spacing: 8) {
                    Menu {
                        ForEach(folders, id: \.self) { folder in
                            Button(folder) {
                                currentFolder = folder
                                Task { await loadEmails() }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.caption)
                            Text(currentFolder)
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8))
                        }
                    }
                    .menuStyle(.borderlessButton)

                    Spacer()

                    Button(action: { showCompose = true }) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                    .help("Compose")

                    Button(action: { Task { await loadEmails() } }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(.plain)
                    .help("Refresh")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                // Account info
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                    Text(emailProvider.config.username)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))

                Divider()

                // Email list
                if isLoading {
                    Spacer()
                    ProgressView("Loading...")
                        .font(.caption)
                    Spacer()
                } else if emails.isEmpty {
                    Spacer()
                    VStack(spacing: 8) {
                        Image(systemName: "tray")
                            .font(.title2)
                            .foregroundColor(.secondary.opacity(0.4))
                        Text("No emails")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                } else {
                    List(selection: $selectedEmail) {
                        ForEach(emails) { email in
                            emailRow(email)
                                .tag(email)
                        }
                    }
                    .listStyle(.plain)
                }

                if let error = errorMessage {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                        Text(error)
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                            .lineLimit(2)
                    }
                    .padding(6)
                }
            }
            .frame(minWidth: 240, idealWidth: 280, maxWidth: 360)

            // Detail pane
            if let selected = selectedEmail {
                emailDetailView(selected)
            } else {
                VStack {
                    Spacer()
                    Image(systemName: "envelope.open")
                        .font(.system(size: 36))
                        .foregroundColor(.secondary.opacity(0.2))
                    Text("Select an email to read")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .sheet(isPresented: $showCompose) {
            ComposeEmailView(emailProvider: emailProvider)
        }
        .onAppear {
            Task {
                await loadFolders()
                await loadEmails()
            }
        }
        .onChange(of: selectedEmail) { item in
            if let item = item {
                Task { await loadEmailBody(item) }
            }
        }
    }

    // MARK: - Email Row

    private func emailRow(_ email: EmailListItem) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(email.from)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text(email.date)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
            Text(email.subject)
                .font(.system(size: 11))
                .foregroundColor(.primary.opacity(0.85))
                .lineLimit(1)
            if let snippet = email.snippet {
                Text(snippet)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    // MARK: - Email Detail

    private func emailDetailView(_ email: EmailListItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            VStack(alignment: .leading, spacing: 6) {
                Text(email.subject)
                    .font(.system(size: 15, weight: .semibold))

                HStack(spacing: 4) {
                    Text("From:")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Text(email.from)
                        .font(.system(size: 11, weight: .medium))
                }

                HStack(spacing: 4) {
                    Text("Date:")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Text(email.date)
                        .font(.system(size: 11))
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Body
            //
            // BUG FIX (the project guardrails UI anti-pattern #5): email bodies — especially
            // HTML-to-text conversions of mailing-list digests or
            // marketing emails — can run to hundreds of KB. A single
            // unbounded `Text(body)` forces TextKit to measure the
            // whole string. Cap at 128 KB; `textSelection` still copies
            // whatever fits up to the cap, and the agent can re-fetch
            // the raw email if needed.
            if let body = emailBody {
                let emailBodyCap = 131_072
                let renderedBody: String = body.count <= emailBodyCap
                    ? body
                    : String(body.prefix(emailBodyCap)) + "\n\n[Email body truncated — \(body.count) chars total. Ask the agent to email_read with a section range for the full content.]"
                ScrollView {
                    Text(renderedBody)
                        .font(.system(size: 12))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            } else {
                VStack {
                    Spacer()
                    ProgressView()
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - Data Loading

    private func loadFolders() async {
        let call = ToolCall(name: "email_folders", arguments: [:])
        let result = await emailProvider.execute(call)
        if !result.isError {
            let parsed = result.content.components(separatedBy: "\n").filter { !$0.isEmpty }
            if !parsed.isEmpty {
                folders = parsed
            }
        }
    }

    private func loadEmails() async {
        isLoading = true
        errorMessage = nil
        emailBody = nil
        selectedEmail = nil

        let call = ToolCall(
            name: "email_list",
            arguments: [
                "folder": .string(currentFolder),
                "limit": .number(30)
            ]
        )
        let result = await emailProvider.execute(call)
        isLoading = false

        if result.isError {
            errorMessage = result.content
            emails = []
        } else {
            emails = EmailListItem.parse(from: result.content)
        }
    }

    private func loadEmailBody(_ email: EmailListItem) async {
        emailBody = nil
        let call = ToolCall(
            name: "email_read",
            arguments: [
                "messageSeq": .string(email.seq),
                "folder": .string(currentFolder)
            ]
        )
        let result = await emailProvider.execute(call)
        if !result.isError {
            emailBody = result.content.isEmpty ? "(empty)" : result.content
        } else {
            emailBody = "Error loading email: \(result.content)"
        }
    }
}

// MARK: - Email List Item Model

struct EmailListItem: Identifiable, Hashable {
    let id: String
    let seq: String
    let from: String
    let subject: String
    let date: String
    let snippet: String?

    /// Parse the raw text from email_list into structured items.
    /// Expects lines like: "SEQ: 1 | From: sender@example.com | Subject: Hello | Date: 2026-04-05"
    /// Falls back to splitting by double newlines and extracting key-value pairs.
    static func parse(from raw: String) -> [EmailListItem] {
        var items: [EmailListItem] = []

        // Try line-based parsing (pipe-separated fields)
        let blocks = raw.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        for (index, block) in blocks.enumerated() {
            let fields = parsePipeFields(block)
            let seq = fields["seq"] ?? fields["#"] ?? "\(index + 1)"
            let from = fields["from"] ?? fields["sender"] ?? "Unknown"
            let subject = fields["subject"] ?? fields["subj"] ?? "(no subject)"
            let date = fields["date"] ?? ""
            let snippet = fields["snippet"] ?? fields["preview"]

            items.append(EmailListItem(
                id: "\(seq)_\(index)",
                seq: seq,
                from: from,
                subject: subject,
                date: date,
                snippet: snippet
            ))
        }

        return items
    }

    private static func parsePipeFields(_ line: String) -> [String: String] {
        var result: [String: String] = [:]
        let parts = line.components(separatedBy: "|")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if let colonIndex = trimmed.firstIndex(of: ":") {
                let key = trimmed[trimmed.startIndex..<colonIndex].trimmingCharacters(in: .whitespaces).lowercased()
                let value = trimmed[trimmed.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
                result[key] = value
            }
        }
        return result
    }
}

// MARK: - Compose View

struct ComposeEmailView: View {
    let emailProvider: EmailToolProvider
    @Environment(\.dismiss) private var dismiss

    @State private var toAddress: String = ""
    @State private var ccAddress: String = ""
    @State private var subject: String = ""
    @State private var emailBody: String = ""
    @State private var isSending = false
    @State private var sendResult: String?

    private let accentBlue = Color(hex: "#3B82F6")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("New Email")
                    .font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
            }
            .padding()

            Divider()

            // Fields
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Text("To:")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 30, alignment: .trailing)
                    TextField("recipient@example.com", text: $toAddress)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    Text("CC:")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 30, alignment: .trailing)
                    TextField("Optional", text: $ccAddress)
                        .textFieldStyle(.roundedBorder)
                }

                HStack(spacing: 8) {
                    Text("Subj:")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .frame(width: 30, alignment: .trailing)
                    TextField("Subject", text: $subject)
                        .textFieldStyle(.roundedBorder)
                }
            }
            .padding(.horizontal)
            .padding(.top, 10)

            Divider()
                .padding(.top, 10)

            // Body
            TextEditor(text: $emailBody)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .padding(4)

            if let result = sendResult {
                HStack(spacing: 4) {
                    Image(systemName: result.contains("Error") ? "xmark.circle" : "checkmark.circle")
                        .foregroundColor(result.contains("Error") ? .red : .green)
                    Text(result)
                        .font(.system(size: 11))
                        .foregroundColor(result.contains("Error") ? .red : .green)
                }
                .padding(.horizontal)
                .padding(.bottom, 4)
            }

            Divider()

            // Send button
            HStack {
                Text("From: \(emailProvider.config.username)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button(action: sendEmail) {
                    HStack(spacing: 4) {
                        if isSending {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "paperplane.fill")
                        }
                        Text("Send")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accentBlue)
                .disabled(isSending || !canSend)
            }
            .padding()
        }
        .frame(width: 480, height: 420)
    }

    private var canSend: Bool {
        let to = toAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return to.contains("@") && to.contains(".") && !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func sendEmail() {
        isSending = true
        sendResult = nil

        // BUG FIX: previously this Task wrote to `@State` (`isSending`,
        // `sendResult`) and called `dismiss()` after an `await` without
        // hopping back to the main actor. SwiftUI requires UI state
        // mutation on the main actor; off-actor writes work today but
        // are undefined behaviour and trip strict-concurrency warnings.
        // Pin the whole task to the main actor so every mutation here
        // (including the post-sleep dismiss) is correctly isolated.
        Task { @MainActor in
            var args: [String: ToolValue] = [
                "to": .string(toAddress.trimmingCharacters(in: .whitespacesAndNewlines)),
                "subject": .string(subject.trimmingCharacters(in: .whitespacesAndNewlines)),
                "body": .string(emailBody)
            ]
            let cc = ccAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cc.isEmpty {
                args["cc"] = .string(cc)
            }

            let call = ToolCall(name: "email_send", arguments: args)
            let result = await emailProvider.execute(call)

            isSending = false
            if result.isError {
                sendResult = "Error: \(result.content)"
            } else {
                sendResult = result.content.isEmpty ? "Sent" : result.content
                // Auto-close after short delay
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                dismiss()
            }
        }
    }
}
