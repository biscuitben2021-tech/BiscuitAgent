// SSHHostsSettingsView.swift — SSH host-alias admin (Tier 2 §2.4).
// Location: Sources/Biscuits/v2/Views/Settings/
//
// Minimal admin UI for `BiscuitsSettings.sshHosts`. Lets the user add /
// remove host aliases that the agent's `ssh_*` tools can then target. No
// raw hostnames — only aliases — are accepted by the tool layer.

import SwiftUI

struct SSHHostsSettingsView: View {
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @Environment(\.dismiss) private var dismiss

    private let accentGold = Color(hex: "#C89B3C")

    // New-alias form state.
    @State private var newAlias: String = ""
    @State private var newHost: String = ""
    @State private var newPort: String = "22"
    @State private var newUser: String = ""
    @State private var newIdentityFile: String = ""
    @State private var addError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "terminal.fill")
                    .foregroundColor(accentGold)
                Text("SSH Hosts")
                    .font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(accentGold)
            }
            .padding()

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Pre-registered SSH aliases the agent's ssh_* tools can target. Raw hostnames are never accepted. Identity files must live inside your workspace.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    // Existing aliases list.
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Registered hosts")
                            .font(.headline)
                        if settingsStore.settings.sshHosts.isEmpty {
                            Text("No SSH hosts configured yet.")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(sortedAliases(), id: \.self) { alias in
                                if let cfg = settingsStore.settings.sshHosts[alias] {
                                    hostRow(alias: alias, cfg: cfg)
                                }
                            }
                        }
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

                    // Add new alias.
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Add a new host")
                            .font(.headline)
                        fieldRow(label: "Alias", placeholder: "e.g. prod-api", text: $newAlias)
                        fieldRow(label: "Host", placeholder: "e.g. api.example.com", text: $newHost)
                        fieldRow(label: "Port", placeholder: "22", text: $newPort)
                        fieldRow(label: "User", placeholder: "e.g. deploy", text: $newUser)
                        fieldRow(label: "Identity file",
                                 placeholder: "Workspace-relative (e.g. Credentials/ssh/id_ed25519)",
                                 text: $newIdentityFile)
                        if let err = addError {
                            Text(err)
                                .font(.system(size: 11))
                                .foregroundColor(.red)
                        }
                        HStack {
                            Spacer()
                            Button("Add", action: addAlias)
                                .buttonStyle(.borderedProminent)
                                .tint(accentGold)
                                .disabled(newAlias.trimmedBiscuitsValue.isEmpty
                                          || newHost.trimmedBiscuitsValue.isEmpty
                                          || newUser.trimmedBiscuitsValue.isEmpty)
                        }
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                }
                .padding()
            }
        }
        .frame(minWidth: 500, minHeight: 500)
    }

    // MARK: - Subviews

    @ViewBuilder
    private func hostRow(alias: String, cfg: SSHHostConfig) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(alias)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                Text("\(cfg.user)@\(cfg.host):\(cfg.port)")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Text("key: \(cfg.identityFile)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary.opacity(0.8))
            }
            Spacer()
            Button(role: .destructive) {
                removeAlias(alias)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
    }

    @ViewBuilder
    private func fieldRow(label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
        }
    }

    // MARK: - Actions

    private func sortedAliases() -> [String] {
        settingsStore.settings.sshHosts.keys.sorted()
    }

    private func addAlias() {
        addError = nil
        let alias = newAlias.trimmedBiscuitsValue.lowercased()
        guard SSHTool.isValidHostAlias(alias) else {
            addError = "Alias must match ^[a-z0-9_-]{1,32}$."
            return
        }
        guard settingsStore.settings.sshHosts[alias] == nil else {
            addError = "Alias '\(alias)' already exists."
            return
        }
        let host = newHost.trimmedBiscuitsValue
        let user = newUser.trimmedBiscuitsValue
        let idFile = newIdentityFile.trimmedBiscuitsValue
        // BUG FIX: silently coercing invalid port strings to 22 hid typos.
        // Treat empty as default 22, but reject any non-numeric input.
        let portStr = newPort.trimmedBiscuitsValue
        let port: Int
        if portStr.isEmpty {
            port = 22
        } else if let parsed = Int(portStr) {
            port = parsed
        } else {
            addError = "Port must be a number between 1 and 65535."
            return
        }
        guard (1...65535).contains(port) else {
            addError = "Port must be 1-65535."
            return
        }
        guard !host.isEmpty, !user.isEmpty, !idFile.isEmpty else {
            addError = "Host / user / identity file are required."
            return
        }
        let cfg = SSHHostConfig(host: host, port: port, user: user, identityFile: idFile)
        settingsStore.settings.sshHosts[alias] = cfg
        settingsStore.save()
        // Reset form.
        newAlias = ""; newHost = ""; newPort = "22"; newUser = ""; newIdentityFile = ""
    }

    private func removeAlias(_ alias: String) {
        settingsStore.settings.sshHosts.removeValue(forKey: alias)
        settingsStore.save()
    }
}
