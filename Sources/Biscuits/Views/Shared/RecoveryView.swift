import SwiftUI

/// Safe recovery UX. When something breaks, offers: retry, edit config, switch provider,
/// disable app/plugin, copy debug report. Used as a sheet or inline banner.
struct RecoveryView: View {
    let error: RecoveryError
    let onAction: (RecoveryAction) -> Void
    @Environment(\.dismiss) private var dismiss

    private let accentGold = Color(hex: "#C89B3C")

    var body: some View {
        VStack(spacing: 0) {
            // Header with error icon
            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.12))
                        .frame(width: 56, height: 56)
                    Image(systemName: error.systemImage)
                        .font(.system(size: 24))
                        .foregroundColor(.red)
                }

                Text(error.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)

                Text(error.message)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
            }
            .padding(.top, 24)
            .padding(.horizontal, 24)

            // Error detail (collapsible)
            // BUG FIX (the project guardrails anti-pattern #5): `error.rawDetail` is built
            // from arbitrary Error descriptions and can carry multi-KB
            // stack traces / response bodies. Even though the ScrollView
            // height-clips at 80pt, TextKit still measures the intrinsic
            // size of the inner Text, which stalls on long strings.
            // Cap rendered text; full value remains in `error.rawDetail`
            // and is included in any "Copy Debug Report" output.
            if let detail = error.rawDetail {
                DisclosureGroup("Error Details") {
                    ScrollView {
                        Text(Self.capForRender(detail))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 80)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(4)
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .padding(.horizontal, 24)
                .padding(.top, 12)
            }

            Spacer()

            // Recovery actions
            VStack(spacing: 8) {
                ForEach(error.availableActions, id: \.self) { action in
                    actionButton(action)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
        // BUG FIX: `min(400, …)` clamped the sheet to AT MOST 400pt, so when
        // many recovery actions were present the buttons at the bottom were cut
        // off (content needed more than 400pt but height was capped to it).
        // Use `max(400, …)` so 400pt is the FLOOR and the sheet grows as the
        // computed content height requires.
        .frame(width: 380, height: max(400, CGFloat(200 + error.availableActions.count * 44 + (error.rawDetail != nil ? 100 : 0))))
    }

    /// the project guardrails anti-pattern #5: cap external strings before rendering.
    fileprivate static func capForRender(_ s: String) -> String {
        let cap = 8_192
        if s.count <= cap { return s }
        return String(s.prefix(cap)) + "\n\n[Truncated — use 'Copy Debug Report' for full text]"
    }

    @ViewBuilder
    private func actionButton(_ action: RecoveryAction) -> some View {
        if action == .retry {
            Button(action: { onAction(action); dismiss() }) {
                HStack(spacing: 8) {
                    Image(systemName: action.systemImage)
                        .frame(width: 16)
                    Text(action.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(accentGold)
            .frame(maxWidth: .infinity)
        } else {
            Button(action: { onAction(action); dismiss() }) {
                HStack(spacing: 8) {
                    Image(systemName: action.systemImage)
                        .frame(width: 16)
                    Text(action.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 8)
                .padding(.horizontal, 12)
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Recovery Types

/// Describes an error with recovery options.
struct RecoveryError: Identifiable {
    let id = UUID()
    let kind: Kind
    let title: String
    let message: String
    let rawDetail: String?
    let availableActions: [RecoveryAction]

    var systemImage: String {
        switch kind {
        case .providerError: return "exclamationmark.icloud"
        case .authError: return "lock.slash"
        case .modelError: return "cpu.fill"
        case .toolError: return "hammer.fill"
        case .vmError: return "desktopcomputer.trianglebadge.exclamationmark"
        case .networkError: return "wifi.slash"
        case .pluginError: return "puzzlepiece.extension"
        case .storageError: return "externaldrive.badge.exclamationmark"
        case .unknown: return "exclamationmark.triangle"
        }
    }

    enum Kind { case providerError, authError, modelError, toolError, vmError, networkError, pluginError, storageError, unknown }

    /// Factory: create from an AssistantServiceError or any Error
    static func from(_ error: Error, context: String = "") -> RecoveryError {
        let msg = error.localizedDescription
        let detail = "\(context)\n\(error)"

        if msg.contains("401") || msg.contains("403") || msg.contains("Unauthorized") || msg.contains("API key") {
            return RecoveryError(
                kind: .authError,
                title: "Authentication Failed",
                message: "Your API key or OAuth token was rejected. Check your credentials in Settings.",
                rawDetail: detail,
                availableActions: [.retry, .editConfig, .switchProvider, .copyDebugReport]
            )
        }
        if msg.contains("404") || msg.contains("not found") || msg.contains("model") {
            return RecoveryError(
                kind: .modelError,
                title: "Model Not Available",
                message: "The selected model couldn't be reached. It may be deprecated or your plan may not include it.",
                rawDetail: detail,
                availableActions: [.retry, .editConfig, .switchProvider, .copyDebugReport]
            )
        }
        if msg.contains("timeout") || msg.contains("network") || msg.contains("NSURLError") || msg.contains("Could not connect") {
            return RecoveryError(
                kind: .networkError,
                title: "Connection Failed",
                message: "Couldn't reach the API server. Check your internet connection and base URL.",
                rawDetail: detail,
                availableActions: [.retry, .editConfig, .copyDebugReport]
            )
        }
        if msg.contains("429") || msg.contains("rate") {
            return RecoveryError(
                kind: .providerError,
                title: "Rate Limited",
                message: "Too many requests. Wait a moment and try again.",
                rawDetail: detail,
                availableActions: [.retry, .copyDebugReport]
            )
        }
        if msg.contains("VM") || msg.contains("boot") || msg.contains("Linux") {
            return RecoveryError(
                kind: .vmError,
                title: "VM Error",
                message: "The Linux virtual machine encountered an error.",
                rawDetail: detail,
                availableActions: [.retry, .restartVM, .copyDebugReport]
            )
        }
        if msg.contains("plugin") || msg.contains("MCP") || msg.contains("mcp") {
            return RecoveryError(
                kind: .pluginError,
                title: "Plugin Error",
                message: "An MCP plugin failed. You can retry or disable it.",
                rawDetail: detail,
                availableActions: [.retry, .disablePlugin, .copyDebugReport]
            )
        }

        // Generic fallback
        return RecoveryError(
            kind: .unknown,
            title: "Something Went Wrong",
            message: msg,
            rawDetail: detail,
            availableActions: [.retry, .editConfig, .copyDebugReport]
        )
    }
}

/// Actions the user can take to recover.
enum RecoveryAction: Hashable {
    case retry
    case editConfig
    case switchProvider
    case disablePlugin
    case restartVM
    case copyDebugReport
    case openSettings

    var label: String {
        switch self {
        case .retry: return "Try Again"
        case .editConfig: return "Edit Configuration"
        case .switchProvider: return "Switch Provider"
        case .disablePlugin: return "Disable Plugin"
        case .restartVM: return "Restart VM"
        case .copyDebugReport: return "Copy Debug Report"
        case .openSettings: return "Open Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .retry: return "arrow.clockwise"
        case .editConfig: return "gear"
        case .switchProvider: return "arrow.triangle.swap"
        case .disablePlugin: return "xmark.circle"
        case .restartVM: return "arrow.clockwise.circle"
        case .copyDebugReport: return "doc.on.clipboard"
        case .openSettings: return "gearshape"
        }
    }
}

// MARK: - Inline Recovery Banner (for embedding in other views)

/// A compact error banner with recovery actions. Use this inline instead of the sheet version.
struct RecoveryBannerView: View {
    let error: RecoveryError
    let onAction: (RecoveryAction) -> Void
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: error.systemImage)
                    .foregroundColor(.red)

                VStack(alignment: .leading, spacing: 1) {
                    Text(error.title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(error.message)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }

                Spacer()

                // Primary action (retry)
                if error.availableActions.contains(.retry) {
                    Button("Retry") { onAction(.retry) }
                        .font(.caption)
                        .buttonStyle(.borderedProminent)
                        .tint(Color(hex: "#C89B3C"))
                        .controlSize(.small)
                }

                // More actions
                Menu {
                    ForEach(error.availableActions.filter { $0 != .retry }, id: \.self) { action in
                        Button(action.label) { onAction(action) }
                    }
                    if error.rawDetail != nil {
                        Divider()
                        Button("Show Details") { showDetail.toggle() }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .menuStyle(.borderlessButton)
            }

            if showDetail, let detail = error.rawDetail {
                // BUG FIX (anti-pattern #5): cap raw detail rendering.
                Text(RecoveryView.capForRender(detail))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.red.opacity(0.06))
        .cornerRadius(8)
    }
}
