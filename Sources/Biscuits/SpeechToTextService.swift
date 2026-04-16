import Foundation
import WhisperKit
import os

enum SpeechState: Equatable {
    case idle
    /// Model is being downloaded/loaded. `progress` is 0...1 when available,
    /// or nil while the download handshake is still in progress.
    case loading(progress: Double?)
    case ready
    case recording
    case transcribing
    case error(String)
}

/// Supported STT languages. Only English and Chinese are allowed — all other
/// languages are rejected at the API boundary.
enum STTLanguage: String, CaseIterable {
    case english = "en"
    case chinese = "zh"
    case auto = ""

    var displayName: String {
        switch self {
        case .english: return "English"
        case .chinese: return "中文"
        case .auto: return "Auto (EN/中文)"
        }
    }
}

@MainActor
final class SpeechToTextService: ObservableObject {
    @Published private(set) var state: SpeechState = .idle

    private var whisperKit: WhisperKit?
    private var loadTask: Task<Void, Never>?

    /// Short variant name from settings (e.g. "small"). Resolved to the full
    /// WhisperKit variant ("openai_whisper-small") before download.
    private let modelName: String

    /// ISO language code (e.g. "en", "zh"). nil = auto-detect. When nil,
    /// Whisper auto-detects per recording — handles mixed EN+ZH users.
    /// Restricted to English and Chinese only.
    var language: String? {
        didSet {
            // Enforce EN/ZH restriction.
            if let lang = language, !Self.isSupportedLanguage(lang) {
                BiscuitsLog.speech.warning("Unsupported STT language '\(lang)' — resetting to auto-detect (EN/ZH only)")
                language = nil
            }
        }
    }

    init(modelName: String = "small", language: String? = nil) {
        self.modelName = modelName
        // Enforce restriction at init.
        if let lang = language, Self.isSupportedLanguage(lang) {
            self.language = lang
        } else {
            self.language = nil
        }
    }

    /// Check if a language code is supported (only EN and ZH).
    nonisolated static func isSupportedLanguage(_ code: String) -> Bool {
        let normalized = code.lowercased().trimmingCharacters(in: .whitespaces)
        return normalized == "en" || normalized == "zh" || normalized.isEmpty
    }

    /// Set the STT language based on agent output. Called by ChatViewModel
    /// when the agent produces a response — if it contains significant CJK
    /// text, switch to Chinese; otherwise stay on English.
    func adjustLanguageForAgentOutput(_ text: String) {
        let detectedLang = Self.detectLanguageForSTT(text)
        if detectedLang.hasPrefix("zh") {
            language = "zh"
            BiscuitsLog.speech.info("STT language switched to Chinese based on agent output")
        } else {
            language = "en"
            BiscuitsLog.speech.info("STT language switched to English based on agent output")
        }
    }

    /// Returns a BCP-47 language tag based on CJK character density.
    /// A reply with >15% CJK characters is treated as Chinese; everything
    /// else falls back to English. Mirrors the heuristic previously in
    /// SpeechOutputService — kept here so STT auto-switch still works.
    static func detectLanguageForSTT(_ text: String) -> String {
        var cjkCount = 0
        var letterCount = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isCJK = (0x4E00...0x9FFF).contains(v)
                || (0x3400...0x4DBF).contains(v)
                || (0x20000...0x2A6DF).contains(v)
                || (0x3000...0x303F).contains(v)
                || (0xFF00...0xFFEF).contains(v)
            if isCJK {
                cjkCount += 1
                letterCount += 1
            } else if scalar.properties.isAlphabetic {
                letterCount += 1
            }
        }
        guard letterCount > 0 else { return "en-US" }
        let ratio = Double(cjkCount) / Double(letterCount)
        return ratio > 0.15 ? "zh-CN" : "en-US"
    }

    // MARK: - Model lifecycle

    /// Download & load the WhisperKit model. Safe to call multiple times —
    /// it no-ops if already loaded or loading, and resumes from `.error`.
    func loadModel() async {
        // Already ready or already loading? Nothing to do.
        switch state {
        case .ready, .recording, .transcribing:
            return
        case .loading:
            return
        case .idle, .error:
            break
        }

        state = .loading(progress: nil)
        let variant = Self.resolveVariant(from: modelName)
        BiscuitsLog.speech.info("Loading WhisperKit model: \(variant)")

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                // Two-phase init so we can surface real download progress to
                // the user via the HUD (config-based init hides progress).
                let config = WhisperKitConfig(
                    verbose: false,
                    logLevel: .info,
                    prewarm: false,
                    load: false,
                    download: false
                )
                let kit = try await WhisperKit(config)

                // Phase 1 — download (shows % in the HUD).
                let folder = try await WhisperKit.download(
                    variant: variant,
                    useBackgroundSession: false,
                    from: "argmaxinc/whisperkit-coreml",
                    progressCallback: { progress in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            // Only update if we're still in loading state.
                            if case .loading = self.state {
                                self.state = .loading(progress: progress.fractionCompleted)
                            }
                        }
                    }
                )
                try Task.checkCancellation()

                kit.modelFolder = folder

                // Phase 2 — specialise + load into memory.
                await MainActor.run { [weak self] in
                    if case .loading = self?.state {
                        self?.state = .loading(progress: nil)
                    }
                }
                try await kit.prewarmModels()
                try Task.checkCancellation()
                try await kit.loadModels()
                try Task.checkCancellation()

                await MainActor.run { [weak self] in
                    self?.whisperKit = kit
                    self?.state = .ready
                }
                BiscuitsLog.speech.info("WhisperKit model loaded successfully")
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    if case .loading = self?.state {
                        self?.state = .idle
                    }
                }
                BiscuitsLog.speech.info("Model load cancelled")
            } catch {
                let msg = "Failed to load speech model: \(error.localizedDescription)"
                BiscuitsLog.speech.error("\(msg)")
                await MainActor.run { [weak self] in
                    self?.state = .error(msg)
                }
            }
        }

        loadTask = task
        await task.value
        loadTask = nil
    }

    func cancelLoad() {
        loadTask?.cancel()
    }

    /// Clear an `.error` state so the HUD dismisses and the next mic tap
    /// will restart the load cleanly.
    func dismissError() {
        if case .error = state {
            state = .idle
        }
    }

    // MARK: - Recording

    func startRecording() async {
        guard state == .ready, let kit = whisperKit else { return }

        let permitted = await AudioProcessor.requestRecordPermission()
        guard permitted else {
            state = .error("Microphone access denied. Grant permission in System Settings > Privacy & Security > Microphone.")
            BiscuitsLog.speech.warning("Microphone permission denied")
            return
        }

        do {
            try kit.audioProcessor.startRecordingLive(callback: nil)
            state = .recording
            BiscuitsLog.speech.info("Recording started")
        } catch {
            let msg = "Failed to start recording: \(error.localizedDescription)"
            BiscuitsLog.speech.error("\(msg)")
            state = .error(msg)
        }
    }

    func stopRecordingAndTranscribe() async -> String {
        guard state == .recording, let kit = whisperKit else { return "" }

        kit.audioProcessor.stopRecording()
        BiscuitsLog.speech.info("Recording stopped")

        let samples = Array(kit.audioProcessor.audioSamples)

        // Guard against very short recordings (<0.5s at 16kHz)
        guard samples.count >= 8000 else {
            BiscuitsLog.speech.warning("Recording too short (\(samples.count) samples), skipping transcription")
            state = .ready
            return ""
        }

        state = .transcribing
        do {
            // When no language is pinned, let Whisper auto-detect per recording —
            // this is the mode that handles mixed English + Mandarin speakers
            // correctly. When pinned, we still enable `usePrefillPrompt` so the
            // pinned language biases the decoder.
            let options = DecodingOptions(
                task: .transcribe,
                language: language,
                temperature: 0.0,
                usePrefillPrompt: true,
                detectLanguage: language == nil,
                skipSpecialTokens: true,
                withoutTimestamps: true,
                chunkingStrategy: .vad
            )
            let results: [TranscriptionResult] = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            let text = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            BiscuitsLog.speech.info("Transcription complete: \(text.prefix(100))...")
            state = .ready
            return text
        } catch {
            let msg = "Transcription failed: \(error.localizedDescription)"
            BiscuitsLog.speech.error("\(msg)")
            state = .error(msg)
            return ""
        }
    }

    /// Cancel an in-flight recording without transcribing.
    func cancelRecording() {
        guard state == .recording, let kit = whisperKit else { return }
        kit.audioProcessor.stopRecording()
        state = .ready
        BiscuitsLog.speech.info("Recording cancelled")
    }

    // MARK: - Helpers

    var isError: Bool {
        if case .error = state { return true }
        return false
    }

    var isBusy: Bool {
        switch state {
        case .loading, .recording, .transcribing: return true
        default: return false
        }
    }

    /// Map the friendly model name from settings to the full WhisperKit
    /// variant that the Hugging Face hub expects.
    private static func resolveVariant(from model: String) -> String {
        let trimmed = model.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "openai_whisper-small" }
        if trimmed.hasPrefix("openai_whisper-") || trimmed.hasPrefix("distil-whisper") {
            return trimmed
        }
        return "openai_whisper-\(trimmed)"
    }
}
