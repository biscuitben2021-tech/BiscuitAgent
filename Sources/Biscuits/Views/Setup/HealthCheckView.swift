import SwiftUI

/// First-run health check screen. Shows system readiness before user starts working.
/// Displays provider, auth, model, VM, apps, storage, and permissions status.
struct HealthCheckView: View {
    @ObservedObject var healthCheck: HealthCheckService
    @EnvironmentObject var settingsStore: BiscuitsSettingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var hasRun = false

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            VStack(spacing: 8) {
                Image(systemName: "stethoscope")
                    .font(.system(size: 36))
                    .foregroundColor(accentGold)

                Text("System Health Check")
                    .font(.title2.bold())

                Text("Checking everything is ready for your AI workspace")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 24)
            .padding(.bottom, 16)

            Divider()

            // Results
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(HealthCheckService.HealthCheck.Category.allCases, id: \.rawValue) { cat in
                        let catChecks = healthCheck.checks.filter { $0.category == cat }
                        if !catChecks.isEmpty {
                            categorySection(cat, checks: catChecks)
                        }
                    }
                }
                .padding()
            }

            Divider()

            // Footer
            HStack(spacing: 12) {
                if !healthCheck.checks.isEmpty {
                    Button("Copy Report") {
                        let report = healthCheck.debugReport()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                }

                Spacer()

                if healthCheck.isRunning {
                    ProgressView()
                        .controlSize(.small)
                } else if !hasRun {
                    Button("Run Check") {
                        hasRun = true
                        Task { await healthCheck.runAll() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accentGold)
                } else {
                    let failCount = healthCheck.checks.filter { $0.status == .fail }.count

                    Button("Re-check") {
                        Task { await healthCheck.runAll() }
                    }
                    .buttonStyle(.bordered)

                    Button(failCount > 0 ? "Continue Anyway" : "Continue") {
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(failCount > 0 ? .orange : accentGold)
                }
            }
            .padding()
        }
        .frame(width: 520, height: 560)
        .task {
            if !hasRun {
                hasRun = true
                await healthCheck.runAll()
            }
        }
    }

    // MARK: - Category Section

    @ViewBuilder
    private func categorySection(_ cat: HealthCheckService.HealthCheck.Category, checks: [HealthCheckService.HealthCheck]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(categoryTitle(cat))
                .font(.caption)
                .foregroundColor(.secondary)
                .textCase(.uppercase)
                .padding(.top, 8)

            ForEach(checks) { check in
                checkRow(check)
            }
        }
    }

    @ViewBuilder
    private func checkRow(_ check: HealthCheckService.HealthCheck) -> some View {
        HStack(spacing: 10) {
            statusIcon(check.status)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(check.label)
                    .font(.system(size: 13, weight: .medium))
                Text(check.detail)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }

            Spacer()

            if let fix = check.fix, check.status == .fail {
                fixButton(fix)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(check.status == .fail ? Color.red.opacity(0.06) : Color.clear)
        .cornerRadius(6)
    }

    @ViewBuilder
    private func statusIcon(_ status: HealthCheckService.HealthCheck.Status) -> some View {
        switch status {
        case .pass:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .fail:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        case .warn:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
        case .running:
            ProgressView()
                .controlSize(.small)
        case .skipped:
            Image(systemName: "minus.circle")
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private func fixButton(_ fix: HealthCheckService.HealthCheck.Fix) -> some View {
        switch fix {
        case .editConfig, .switchProvider, .openSettings:
            Button("Settings") {
                // Post notification for settings
                NotificationCenter.default.post(name: .init("OpenSettings"), object: nil)
            }
            .font(.caption)
            .buttonStyle(.bordered)
        case .installAssets:
            // BUG FIX (MEDIUM): the previous "Install" button was a silent
            // no-op TODO — the user clicked, nothing happened, no feedback.
            // VM-asset download isn't implemented yet; disable the button
            // and use a tooltip to explain so users know to use the
            // out-of-band install instructions in the docs.
            Button("Install") {}
                .disabled(true)
                .help("VM asset download isn't implemented yet. Install assets manually using the instructions in the Settings → Health docs.")
                .font(.caption)
                .buttonStyle(.bordered)
        case .retryBoot:
            Button("Retry") {
                Task { await healthCheck.runAll() }
            }
            .font(.caption)
            .buttonStyle(.bordered)
        case .enableApp(let appID):
            Button("Enable") {
                if !settingsStore.settings.enabledAppIDs.contains(appID) {
                    settingsStore.settings.enabledAppIDs.append(appID)
                    settingsStore.save()
                }
            }
            .font(.caption)
            .buttonStyle(.bordered)
        }
    }

    private func categoryTitle(_ cat: HealthCheckService.HealthCheck.Category) -> String {
        switch cat {
        case .provider: return "Provider"
        case .auth: return "Authentication"
        case .model: return "Model"
        case .vm: return "Virtual Machine"
        case .apps: return "Apps & Plugins"
        case .storage: return "Storage"
        case .permissions: return "Permissions"
        }
    }
}
