import Foundation
import os
#if canImport(AppKit)
import AppKit
#endif
import UniformTypeIdentifiers

// MARK: - Model Discovery Service

/// Discovers available models from local LLM providers (LM Studio, Ollama)
/// and scans the filesystem for downloaded GGUF model files. Drives the
/// model picker UI in settings and setup flows.

// MARK: - Types

/// A model discovered from a provider API or the local filesystem.
struct DiscoveredModel: Identifiable, Hashable {
    let id: String
    let displayName: String
    let source: Source
    let sizeBytes: UInt64?
    let parameterSize: String?
    let filePath: URL?

    enum Source: String {
        case lmStudioAPI
        case ollamaAPI
        case localFile
    }

    /// Human-readable file size (e.g. "4.3 GB").
    var formattedSize: String? {
        guard let bytes = sizeBytes else { return nil }
        let gb = Double(bytes) / 1_073_741_824
        if gb >= 1.0 {
            return String(format: "%.1f GB", gb)
        }
        let mb = Double(bytes) / 1_048_576
        return String(format: "%.0f MB", mb)
    }
}

/// Loading state for model discovery.
enum ModelDiscoveryState {
    case idle
    case loading
    case loaded([DiscoveredModel])
    case error(String)

    var models: [DiscoveredModel] {
        if case .loaded(let m) = self { return m }
        return []
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

// MARK: - Service

@MainActor
final class ModelDiscoveryService: ObservableObject {

    @Published var apiModels: ModelDiscoveryState = .idle
    @Published var localFiles: ModelDiscoveryState = .idle
    @Published private(set) var lastAPIRefresh: Date?
    @Published private(set) var lastFileRefresh: Date?

    private static let refreshDebounce: TimeInterval = 30

    // MARK: - API Model Discovery

    /// Fetch available models from the configured provider — both local providers
    /// (Ollama, LM Studio) and cloud providers (OpenAI, Anthropic, DeepSeek, Google
    /// Gemini, OpenRouter, Custom). Each provider has its own auth + endpoint shape.
    func fetchModels(provider: ModelProvider, baseURL: String, credential: String = "") async {
        // .none has nothing to discover.
        guard provider != .none else { return }
        guard !apiModels.isLoading else { return }

        // Reject empty base URL early so we never produce `https:///v1/models`-style URLs.
        let trimmed = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        guard !trimmed.isEmpty else {
            apiModels = .error("No base URL configured for \(provider.title)")
            return
        }

        apiModels = .loading

        do {
            let models: [DiscoveredModel]
            switch provider {
            case .ollama:
                models = try await fetchOllamaModels(baseURL: trimmed)
            case .lmStudio:
                models = try await fetchOpenAICompatibleModels(baseURL: trimmed, source: .lmStudioAPI, bearer: nil)
            case .openAI, .deepseek, .openRouter, .custom:
                let bearer = credential.trimmingCharacters(in: .whitespacesAndNewlines)
                models = try await fetchOpenAICompatibleModels(baseURL: trimmed, source: .lmStudioAPI, bearer: bearer.isEmpty ? nil : bearer)
            case .anthropic:
                models = try await fetchAnthropicModels(baseURL: trimmed, apiKey: credential.trimmingCharacters(in: .whitespacesAndNewlines))
            case .google:
                models = try await fetchGoogleModels(baseURL: trimmed, credential: credential.trimmingCharacters(in: .whitespacesAndNewlines))
            case .none:
                return
            }

            if models.isEmpty {
                let hint = provider.isLocal ? "start \(provider.title) and load a model" : "check your API key"
                apiModels = .error("No models available — \(hint)")
            } else {
                apiModels = .loaded(models)
            }
            lastAPIRefresh = Date()
        } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .timedOut {
            apiModels = .error("Cannot connect to \(provider.title) at \(trimmed)")
            BiscuitsLog.models.warning("Model discovery failed: \(provider.title) not reachable at \(trimmed)")
        } catch {
            apiModels = .error("Failed to fetch models: \(error.localizedDescription)")
            BiscuitsLog.models.error("Model discovery error: \(error.localizedDescription)")
        }
    }

    /// Debounced fetch — skips if last refresh was < 30s ago.
    func refreshIfNeeded(provider: ModelProvider, baseURL: String, credential: String = "") async {
        if let last = lastAPIRefresh, Date().timeIntervalSince(last) < Self.refreshDebounce {
            return
        }
        await fetchModels(provider: provider, baseURL: baseURL, credential: credential)
    }

    // MARK: - OpenAI-Compatible API (LM Studio, custom, OpenAI, DeepSeek, OpenRouter)

    /// GET /v1/models → {"data": [{"id": "model-name", ...}]}
    /// `bearer` is the API key for cloud providers; nil for local (LM Studio).
    private func fetchOpenAICompatibleModels(baseURL: String, source: DiscoveredModel.Source, bearer: String?) async throws -> [DiscoveredModel] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/v1/models") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        if let bearer, !bearer.isEmpty {
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            throw URLError(.badServerResponse)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArray = json["data"] as? [[String: Any]] else {
            return []
        }

        return dataArray.compactMap { entry -> DiscoveredModel? in
            guard let id = entry["id"] as? String else { return nil }
            return DiscoveredModel(
                id: id,
                displayName: id, // keep raw ID as display for clarity
                source: source,
                sizeBytes: nil,
                parameterSize: nil,
                filePath: nil
            )
        }.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    /// Anthropic: GET /v1/models with `x-api-key` + `anthropic-version` headers.
    /// Response: `{"data": [{"id": "claude-...", "display_name": "..."}], "has_more": false, ...}`
    private func fetchAnthropicModels(baseURL: String, apiKey: String) async throws -> [DiscoveredModel] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/v1/models") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        if !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataArray = json["data"] as? [[String: Any]] else {
            return []
        }
        return dataArray.compactMap { entry -> DiscoveredModel? in
            guard let id = entry["id"] as? String else { return nil }
            let display = (entry["display_name"] as? String) ?? id
            return DiscoveredModel(id: id, displayName: display, source: .lmStudioAPI, sizeBytes: nil, parameterSize: nil, filePath: nil)
        }.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    /// Google Gemini: GET /v1beta/models with `x-goog-api-key` (or Bearer for OAuth).
    /// Response: `{"models": [{"name": "models/gemini-2.0-flash", ...}]}`.
    /// The `models/` prefix must be stripped before storing as `resolvedModelName`.
    private func fetchGoogleModels(baseURL: String, credential: String) async throws -> [DiscoveredModel] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/v1beta/models") else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        if !credential.isEmpty {
            // If the credential looks like a JWT-ish bearer (starts with `ya29.` or contains a `.`),
            // assume OAuth; otherwise treat as a raw API key.
            if credential.hasPrefix("ya29.") || credential.contains(".") {
                request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(credential, forHTTPHeaderField: "x-goog-api-key")
            }
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            throw URLError(.badServerResponse)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = json["models"] as? [[String: Any]] else {
            return []
        }
        return arr.compactMap { entry -> DiscoveredModel? in
            guard let rawName = entry["name"] as? String else { return nil }
            // Strip `models/` prefix so the ID matches what we send in subsequent requests.
            let id = rawName.hasPrefix("models/") ? String(rawName.dropFirst("models/".count)) : rawName
            // Filter to models that actually support generateContent.
            if let methods = entry["supportedGenerationMethods"] as? [String],
               !methods.contains("generateContent") {
                return nil
            }
            let display = (entry["displayName"] as? String) ?? id
            return DiscoveredModel(id: id, displayName: display, source: .lmStudioAPI, sizeBytes: nil, parameterSize: nil, filePath: nil)
        }.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    // MARK: - Ollama API

    /// GET /api/tags → {"models": [{"name": "...", "size": N, "details": {"parameter_size": "8.0B"}}]}
    private func fetchOllamaModels(baseURL: String) async throws -> [DiscoveredModel] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/api/tags") else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResp = response as? HTTPURLResponse, (200..<300).contains(httpResp.statusCode) else {
            throw URLError(.badServerResponse)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let modelsArray = json["models"] as? [[String: Any]] else {
            return []
        }

        return modelsArray.compactMap { entry -> DiscoveredModel? in
            guard let name = entry["name"] as? String else { return nil }
            let size = entry["size"] as? UInt64
            let details = entry["details"] as? [String: Any]
            let paramSize = details?["parameter_size"] as? String
            return DiscoveredModel(
                id: name,
                displayName: name,
                source: .ollamaAPI,
                sizeBytes: size,
                parameterSize: paramSize,
                filePath: nil
            )
        }.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
    }

    // MARK: - Local File Scanning

    /// Scan common directories for .gguf model files.
    func scanLocalModelFiles() async {
        guard !localFiles.isLoading else { return }
        localFiles = .loading

        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        let searchDirs: [URL] = [
            homeDir.appendingPathComponent(".cache/lm-studio/models"),
            homeDir.appendingPathComponent("Library/Application Support/LM Studio/models"),
            homeDir.appendingPathComponent(".ollama/models"),
            homeDir.appendingPathComponent(".cache/huggingface/hub"),
        ]

        var found: [DiscoveredModel] = []
        let fm = FileManager.default
        let maxFiles = 500

        for dir in searchDirs {
            guard fm.fileExists(atPath: dir.path) else { continue }

            guard let enumerator = fm.enumerator(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .nameKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            while let fileURL = enumerator.nextObject() as? URL {
                guard found.count < maxFiles else { break }
                guard fileURL.pathExtension.lowercased() == "gguf" else { continue }

                let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard resourceValues?.isRegularFile == true else { continue }

                let size = resourceValues?.fileSize.map { UInt64($0) }
                let name = fileURL.deletingPathExtension().lastPathComponent

                found.append(DiscoveredModel(
                    id: "file:\(fileURL.path)",
                    displayName: name,
                    source: .localFile,
                    sizeBytes: size,
                    parameterSize: nil,
                    filePath: fileURL
                ))
            }
        }

        found.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }

        if found.isEmpty {
            localFiles = .loaded([])
        } else {
            localFiles = .loaded(found)
        }
        lastFileRefresh = Date()
        BiscuitsLog.models.info("Local file scan found \(found.count) GGUF file(s)")
    }

    // MARK: - File Browser

    /// Present an NSOpenPanel for the user to select a .gguf model file.
    @discardableResult
    func browseForModelFile() -> URL? {
        #if canImport(AppKit)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.prompt = "Select Model"
        panel.message = "Choose a GGUF model file to use."
        panel.title = "Select Model File"

        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url
        #else
        return nil
        #endif
    }
}
