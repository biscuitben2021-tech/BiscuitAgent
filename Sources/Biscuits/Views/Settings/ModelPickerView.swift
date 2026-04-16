import SwiftUI

// MARK: - Model Picker View

/// Replaces the plain TextField for model name selection. For local providers
/// (LM Studio, Ollama), shows a Menu-based dropdown with API-discovered models,
/// local GGUF files, and a browse action. For cloud providers, renders a
/// standard TextField unchanged.

struct ModelPickerView: View {
    @ObservedObject var discoveryService: ModelDiscoveryService
    @Binding var modelName: String
    let provider: ModelProvider
    let baseURL: String

    @State private var showManualEntry = false

    var body: some View {
        if provider.isLocal {
            localModelPicker
        } else {
            TextField("Model Name", text: $modelName)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: - Local Model Picker

    @ViewBuilder
    private var localModelPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Menu {
                    apiModelsSection
                    Divider()
                    localFilesSection
                    Divider()
                    actionsSection
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: statusIcon)
                            .foregroundColor(statusColor)
                            .font(.system(size: 11))
                        Text(modelName.isEmpty ? "Select a model…" : modelName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color(nsColor: .controlBackgroundColor))
                    .cornerRadius(6)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize(horizontal: false, vertical: true)

                // Refresh button
                Button(action: { Task { await discoveryService.fetchModels(provider: provider, baseURL: resolvedBaseURL) } }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .disabled(discoveryService.apiModels.isLoading)
                .help("Refresh model list from \(provider.title)")
            }

            // Manual entry fallback
            if showManualEntry {
                HStack(spacing: 6) {
                    TextField("Type model name…", text: $modelName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    Button(action: { showManualEntry = false }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }

            // Status hint
            if case .error(let msg) = discoveryService.apiModels {
                Text(msg)
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
        .onAppear {
            Task {
                await discoveryService.refreshIfNeeded(provider: provider, baseURL: resolvedBaseURL)
                await discoveryService.scanLocalModelFiles()
            }
        }
        .onChange(of: provider) { _ in
            Task { await discoveryService.fetchModels(provider: provider, baseURL: resolvedBaseURL) }
        }
    }

    // MARK: - Menu Sections

    @ViewBuilder
    private var apiModelsSection: some View {
        Section {
            switch discoveryService.apiModels {
            case .idle, .loading:
                Label("Loading models…", systemImage: "hourglass")
                    .disabled(true)
            case .loaded(let models):
                if models.isEmpty {
                    Label("No models available", systemImage: "exclamationmark.triangle")
                        .disabled(true)
                } else {
                    ForEach(models) { model in
                        Button(action: { selectModel(model) }) {
                            HStack {
                                Text(model.id)
                                if model.id == modelName {
                                    Spacer()
                                    Image(systemName: "checkmark")
                                }
                                if let size = model.formattedSize {
                                    Spacer()
                                    Text(size).foregroundColor(.secondary)
                                }
                                if let params = model.parameterSize {
                                    Text("(\(params))").foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            case .error:
                Button(action: { Task { await discoveryService.fetchModels(provider: provider, baseURL: resolvedBaseURL) } }) {
                    Label("Retry", systemImage: "arrow.clockwise")
                }
            }
        } header: {
            Text("\(provider.title) Models")
        }
    }

    @ViewBuilder
    private var localFilesSection: some View {
        Section {
            let files = discoveryService.localFiles.models
            if files.isEmpty {
                Label("No GGUF files found", systemImage: "doc.questionmark")
                    .disabled(true)
            } else {
                ForEach(files.prefix(20)) { file in
                    Button(action: { selectFileModel(file) }) {
                        HStack {
                            Text(file.displayName)
                            if let size = file.formattedSize {
                                Spacer()
                                Text(size).foregroundColor(.secondary)
                            }
                        }
                    }
                }
                if files.count > 20 {
                    Text("… and \(files.count - 20) more")
                        .foregroundColor(.secondary)
                }
            }
        } header: {
            Text("Local Model Files")
        }
    }

    @ViewBuilder
    private var actionsSection: some View {
        Section {
            Button(action: browseForFile) {
                Label("Browse for Model File…", systemImage: "folder")
            }
            Button(action: { showManualEntry.toggle() }) {
                Label(showManualEntry ? "Hide Manual Entry" : "Enter Manually…", systemImage: "keyboard")
            }
        }
    }

    // MARK: - Actions

    private func selectModel(_ model: DiscoveredModel) {
        modelName = model.id
    }

    private func selectFileModel(_ model: DiscoveredModel) {
        // For local files, use the display name as the model identifier.
        // LM Studio can load models by filename from its model directory.
        modelName = model.displayName
    }

    private func browseForFile() {
        if let url = discoveryService.browseForModelFile() {
            modelName = url.deletingPathExtension().lastPathComponent
        }
    }

    // MARK: - Helpers

    private var resolvedBaseURL: String {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? provider.defaultBaseURL : trimmed
    }

    private var statusIcon: String {
        switch discoveryService.apiModels {
        case .idle: return "circle"
        case .loading: return "circle.dotted"
        case .loaded(let m): return m.isEmpty ? "exclamationmark.circle" : "checkmark.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var statusColor: Color {
        switch discoveryService.apiModels {
        case .idle: return .secondary
        case .loading: return .blue
        case .loaded(let m): return m.isEmpty ? .orange : .green
        case .error: return .orange
        }
    }
}
