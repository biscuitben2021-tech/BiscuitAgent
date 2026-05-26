// FFMpegTool.swift — ffmpeg wrapper (Tier 3 of tooladd4-22-4:16plan.md).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Three MCP tools:
//   ffmpeg_probe          — ffprobe JSON metadata
//   ffmpeg_trim           — start/end trim re-mux
//   ffmpeg_extract_audio  — strip audio to a new file
//
// Security:
//   - ffmpeg + ffprobe binaries must live on PATH. If absent, every tool
//     call returns an actionable error pointing at Homebrew.
//   - Every path flows through `WorkspaceHandle.resolveSubpath` before any
//     ffmpeg argv is assembled.
//   - Execution is argv-only via Process — NEVER `/bin/sh -c`.
//   - Any argv value beginning with `-` is rejected (leading-dash injection
//     — same class as fix #28 / #100 / #109). Paths like `-file.mp4` must
//     be supplied as `./`-prefixed forms by the caller.
//   - `terminationHandler` drives the continuation off-MainActor (MainActor
//     freeze class of bug — see SSHTool note).

import Foundation

@MainActor
final class FFMpegTool: AgentToolProvider {
    let appID = "agent_ffmpeg"
    let providedToolNames = ["ffmpeg_probe", "ffmpeg_trim", "ffmpeg_extract_audio"]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    /// 5 minutes wall-clock cap per invocation. Long trims can legitimately
    /// take that long on a large H.265 source.
    nonisolated static let runTimeoutSeconds: TimeInterval = 300
    /// Cap for combined stdout+stderr we capture. ffprobe JSON is typically
    /// a few KB; ffmpeg trim streams are chatty but we only care about the
    /// terminal line summary.
    nonisolated static let maxOutputBytes = 2 * 1024 * 1024

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "ffmpeg_probe",
                   description: "Return ffprobe JSON metadata for a media file in the workspace (streams, format, duration, bitrate, codecs).",
                   schema: h.schema(properties: [
                       "path": h.stringProp("Workspace-relative media path (audio or video).")
                   ], required: ["path"]), format: format),
            h.tool(name: "ffmpeg_trim",
                   description: "Copy a time range of a media file to a new file via ffmpeg (stream-copy, no re-encode).",
                   schema: h.schema(properties: [
                       "input": h.stringProp("Workspace-relative source file."),
                       "start": h.stringProp("Start time in seconds (string, e.g. '12.5')."),
                       "end": h.stringProp("End time in seconds (strictly greater than start)."),
                       "output": h.stringProp("Workspace-relative destination file (must end with the same container extension as the input, e.g. '.mp4').")
                   ], required: ["input", "start", "end", "output"]), format: format),
            h.tool(name: "ffmpeg_extract_audio",
                   description: "Extract the audio track from a video to a standalone audio file.",
                   schema: h.schema(properties: [
                       "video_path": h.stringProp("Workspace-relative video source."),
                       "output_path": h.stringProp("Workspace-relative destination file."),
                       "codec": h.stringProp("Target codec: 'aac' (default), 'mp3', or 'wav'.")
                   ], required: ["video_path", "output_path"]), format: format),
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool { toolName == "ffmpeg_probe" }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "ffmpeg_probe":
            return "ffprobe: \(call.arguments["path"]?.stringValue ?? "?")"
        case "ffmpeg_trim":
            return "ffmpeg trim → \(call.arguments["output"]?.stringValue ?? "?")"
        case "ffmpeg_extract_audio":
            return "ffmpeg extract-audio → \(call.arguments["output_path"]?.stringValue ?? "?")"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }
        switch input.toolName {
        case "ffmpeg_probe":         return await executeProbe(input, metadata: metadata)
        case "ffmpeg_trim":          return await executeTrim(input, metadata: metadata)
        case "ffmpeg_extract_audio": return await executeExtractAudio(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown ffmpeg tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Implementations

    private func executeProbe(_ input: AgentToolInput,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let path = input.parameters["path"]?.stringValue else {
            return .failure(.permanent("Missing 'path'"), metadata: metadata())
        }
        guard let ffprobeURL = Self.resolveBinary("ffprobe") else {
            return ffmpegMissingError(metadata: metadata())
        }
        guard let workspace else {
            return .failure(.permanent("Workspace not adopted."), metadata: metadata())
        }
        let src: URL
        do {
            src = try workspace.resolveSubpath(path)
        } catch {
            return .failure(.permanent("Path rejected: \(error.localizedDescription)"), metadata: metadata())
        }
        if let rejection = Self.rejectLeadingDashArgv([src.path]) {
            return .failure(.permanent(rejection), metadata: metadata())
        }
        let args = ["-v", "quiet", "-print_format", "json",
                    "-show_format", "-show_streams", src.path]
        let r = await Self.runProcess(executable: ffprobeURL.path, arguments: args)
        if r.exitCode != 0 {
            return .failure(.permanent("ffprobe failed (exit \(r.exitCode)): \(r.stderr.prefix(500))"),
                            metadata: metadata())
        }
        return .success(.text(r.stdout), metadata: metadata())
    }

    private func executeTrim(_ input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let inputPath = input.parameters["input"]?.stringValue,
              let startStr = input.parameters["start"]?.stringValue,
              let endStr = input.parameters["end"]?.stringValue,
              let outputPath = input.parameters["output"]?.stringValue else {
            return .failure(.permanent("Missing input/start/end/output"), metadata: metadata())
        }
        guard let ffmpegURL = Self.resolveBinary("ffmpeg") else {
            return ffmpegMissingError(metadata: metadata())
        }
        guard let startSec = Double(startStr.trimmingCharacters(in: .whitespaces)),
              let endSec = Double(endStr.trimmingCharacters(in: .whitespaces)) else {
            return .failure(.permanent("'start' and 'end' must be numeric seconds."),
                            metadata: metadata())
        }
        guard startSec >= 0, endSec > startSec, endSec - startSec <= 24 * 3600 else {
            return .failure(.permanent("'end' must be > 'start' and total duration <= 24h."),
                            metadata: metadata())
        }
        guard let workspace else {
            return .failure(.permanent("Workspace not adopted."), metadata: metadata())
        }
        let src: URL; let dst: URL
        do {
            src = try workspace.resolveSubpath(inputPath)
            dst = try workspace.resolveSubpath(outputPath)
        } catch {
            return .failure(.permanent("Path rejected: \(error.localizedDescription)"), metadata: metadata())
        }
        if let rejection = Self.rejectLeadingDashArgv([src.path, dst.path, startStr, endStr]) {
            return .failure(.permanent(rejection), metadata: metadata())
        }
        // Make sure the destination's parent exists.
        try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let args = ["-nostdin", "-y",
                    "-ss", String(startSec),
                    "-to", String(endSec),
                    "-i", src.path,
                    "-c", "copy",
                    dst.path]
        let r = await Self.runProcess(executable: ffmpegURL.path, arguments: args)
        if r.exitCode != 0 {
            return .failure(.permanent("ffmpeg failed (exit \(r.exitCode)): \(r.stderr.suffix(500))"),
                            metadata: metadata())
        }
        return .success(.text("Trimmed to \(dst.path) (\(endSec - startSec)s)."),
                        metadata: metadata())
    }

    private func executeExtractAudio(_ input: AgentToolInput,
                                     metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let videoPath = input.parameters["video_path"]?.stringValue,
              let outputPath = input.parameters["output_path"]?.stringValue else {
            return .failure(.permanent("Missing video_path/output_path"), metadata: metadata())
        }
        guard let ffmpegURL = Self.resolveBinary("ffmpeg") else {
            return ffmpegMissingError(metadata: metadata())
        }
        let codec = (input.parameters["codec"]?.stringValue ?? "aac").lowercased()
        guard ["aac", "mp3", "wav"].contains(codec) else {
            return .failure(.permanent("Unsupported codec — use 'aac', 'mp3', or 'wav'."),
                            metadata: metadata())
        }
        guard let workspace else {
            return .failure(.permanent("Workspace not adopted."), metadata: metadata())
        }
        let src: URL; let dst: URL
        do {
            src = try workspace.resolveSubpath(videoPath)
            dst = try workspace.resolveSubpath(outputPath)
        } catch {
            return .failure(.permanent("Path rejected: \(error.localizedDescription)"), metadata: metadata())
        }
        if let rejection = Self.rejectLeadingDashArgv([src.path, dst.path]) {
            return .failure(.permanent(rejection), metadata: metadata())
        }
        try? FileManager.default.createDirectory(at: dst.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        var args = ["-nostdin", "-y", "-i", src.path, "-vn"]
        switch codec {
        case "aac":
            args.append(contentsOf: ["-c:a", "aac", "-b:a", "192k"])
        case "mp3":
            args.append(contentsOf: ["-c:a", "libmp3lame", "-qscale:a", "2"])
        case "wav":
            args.append(contentsOf: ["-c:a", "pcm_s16le"])
        default:
            break
        }
        args.append(dst.path)
        let r = await Self.runProcess(executable: ffmpegURL.path, arguments: args)
        if r.exitCode != 0 {
            return .failure(.permanent("ffmpeg failed (exit \(r.exitCode)): \(r.stderr.suffix(500))"),
                            metadata: metadata())
        }
        return .success(.text("Extracted audio to \(dst.path) (\(codec))."), metadata: metadata())
    }

    // MARK: - Helpers

    private func ffmpegMissingError(metadata: AgentToolMetadata) -> AgentToolOutput {
        .failure(.permanent(
            "ffmpeg/ffprobe not found on PATH. Install via Homebrew: `brew install ffmpeg`.",
            fix: "brew install ffmpeg"
        ), metadata: metadata)
    }

    /// Reject any argv whose first byte is '-' (leading-dash injection
    /// protection). Same class as fix #100 (`IDESearchEngine`) and fix #109
    /// (`IDEWorkspace`). A legitimate path that looks like an option must be
    /// handed in as `./file.mp4` by the caller so the leading byte is '.'.
    nonisolated static func rejectLeadingDashArgv(_ args: [String]) -> String? {
        for a in args {
            if a.hasPrefix("-") {
                return "Argument '\(a.prefix(48))' looks like an option flag — prefix workspace paths with './' to disambiguate."
            }
        }
        return nil
    }

    /// Resolve a binary by name on the user's PATH. Supports absolute lookups
    /// from `/usr/bin`, `/usr/local/bin`, `/opt/homebrew/bin`, and the user's
    /// configured PATH. Returns nil if nothing is found.
    nonisolated static func resolveBinary(_ name: String) -> URL? {
        let knownDirs = ["/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin"]
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let envDirs = path.split(separator: ":").map(String.init)
        for dir in envDirs + knownDirs {
            let p = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p) {
                return URL(fileURLWithPath: p)
            }
        }
        return nil
    }

    struct FFProcessResult: Sendable {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    /// Routes through `ProcessRunner.runCapturing` — the canonical
    /// concurrent-drain implementation shared across every one-shot
    /// subprocess in the codebase. The 2 MB output cap previously hand-rolled
    /// inside the drain queues is now applied AFTER the runner returns so the
    /// runner stays generic; ffmpeg still has its full stderr streamed to
    /// avoid pipe-buffer deadlock on long encodes.
    nonisolated static func runProcess(executable: String,
                                       arguments: [String]) async -> FFProcessResult {
        do {
            let result = try await ProcessRunner.runCapturing(
                executable: executable,
                arguments: arguments,
                timeout: runTimeoutSeconds
            )
            // Cap the captured streams. ffmpeg can emit megabytes of progress
            // chatter on stderr; we keep the head only.
            let outBytes = result.stdout.prefix(maxOutputBytes)
            let errBytes = result.stderr.prefix(maxOutputBytes)
            return FFProcessResult(
                exitCode: result.exitCode,
                stdout: String(decoding: outBytes, as: UTF8.self),
                stderr: String(decoding: errBytes, as: UTF8.self)
            )
        } catch {
            return FFProcessResult(
                exitCode: -1,
                stdout: "",
                stderr: "Process.run() failed: \(error.localizedDescription)"
            )
        }
    }
}
