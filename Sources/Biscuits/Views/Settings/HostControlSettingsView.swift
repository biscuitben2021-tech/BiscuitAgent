import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Settings panel for the native macOS host-control bridge.
/// Lets the user inspect which apps Biscuits is currently allowed to drive,
/// add new approvals from the running-apps list, revoke individual entries,
/// or wipe everything with one click.
struct HostControlSettingsView: View {
    @ObservedObject var service: HostControlService

    @State private var isShowingAddSheet = false
    @State private var axGranted: Bool = false

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Description + AX permission row
            VStack(alignment: .leading, spacing: 6) {
                Text("Biscuits can read and drive your real macOS apps via the Accessibility API and AppleScript. You must approve each app before the agent can touch it. Approvals listed here persist across launches; session-only approvals (from in-app prompts) are not shown.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Image(systemName: axGranted ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                        .foregroundColor(axGranted ? .green : .orange)
                    Text(axGranted
                         ? "Accessibility permission granted"
                         : "Accessibility permission not granted")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    if !axGranted {
                        Button("Grant…") {
                            _ = service.ensureAXPermission(prompt: true)
                            // The grant dialog opens System Settings;
                            // re-check on next layout.
                            axGranted = service.ensureAXPermission(prompt: false)
                        }
                        .buttonStyle(.bordered)
                        .tint(accentGold)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
            }

            // Action buttons
            HStack(spacing: 8) {
                Button {
                    isShowingAddSheet = true
                } label: {
                    Label("Add app…", systemImage: "plus.circle")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .tint(accentGold)

                Button(role: .destructive) {
                    service.revokeAll()
                } label: {
                    Label("Revoke all", systemImage: "xmark.shield")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .disabled(service.persistentAllowedBundleIDs.isEmpty && service.allowedBundleIDs.isEmpty)

                Spacer()
            }

            // Allowlist
            if service.persistentAllowedBundleIDs.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 24))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text("No apps approved")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("Click Add app… to allow Biscuits to drive a specific Mac app, or wait for the in-app prompt the first time the agent reaches for one.")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.7))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.05)))
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(service.persistentAllowedBundleIDs).sorted(), id: \.self) { bid in
                        HostAllowlistRow(
                            bundleID: bid,
                            displayName: displayName(for: bid),
                            onRevoke: { service.revoke(bid) }
                        )
                    }
                }
            }
        }
        .sheet(isPresented: $isShowingAddSheet) {
            HostControlAddAppSheet(service: service)
        }
        .onAppear {
            axGranted = service.ensureAXPermission(prompt: false)
        }
    }

    private func displayName(for bundleID: String) -> String {
        if bundleID == "applescript" { return "AppleScript (any target)" }
        #if canImport(AppKit)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path)
        }
        #endif
        return bundleID
    }
}

// MARK: - Allowlist row

private struct HostAllowlistRow: View {
    let bundleID: String
    let displayName: String
    let onRevoke: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            #if canImport(AppKit)
            if bundleID != "applescript",
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 22, height: 22)
            } else {
                Image(systemName: bundleID == "applescript" ? "applescript" : "app.dashed")
                    .font(.system(size: 16))
                    .foregroundColor(.secondary)
                    .frame(width: 22, height: 22)
            }
            #else
            Image(systemName: "app.dashed")
                .font(.system(size: 16))
                .foregroundColor(.secondary)
                .frame(width: 22, height: 22)
            #endif

            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.system(size: 13, weight: .medium))
                Text(bundleID)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            Spacer()

            Button {
                onRevoke()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("Revoke approval")
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.06)))
    }
}

// MARK: - Add-app sheet

private struct HostControlAddAppSheet: View {
    @ObservedObject var service: HostControlService
    @Environment(\.dismiss) private var dismiss

    @State private var manualBundleID: String = ""
    @State private var includeAppleScript: Bool = false

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Approve Mac apps")
                    .font(.title3.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .tint(accentGold)
            }

            Text("Pick from currently running apps, or paste a bundle identifier directly. Toggle AppleScript on to let the agent run scripts against any target (each app still prompts the OS for Automation permission separately).")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // AppleScript blanket approval
            HStack(spacing: 8) {
                Image(systemName: "applescript")
                    .frame(width: 22, height: 22)
                    .foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AppleScript execution")
                        .font(.system(size: 13, weight: .medium))
                    Text("Enables host_applescript")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { service.persistentAllowedBundleIDs.contains("applescript") },
                    set: { isOn in
                        if isOn { service.allowAlways("applescript") } else { service.revoke("applescript") }
                    }
                ))
                .labelsHidden()
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))

            Divider()

            // Manual entry
            VStack(alignment: .leading, spacing: 6) {
                Text("Add by bundle ID")
                    .font(.system(size: 12, weight: .medium))
                HStack {
                    TextField("com.apple.mail", text: $manualBundleID)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button("Add") {
                        let trimmed = manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        service.allowAlways(trimmed)
                        manualBundleID = ""
                    }
                    .buttonStyle(.bordered)
                    .disabled(manualBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Divider()

            // Running apps list
            Text("Running apps")
                .font(.system(size: 12, weight: .medium))

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(service.listApps(), id: \.bundleID) { app in
                        RunningAppRow(
                            app: app,
                            isApproved: service.persistentAllowedBundleIDs.contains(app.bundleID),
                            onToggle: { isOn in
                                if isOn { service.allowAlways(app.bundleID) }
                                else { service.revoke(app.bundleID) }
                            }
                        )
                    }
                }
            }
            .frame(maxHeight: 280)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.05)))
        }
        .padding(20)
        .frame(width: 480)
    }
}

private struct RunningAppRow: View {
    let app: HostApp
    let isApproved: Bool
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            #if canImport(AppKit)
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: "app")
                    .frame(width: 20, height: 20)
                    .foregroundColor(.secondary)
            }
            #else
            Image(systemName: "app").frame(width: 20, height: 20)
            #endif

            VStack(alignment: .leading, spacing: 1) {
                Text(app.name)
                    .font(.system(size: 12, weight: .medium))
                Text(app.bundleID)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            Toggle("", isOn: Binding(get: { isApproved }, set: { onToggle($0) }))
                .labelsHidden()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
    }
}
