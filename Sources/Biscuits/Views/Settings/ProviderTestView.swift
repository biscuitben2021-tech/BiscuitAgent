import SwiftUI

/// Provider capability tester. Tests endpoint, credentials, model, completion, and tool use.
/// Shown as a sheet from Settings.
struct ProviderTestView: View {
    @ObservedObject var healthCheck: HealthCheckService
    @Environment(\.dismiss) private var dismiss

    @State private var results: [HealthCheckService.HealthCheck] = []
    @State private var isRunning = false

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Provider Test")
                        .font(.headline)
                    Text("Tests your AI provider end-to-end")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
            }
            .padding()

            Divider()

            // Test steps
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    testStep("Endpoint Reachable", id: "cap_endpoint",
                             icon: "network", detail: "Can we reach the API server?")
                    testStep("Credentials Valid", id: "cap_auth",
                             icon: "key", detail: "Are your API key or OAuth tokens accepted?")
                    testStep("Model Available", id: "cap_model",
                             icon: "cpu", detail: "Is the selected model accessible?")
                    testStep("Completion Works", id: "cap_completion",
                             icon: "text.bubble", detail: "Can the model generate a response?")
                    testStep("Tool Use Supported", id: "cap_tools",
                             icon: "hammer", detail: "Does the model support function calling?")
                }
                .padding()
            }

            Divider()

            // Actions
            HStack {
                if !results.isEmpty {
                    let passed = results.filter { $0.status == .pass }.count
                    let total = results.count
                    Text("\(passed)/\(total) passed")
                        .font(.caption)
                        .foregroundColor(passed == total ? .green : .orange)
                }

                Spacer()

                Button(action: runTest) {
                    if isRunning {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Testing...")
                        }
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                            Text(results.isEmpty ? "Run Test" : "Re-test")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(accentGold)
                .disabled(isRunning)
            }
            .padding()
        }
        .frame(width: 440, height: 420)
    }

    // MARK: - Test Step Row

    @ViewBuilder
    private func testStep(_ label: String, id: String, icon: String, detail: String) -> some View {
        let result = results.first { $0.id == id }

        HStack(spacing: 12) {
            // Icon
            ZStack {
                Circle()
                    .fill(statusBackground(result?.status))
                    .frame(width: 32, height: 32)
                if result?.status == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: statusSystemImage(result?.status, fallback: icon))
                        .font(.system(size: 14))
                        .foregroundColor(statusForeground(result?.status))
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                Text(result?.detail ?? detail)
                    .font(.system(size: 11))
                    .foregroundColor(result?.status == .fail ? .red : .secondary)
                    .lineLimit(2)
            }

            Spacer()
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 8)
        .background(result?.status == .fail ? Color.red.opacity(0.06) : Color.clear)
        .cornerRadius(6)
    }

    // MARK: - Actions

    private func runTest() {
        isRunning = true
        results = (0..<5).map { i in
            let ids = ["cap_endpoint", "cap_auth", "cap_model", "cap_completion", "cap_tools"]
            let labels = ["Endpoint", "Auth", "Model", "Completion", "Tools"]
            return HealthCheckService.HealthCheck(
                id: ids[i], category: .provider, label: labels[i], status: .running, detail: "Testing..."
            )
        }
        Task { @MainActor in
            // BUG FIX: explicitly hop to MainActor so @State writes happen
            // on the UI actor even if `testProviderCapabilities` returns
            // off-main from inside a nonisolated context.
            let outcome = await healthCheck.testProviderCapabilities()
            results = outcome
            isRunning = false
        }
    }

    // MARK: - Helpers

    private func statusBackground(_ status: HealthCheckService.HealthCheck.Status?) -> Color {
        guard let s = status else { return Color.secondary.opacity(0.1) }
        switch s {
        case .pass: return Color.green.opacity(0.15)
        case .fail: return Color.red.opacity(0.15)
        case .warn: return Color.orange.opacity(0.15)
        case .running: return Color.blue.opacity(0.1)
        case .skipped: return Color.secondary.opacity(0.1)
        }
    }

    private func statusForeground(_ status: HealthCheckService.HealthCheck.Status?) -> Color {
        guard let s = status else { return .secondary }
        switch s {
        case .pass: return .green
        case .fail: return .red
        case .warn: return .orange
        case .running: return .blue
        case .skipped: return .secondary
        }
    }

    private func statusSystemImage(_ status: HealthCheckService.HealthCheck.Status?, fallback: String) -> String {
        guard let s = status else { return fallback }
        switch s {
        case .pass: return "checkmark"
        case .fail: return "xmark"
        case .warn: return "exclamationmark"
        case .running: return fallback
        case .skipped: return "minus"
        }
    }
}
