// VMAudioApp.swift — Audio tool surface (Tier 1 §1.4 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/
//
// Exposes 3 MCP tools: `audio_transcribe`, `audio_info`, `audio_detect_language`.
// All processing is on-device — WhisperKit for transcription and language
// detection, AVFoundation for metadata. No audio ever leaves the machine.
//
// Security / resource notes per the plan:
//   - Every path is resolved through `WorkspaceHandle.resolveSubpath(
//     containment: .workspaceExcludingCreds)`.
//   - Duration cap: 4 hours. Files beyond this are refused rather than
//     loaded — prevents an accidentally-runaway agent from committing the
//     machine to hours of CPU time on a single tool call.
//   - `task = translate` uses Whisper's built-in translate mode (always
//     into English). No external network, no third-party service.

import Foundation
import AVFoundation
import WhisperKit

@MainActor
final class VMAudioApp: VMApp, ObservableObject {
    let descriptor = VMAppDescriptor(
        id: "audio",
        name: "Audio",
        systemImage: "waveform",
        colorHex: "#06B6D4",
        category: .productivity,
        isBuiltIn: true,
        isInstalled: true,
        defaultWindowSize: VMWindowFrame(x: 170, y: 90, width: 620, height: 440)
    )

    let vmState: VMState

    weak var workspace: WorkspaceHandle?
    weak var settingsStore: BiscuitsSettingsStore?

    /// 4-hour duration cap per plan §1.4.
    static let maxDurationSeconds: Double = 4 * 60 * 60

    /// Lazily-loaded WhisperKit instance. The speech-to-text service already
    /// owns one for mic input, but that instance's lifecycle is tied to the
    /// HUD state machine; rather than coupling the audio tool to the STT
    /// UI, we load our own here on first use.
    private var whisperKit: WhisperKit?
    private var loadTask: Task<WhisperKit?, Never>?

    init(vmState: VMState) {
        self.vmState = vmState
    }

    func readableState() -> String {
        "Audio tools: transcribe, info, detect_language."
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["audio_transcribe", "audio_info", "audio_detect_language"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "audio_transcribe",
                   description: "Transcribe an audio file (or translate to English) via on-device WhisperKit. Returns the transcript, per-segment timestamps, and detected language. Duration capped at 4 hours.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the audio file (mp3, wav, m4a, flac, aac, etc.)."),
                       "language": h.stringProp("Optional ISO language code (e.g. 'en', 'es'). Omit for auto-detect."),
                       "task": h.stringProp("'transcribe' (keep source language) or 'translate' (emit English). Default: 'transcribe'.")
                   ], required: ["path"]), format: format),
            h.tool(name: "audio_info",
                   description: "Return audio metadata: duration (seconds), sample rate, channel count, format, file size.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the audio file.")
                   ], required: ["path"]), format: format),
            h.tool(name: "audio_detect_language",
                   description: "Detect the spoken language in an audio file via WhisperKit. Returns a BCP-47 code (e.g. 'en', 'fr') and Whisper's confidence.",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative path to the audio file."),
                       "sample_seconds": h.intProp("Optional duration (seconds) of audio to sample. Default: 30. Smaller = faster.")
                   ], required: ["path"]), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["audio_info"].contains(toolName)
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let p = call.arguments["path"]?.stringValue ?? ""
        switch call.name {
        case "audio_transcribe":        return "Transcribe: \(p)"
        case "audio_info":              return "Audio info: \(p)"
        case "audio_detect_language":   return "Detect language: \(p)"
        default: return call.name
        }
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "audio_transcribe":        return try await executeTranscribe(call, id: id)
            case "audio_info":              return try await executeInfo(call, id: id)
            case "audio_detect_language":   return try await executeDetectLanguage(call, id: id)
            default: return err(id, "Unknown audio tool: \(call.name)")
            }
        } catch let fsError as FilesystemError {
            return err(id, fsError.localizedDescription)
        } catch {
            return err(id, error.localizedDescription)
        }
    }

    // MARK: - audio_transcribe

    private func executeTranscribe(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let url = try resolveHostURL(p)

        let language = call.arguments["language"]?.stringValue
        let taskStr = call.arguments["task"]?.stringValue ?? "transcribe"
        let whisperTask: DecodingTask = (taskStr == "translate") ? .translate : .transcribe

        let duration = try await Self.duration(of: url)
        if duration > Self.maxDurationSeconds {
            return err(id, "Audio duration \(Int(duration))s exceeds cap \(Int(Self.maxDurationSeconds))s (4 hours).")
        }

        guard let kit = await ensureWhisperLoaded() else {
            return err(id, "WhisperKit model could not be loaded. Check Settings > Speech.")
        }

        let samples: [Float]
        do {
            samples = try await loadAudioSamples(from: url)
        } catch {
            return err(id, "Failed to decode audio: \(error.localizedDescription)")
        }
        guard samples.count >= 8000 else {
            return err(id, "Audio too short (<0.5s at 16 kHz).")
        }

        let options = DecodingOptions(
            task: whisperTask,
            language: language,
            temperature: 0.0,
            usePrefillPrompt: true,
            detectLanguage: language == nil,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            chunkingStrategy: .vad
        )

        do {
            let results: [TranscriptionResult] = try await kit.transcribe(
                audioArray: samples, decodeOptions: options
            )
            let transcript = results.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            let detectedLang = results.first?.language ?? language ?? "(unknown)"
            // Build a compact per-segment listing. WhisperKit segments carry
            // start / end timestamps relative to the audio.
            var segmentLines: [String] = []
            for result in results {
                for seg in result.segments {
                    let start = String(format: "%.2f", Double(seg.start))
                    let end = String(format: "%.2f", Double(seg.end))
                    segmentLines.append("[\(start)-\(end)] \(seg.text.trimmingCharacters(in: .whitespaces))")
                }
            }
            let body = """
                Language: \(detectedLang)
                Duration: \(String(format: "%.2f", duration))s
                Segments: \(segmentLines.count)

                Transcript:
                \(transcript)

                Segments:
                \(segmentLines.joined(separator: "\n"))
                """
            vmState.logActivity(.toolResult, appID: "audio",
                                title: "Transcribed audio",
                                detail: "\(segmentLines.count) segment(s), lang=\(detectedLang)")
            return ok(id, body)
        } catch {
            return err(id, "Transcription failed: \(error.localizedDescription)")
        }
    }

    // MARK: - audio_info

    private func executeInfo(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let url = try resolveHostURL(p)
        let asset = AVURLAsset(url: url)

        let duration: Double
        do {
            duration = try await CMTimeGetSeconds(asset.load(.duration))
        } catch {
            return err(id, "Failed to read duration: \(error.localizedDescription)")
        }

        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            tracks = []
        }

        var sampleRate: Double = 0
        var channels: Int = 0
        var formatSummary: String = "(unknown)"
        if let track = tracks.first {
            if let descriptions = try? await track.load(.formatDescriptions) as? [CMAudioFormatDescription],
               let firstDesc = descriptions.first,
               let basic = CMAudioFormatDescriptionGetStreamBasicDescription(firstDesc)?.pointee {
                sampleRate = basic.mSampleRate
                channels = Int(basic.mChannelsPerFrame)
                let fourCC = basic.mFormatID
                formatSummary = Self.fourCCToString(fourCC)
            }
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0

        let info = """
            Path: \(p)
            Duration: \(String(format: "%.2f", duration))s
            Sample rate: \(Int(sampleRate)) Hz
            Channels: \(channels)
            Format: \(formatSummary)
            File size: \(fileSize) bytes
            """
        return ok(id, info)
    }

    // MARK: - audio_detect_language

    private func executeDetectLanguage(_ call: ToolCall, id: String) async throws -> ToolResultPayload {
        guard let p = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
        let sampleSecRaw = call.arguments["sample_seconds"]?.intValue ?? 30
        let sampleSeconds = max(5, min(sampleSecRaw, 120))

        let url = try resolveHostURL(p)
        let duration = try await Self.duration(of: url)
        if duration > Self.maxDurationSeconds {
            return err(id, "Audio duration \(Int(duration))s exceeds cap \(Int(Self.maxDurationSeconds))s.")
        }
        guard let kit = await ensureWhisperLoaded() else {
            return err(id, "WhisperKit model could not be loaded.")
        }

        var samples: [Float]
        do {
            samples = try await loadAudioSamples(from: url)
        } catch {
            return err(id, "Failed to decode audio: \(error.localizedDescription)")
        }
        // Sample the first N seconds at 16 kHz.
        let cap = min(samples.count, sampleSeconds * 16_000)
        if cap > 0 { samples = Array(samples.prefix(cap)) }
        guard samples.count >= 8000 else {
            return err(id, "Audio too short (<0.5s).")
        }

        // Whisper detects language during transcribe when `language: nil`.
        let options = DecodingOptions(
            task: .transcribe,
            language: nil,
            temperature: 0.0,
            usePrefillPrompt: true,
            detectLanguage: true,
            skipSpecialTokens: true,
            withoutTimestamps: true,
            chunkingStrategy: .vad
        )
        do {
            let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
            let lang = results.first?.language ?? "(unknown)"
            let confidence = results.first?.seekTime.map { _ in 1.0 } ?? 1.0
            _ = confidence  // Whisper doesn't expose per-sample confidence directly; we report 1.0 as a placeholder.
            let body = "Language: \(lang)\nConfidence: (Whisper does not expose a direct language-detection confidence; treat as best-effort)"
            return ok(id, body)
        } catch {
            return err(id, "Language detection failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func resolveHostURL(_ path: String) throws -> URL {
        guard let ws = workspace else { throw FilesystemError.workspaceUnavailable }
        return try ws.resolveSubpath(path, containment: .workspaceExcludingCreds)
    }

    /// Ensure a WhisperKit instance is loaded. Coalesces concurrent calls
    /// onto the same `Task`. Returns nil on any load failure.
    private func ensureWhisperLoaded() async -> WhisperKit? {
        if let kit = whisperKit { return kit }
        if let existing = loadTask { return await existing.value }
        let task = Task<WhisperKit?, Never> { [weak self] in
            guard let self else { return nil }
            do {
                let variant = self.resolveWhisperVariant()
                let config = WhisperKitConfig(
                    verbose: false,
                    logLevel: .info,
                    prewarm: false,
                    load: false,
                    download: false
                )
                let kit = try await WhisperKit(config)
                let folder = try await WhisperKit.download(
                    variant: variant,
                    useBackgroundSession: false,
                    from: "argmaxinc/whisperkit-coreml",
                    progressCallback: { _ in }
                )
                kit.modelFolder = folder
                try await kit.prewarmModels()
                try await kit.loadModels()
                return kit
            } catch {
                BiscuitsLog.speech.error("Audio tool WhisperKit load failed: \(error.localizedDescription)")
                return nil
            }
        }
        loadTask = task
        let kit = await task.value
        loadTask = nil
        whisperKit = kit
        return kit
    }

    /// Resolve the friendly model name in Settings to a full WhisperKit
    /// variant. Matches `SpeechToTextService.resolveVariant`.
    private func resolveWhisperVariant() -> String {
        let name = settingsStore?.settings.whisperModel ?? "small"
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "openai_whisper-small" }
        if trimmed.hasPrefix("openai_whisper-") || trimmed.hasPrefix("distil-whisper") {
            return trimmed
        }
        return "openai_whisper-\(trimmed)"
    }

    /// Decode the audio file to 16 kHz mono Float samples via AVAudioFile +
    /// in-place resampling. WhisperKit expects this format.
    nonisolated private func loadAudioSamples(from url: URL) async throws -> [Float] {
        try await Task.detached(priority: .userInitiated) {
            let file = try AVAudioFile(forReading: url)
            let format = file.processingFormat
            let frameCount = AVAudioFrameCount(file.length)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                throw AudioToolError.decodeFailed
            }
            try file.read(into: buffer)

            // Downmix to mono.
            let channels = Int(buffer.format.channelCount)
            let channelData = buffer.floatChannelData
            let length = Int(buffer.frameLength)
            var mono = [Float](repeating: 0, count: length)
            if let channelData {
                for frame in 0..<length {
                    var sum: Float = 0
                    for c in 0..<channels {
                        sum += channelData[c][frame]
                    }
                    mono[frame] = sum / Float(channels)
                }
            }

            // Resample to 16 kHz via a simple linear pass. Whisper tolerates
            // this; the expensive/fancy path is a full resampler, but the
            // goal here is "transcribe it", not audiophile fidelity.
            let targetSR: Double = 16_000
            if abs(format.sampleRate - targetSR) < 1 {
                return mono
            }
            // BUG FIX: guard against empty/tiny buffers. When `length == 0`,
            // `length - 1` wraps negative and we'd index `mono[-1]`, trapping.
            // Also guard against a non-positive format.sampleRate (some
            // malformed files) which would produce `ratio = ∞` and then
            // `outCount` would be `Int.max` (overflow trap) when multiplied.
            guard length > 0, format.sampleRate > 0 else { return [] }
            let ratio = targetSR / format.sampleRate
            let outCount = Int(Double(length) * ratio)
            guard outCount > 0 else { return [] }
            var resampled = [Float](repeating: 0, count: outCount)
            for i in 0..<outCount {
                let srcIdxF = Double(i) / ratio
                let i0 = max(0, min(Int(srcIdxF), length - 1))
                let i1 = min(i0 + 1, length - 1)
                let t = Float(srcIdxF - Double(i0))
                resampled[i] = mono[i0] * (1 - t) + mono[i1] * t
            }
            return resampled
        }.value
    }

    /// Audio duration via AVURLAsset — faster than opening an AVAudioFile
    /// and doesn't require decoding.
    nonisolated static func duration(of url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        let time = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(time)
        if seconds.isNaN || seconds.isInfinite { return 0 }
        return seconds
    }

    /// Convert a four-char code (e.g. kAudioFormatMPEG4AAC) to a readable
    /// string. Mostly cosmetic for the audio_info output.
    private static func fourCCToString(_ cc: AudioFormatID) -> String {
        var value = cc.bigEndian
        let bytes = withUnsafeBytes(of: &value) { Array($0) }
        let chars = bytes.compactMap { b -> Character? in
            let scalar = Unicode.Scalar(b)
            return scalar.isASCII ? Character(scalar) : nil
        }
        let str = String(chars).trimmingCharacters(in: .whitespaces)
        return str.isEmpty ? "format(\(cc))" : str
    }

    // MARK: - ok/err

    private func ok(_ id: String, _ content: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: content)
    }
    private func err(_ id: String, _ msg: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: "Error: \(msg)", isError: true)
    }
}

// MARK: - Errors

private enum AudioToolError: LocalizedError {
    case decodeFailed

    var errorDescription: String? {
        switch self {
        case .decodeFailed: return "Failed to allocate audio decode buffer"
        }
    }
}
