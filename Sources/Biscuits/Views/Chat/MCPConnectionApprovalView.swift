import SwiftUI

/// Native macOS approval dialog shown when the agent requests an MCP service connection.
/// Displays the service info, agent's reason, credential fields, and Allow/Deny buttons.
struct MCPConnectionApprovalView: View {
    let service: MCPServiceEntry
    let reason: String
    let onResult: (MCPApprovalResult) -> Void

    @State private var credentials: [String: String] = [:]
    @State private var isConnecting = false
    @State private var selectedEmailProvider: EmailProviderPreset = .gmail
    @Environment(\.dismiss) private var dismiss

    private var isEmailService: Bool { service.id == "email" }
    private let accentGold = DesignSystem.accent

    var body: some View {
        VStack(spacing: 0) {
            // Header
            VStack(spacing: 10) {
                Image(systemName: service.systemImage)
                    .font(.system(size: 36))
                    .foregroundColor(accentGold)

                Text("Connect to \(service.name)")
                    .font(.headline)

                Text(service.summary)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 24)
            .padding(.horizontal, 24)

            // Agent reason
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "brain.head.profile")
                    .foregroundColor(.secondary)
                    .font(.caption)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Agent's reason")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .textCase(.uppercase)
                    // BUG FIX (the project guardrails UI anti-pattern #5): `reason` is an
                    // LLM-authored string with no upstream cap. Inside the
                    // fixed-width 400pt sheet a multi-paragraph reason would
                    // wrap to many lines and push the sheet's content past
                    // its fixed `.frame(height:)` below. Cap at 1 KB and
                    // limit to 6 visible lines.
                    let reasonCap = 1_024
                    let rendered: String = reason.count <= reasonCap
                        ? reason
                        : String(reason.prefix(reasonCap)) + "…"
                    Text(rendered)
                        .font(.callout)
                        .lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(nsColor: .controlBackgroundColor))
            .cornerRadius(8)
            .padding(.horizontal, 24)
            .padding(.top, 16)

            // Credential fields
            if isEmailService {
                emailCredentialFields
            } else if service.authRequirement == .apiKey && !service.envVarKeys.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Credentials")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textCase(.uppercase)

                    ForEach(service.envVarKeys, id: \.self) { key in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(humanReadableKeyName(key))
                                .font(.caption)
                                .foregroundColor(.secondary)
                            SecureField("Enter \(humanReadableKeyName(key))", text: binding(for: key))
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
            } else if service.authRequirement == .oauth {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .foregroundColor(.secondary)
                    Text("You'll be redirected to sign in with \(service.name)")
                        .font(.callout)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 24)
                .padding(.top, 16)
            }

            // Permission summary
            HStack(spacing: 6) {
                Image(systemName: "shield.checkered")
                    .foregroundColor(.secondary)
                    .font(.caption)
                Text("Read-only tools auto-approve. Write tools will ask before executing.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 16)

            Spacer()

            // Buttons
            HStack(spacing: 12) {
                Button("Deny") {
                    onResult(.denied)
                    dismiss()
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .keyboardShortcut(.escape)

                Spacer()

                Button(action: approve) {
                    if isConnecting {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.horizontal, 8)
                    } else {
                        Text("Allow")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accentGold)
                .disabled(isConnecting || !credentialsValid)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
            .padding(.top, 12)
        }
        .frame(width: 400, height: isEmailService ? 520 : 380)
        .onAppear(perform: loadExistingCredentials)
    }

    // MARK: - Email Fields

    @ViewBuilder
    private var emailCredentialFields: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Email Account")
                .font(.caption)
                .foregroundColor(.secondary)
                .textCase(.uppercase)

            // Provider picker
            Picker("Provider", selection: $selectedEmailProvider) {
                ForEach(EmailProviderPreset.allCases) { preset in
                    Text(preset.displayName).tag(preset)
                }
            }
            .labelsHidden()
            .onChange(of: selectedEmailProvider) { _ in
                credentials["EMAIL_PROVIDER"] = selectedEmailProvider.rawValue
            }

            // Email address
            VStack(alignment: .leading, spacing: 4) {
                Text("Email Address")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("you@example.com", text: binding(for: "EMAIL_ADDRESS"))
                    .textFieldStyle(.roundedBorder)
            }

            // Password
            VStack(alignment: .leading, spacing: 4) {
                Text("Password / App Password")
                    .font(.caption)
                    .foregroundColor(.secondary)
                SecureField("Enter password", text: binding(for: "EMAIL_PASSWORD"))
                    .textFieldStyle(.roundedBorder)
            }

            // Hint
            Text(selectedEmailProvider.hint)
                .font(.system(size: 11))
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)

            // Custom IMAP/SMTP fields
            if selectedEmailProvider == .custom {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("IMAP Host")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("imap.example.com", text: binding(for: "IMAP_HOST"))
                            .textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SMTP Host")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("smtp.example.com", text: binding(for: "SMTP_HOST"))
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
    }

    // MARK: - Actions

    private func approve() {
        isConnecting = true
        if isEmailService {
            credentials["EMAIL_PROVIDER"] = selectedEmailProvider.rawValue
        }
        onResult(.approved(credentials: credentials))
        dismiss()
    }

    // MARK: - Credential Helpers

    private var credentialsValid: Bool {
        if service.authRequirement == .none { return true }
        if service.authRequirement == .oauth { return true }

        // Email has its own validation
        if isEmailService {
            let email = (credentials["EMAIL_ADDRESS"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let password = (credentials["EMAIL_PASSWORD"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let emailValid = email.contains("@") && email.contains(".")
            if selectedEmailProvider == .custom {
                let imapHost = (credentials["IMAP_HOST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let smtpHost = (credentials["SMTP_HOST"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return emailValid && !password.isEmpty && !imapHost.isEmpty && !smtpHost.isEmpty
            }
            return emailValid && !password.isEmpty
        }

        // All API key fields must be non-empty
        return service.envVarKeys.allSatisfy { key in
            let val = credentials[key] ?? ""
            return !val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(
            get: { credentials[key] ?? "" },
            set: { credentials[key] = $0 }
        )
    }

    private func loadExistingCredentials() {
        for key in service.envVarKeys {
            if let existing = CredentialStore.shared.loadAPIKey(for: "plugin_\(service.id)_\(key)") {
                credentials[key] = existing
            }
        }
    }

    /// Convert env var names like "GITHUB_PERSONAL_ACCESS_TOKEN" to "Github Personal Access Token"
    private func humanReadableKeyName(_ key: String) -> String {
        key.split(separator: "_")
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            .joined(separator: " ")
    }
}
