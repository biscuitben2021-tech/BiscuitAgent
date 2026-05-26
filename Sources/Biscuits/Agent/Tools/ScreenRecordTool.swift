// ScreenRecordTool.swift — Screen recording via ScreenCaptureKit (Tier 2 §2.13).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 3 MCP tools:
//   screen_record_start: begin capture → returns recording_id
//   screen_record_stop:  end capture → returns output video path
//   screen_record_list_active: list in-flight recordings
//
// Security:
//   - Screen recording is TCC-gated; on first use the OS prompt appears.
//   - Max duration: 10 minutes per recording (auto-stop at the cap).
//   - Max concurrent recordings: 1 (refuses a second start).
//   - Output path is workspace-contained under Downloads/.
//   - Purple menu-bar indicator is mandatory — we do NOT disable it.

import Foundation
import AVFoundation
import ScreenCaptureKit
#if canImport(Darwin)
import Darwin
#endif

@MainActor
final class ScreenRecordTool: AgentToolProvider {
    let appID = "agent_screen_record"
    let providedToolNames = [
        "screen_record_start",
        "screen_record_stop",
        "screen_record_list_active"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    /// Max duration per the plan. 10 minutes.
    static let maxDurationSeconds: TimeInterval = 600
    /// Only one recording at a time.
    static let maxConcurrent = 1

    /// In-flight recording session. Nil when idle, `.starting` during async
    /// setup (guards against TOCTOU race between concurrent executeStart calls).
    private enum SessionState {
        case idle
        case starting
        case active(RecordingSession)
    }
    private var sessionState: SessionState = .idle

    /// Catalog of completed sessions for auditing (not persisted).
    /// Capped at 64 entries to avoid unbounded growth.
    private static let maxCompletedSessions = 64
    private var completedSessions: [String: URL] = [:]

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "screen_record_start",
                   description: "Start recording the screen (or a specific display). Returns a recording_id. Auto-stops after duration_seconds or 10 minutes, whichever is smaller.",
                   schema: h.schema(properties: [
                       "duration_seconds": h.intProp("Max duration in seconds. Clamped to [1, 600]. Default 60."),
                       "display_id": h.intProp("Optional display CGDirectDisplayID. Default: main display.")
                   ], required: []), format: format),
            h.tool(name: "screen_record_stop",
                   description: "Stop a recording and flush the file. Returns the output video path.",
                   schema: h.schema(properties: [
                       "recording_id": h.stringProp("ID returned by screen_record_start.")
                   ], required: ["recording_id"]), format: format),
            h.tool(name: "screen_record_list_active",
                   description: "List in-flight screen recordings.",
                   schema: h.schema(properties: [:], required: []), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "screen_record_list_active"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "screen_record_start":
            let d = call.arguments["duration_seconds"]?.intValue ?? 60
            return "Start screen recording (\(d)s)"
        case "screen_record_stop":
            return "Stop recording \(call.arguments["recording_id"]?.stringValue ?? "")"
        case "screen_record_list_active":
            return "List active recordings"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        switch input.toolName {
        case "screen_record_start":         return await executeStart(input, metadata: metadata)
        case "screen_record_stop":          return await executeStop(input, metadata: metadata)
        case "screen_record_list_active":   return executeListActive(metadata: metadata)
        default:
            return .failure(.permanent("Unknown screen_record tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Tool impls

    private func executeStart(_ input: AgentToolInput,
                              metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        switch sessionState {
        case .starting:
            return .failure(.permanent("A screen recording is already starting; wait for it to finish."),
                            metadata: metadata())
        case .active:
            return .failure(.permanent("A screen recording is already in progress; stop it first."),
                            metadata: metadata())
        case .idle:
            break
        }
        // Set starting guard synchronously BEFORE any await, preventing TOCTOU race.
        sessionState = .starting
        guard let ws = workspace else {
            return .failure(.permanent("Workspace not available."), metadata: metadata())
        }
        let requested = input.parameters["duration_seconds"]?.intValue ?? 60
        let duration = TimeInterval(max(1, min(requested, Int(Self.maxDurationSeconds))))

        // Pick display. On macOS 13 ScreenCaptureKit requires us to look
        // at the shareable content to find displays.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.current
        } catch {
            sessionState = .idle
            return .failure(.permanent(
                "ScreenCaptureKit unavailable or permission denied. Grant Screen Recording in System Settings > Privacy & Security > Screen Recording."
            ), metadata: metadata())
        }
        let requestedDisplayID = input.parameters["display_id"]?.intValue
        let resolution = Self.resolveDisplay(
            content: content,
            requestedID: requestedDisplayID
        )
        let display: SCDisplay
        switch resolution {
        case .matched(let d):
            display = d
        case .fallback(let d):
            display = d
        case .notFound:
            sessionState = .idle
            return .failure(.notFound("display_id \(requestedDisplayID ?? -1) not found. Use the first display by omitting display_id."),
                            metadata: metadata())
        case .empty:
            sessionState = .idle
            return .failure(.notFound("No shareable display found."), metadata: metadata())
        }

        let recordingID = UUID().uuidString
        let filename = "screen_recording_\(recordingID).mov"
        let outputURL = ws.downloadsURL.appendingPathComponent(filename)
        try? FileManager.default.createDirectory(at: ws.downloadsURL, withIntermediateDirectories: true)

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = Int(display.width)
        config.height = Int(display.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = false

        let session: RecordingSession
        do {
            session = try await RecordingSession.start(
                id: recordingID,
                filter: filter,
                config: config,
                output: outputURL,
                duration: duration
            )
        } catch {
            sessionState = .idle
            return .failure(.permanent("Failed to start recording: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        sessionState = .active(session)

        // Auto-stop watcher.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard let self else { return }
            if case .active(let active) = self.sessionState, active.id == recordingID {
                do {
                    _ = try await active.stop()
                    self.completedSessions[recordingID] = outputURL
                } catch {
                    BiscuitsLog.vm.error("Auto-stop recording \(recordingID) failed: \(error.localizedDescription)")
                    // Remove potentially corrupt output file.
                    try? FileManager.default.removeItem(at: outputURL)
                }
                self.sessionState = .idle
                self.pruneCompletedSessions()
            }
        }
        return .success(.text("Recording started: id=\(recordingID), duration=\(Int(duration))s"),
                        metadata: metadata())
    }

    private func executeStop(_ input: AgentToolInput,
                             metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let id = input.parameters["recording_id"]?.stringValue,
              !id.isEmpty else {
            return .failure(.permanent("Missing 'recording_id'"), metadata: metadata())
        }
        if let completed = completedSessions[id] {
            // Verify the file still exists before reporting success.
            if FileManager.default.fileExists(atPath: completed.path) {
                return .success(.text("Recording already finalised at \(completed.lastPathComponent)"), metadata: metadata())
            } else {
                completedSessions.removeValue(forKey: id)
                return .failure(.notFound("Recording \(id) was completed but the file has been removed."), metadata: metadata())
            }
        }
        guard case .active(let active) = sessionState, active.id == id else {
            return .failure(.notFound("No active recording with id \(id)"), metadata: metadata())
        }
        do {
            let url = try await active.stop()
            completedSessions[id] = url
            sessionState = .idle
            pruneCompletedSessions()
            return .success(.text("Recording stopped: \(url.lastPathComponent)"), metadata: metadata())
        } catch {
            sessionState = .idle
            return .failure(.transient("Stop failed: \(error.localizedDescription)"),
                            metadata: metadata())
        }
    }

    private func executeListActive(metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        if case .active(let active) = sessionState {
            return .success(.text("active: id=\(active.id)"),
                            metadata: metadata())
        }
        return .success(.text("No active screen recording."), metadata: metadata())
    }

    /// Evict oldest entries when the completed sessions map exceeds the cap.
    private func pruneCompletedSessions() {
        if completedSessions.count > Self.maxCompletedSessions {
            // Remove entries for files that no longer exist first.
            completedSessions = completedSessions.filter { FileManager.default.fileExists(atPath: $0.value.path) }
            // If still over cap, drop arbitrary entries.
            while completedSessions.count > Self.maxCompletedSessions {
                completedSessions.removeValue(forKey: completedSessions.keys.first!)
            }
        }
    }

    // MARK: - Helpers

    /// Outcome of resolving a `display_id` against `SCShareableContent`.
    /// `.matched` — the requested id was found.
    /// `.fallback` — no id requested; first display returned.
    /// `.notFound` — id was requested but no display matched.
    /// `.empty` — no shareable displays at all.
    enum DisplayResolution {
        case matched(SCDisplay)
        case fallback(SCDisplay)
        case notFound
        case empty
    }

    private static func resolveDisplay(content: SCShareableContent,
                                       requestedID: Int?) -> DisplayResolution {
        if let id = requestedID {
            if let match = content.displays.first(where: { Int($0.displayID) == id }) {
                return .matched(match)
            }
            return .notFound
        }
        if let first = content.displays.first {
            return .fallback(first)
        }
        return .empty
    }
}

// MARK: - Recording session

@MainActor
private final class RecordingSession {
    let id: String
    let output: URL
    private let stream: SCStream
    private let outputHelper: OutputHelper

    private init(id: String, output: URL, stream: SCStream, outputHelper: OutputHelper) {
        self.id = id
        self.output = output
        self.stream = stream
        self.outputHelper = outputHelper
    }

    static func start(id: String,
                      filter: SCContentFilter,
                      config: SCStreamConfiguration,
                      output: URL,
                      duration: TimeInterval) async throws -> RecordingSession {
        // BUG FIX (audit 28): screen recordings capture EVERYTHING visible
        // on the user's display — passwords being typed, banking sessions,
        // password manager UIs, 2FA codes, private messaging, draft email.
        // AVAssetWriter creates the .mov file at init time using the process
        // umask (typically 0022 → 0644 world-readable), and it stays at 0644
        // for the file's lifetime because no later step narrows it. Same
        // TOCTOU class as fixes #91 / #148 / #158 but on a fundamentally
        // higher-sensitivity surface. Narrow the umask around the writer
        // init so the file is born 0600, plus belt-and-suspenders chmod
        // for any pre-existing file at the destination path.
        let oldMask = umask(0o077)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: output, fileType: .mov)
            umask(oldMask)
        } catch {
            umask(oldMask)
            throw error
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: output.path
        )
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height
        ])
        videoInput.expectsMediaDataInRealTime = true
        if writer.canAdd(videoInput) { writer.add(videoInput) }
        // BUG FIX: check startWriting() return value — false means the writer
        // failed (disk full, permissions, etc.). Clean up and throw.
        guard writer.startWriting() else {
            let errMsg = writer.error?.localizedDescription ?? "unknown error"
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw NSError(domain: "ScreenRecordTool", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter.startWriting failed: \(errMsg)"])
        }
        // BUG FIX: defer startSession until the first sample arrives so the
        // session origin matches the system mach clock PTS. Passing .zero here
        // produces an unplayable file because sample PTS values are far past zero.

        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        let helper = OutputHelper(writer: writer, videoInput: videoInput)
        let sampleQueue = DispatchQueue(label: "ScreenRecordTool.samples",
                                        qos: .userInitiated)
        // BUG FIX: wrap stream setup in do/catch to clean up the writer + file
        // if addStreamOutput or startCapture throws.
        do {
            try stream.addStreamOutput(helper, type: .screen, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw error
        }

        return RecordingSession(id: id, output: output, stream: stream, outputHelper: helper)
    }

    /// Guard against double-stop (auto-stop watcher vs manual stop race).
    private var didStop = false

    func stop() async throws -> URL {
        guard !didStop else { return output }
        didStop = true
        // Always finish the writer even if stopCapture throws, so the file
        // gets a valid moov atom where possible.
        var captureError: Error?
        do {
            try await stream.stopCapture()
        } catch {
            captureError = error
        }
        try await outputHelper.finish()
        if let captureError {
            throw captureError
        }
        return output
    }
}

/// Tiny bridge that receives CMSampleBuffers from SCStream and appends
/// them to an AVAssetWriterInput.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `writer: AVAssetWriter` and `videoInput: AVAssetWriterInput` are
//    `let`-bound and AVFoundation's writer/input pair is documented
//    thread-safe for the append/finish pattern used here.
//  - `sessionStarted: Bool` and `firstPTS` are written once on the
//    SCStream callback queue (first non-nil sample) and never again.
//    SCStream guarantees callbacks for a single stream are serialized
//    on the sampleHandlerQueue.
// All mutation runs on SCStream's internal serial output queue;
// AVAssetWriter is documented thread-safe for this access pattern.
private final class OutputHelper: NSObject, SCStreamOutput, @unchecked Sendable {
    let writer: AVAssetWriter
    let videoInput: AVAssetWriterInput
    /// Set true after `writer.startSession(atSourceTime:)` is called
    /// with the first sample's PTS.
    private var sessionStarted = false

    init(writer: AVAssetWriter, videoInput: AVAssetWriterInput) {
        self.writer = writer
        self.videoInput = videoInput
    }

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, videoInput.isReadyForMoreMediaData else { return }
        // Defer startSession to the first valid sample so the session
        // origin matches the system mach clock.
        if !sessionStarted {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            writer.startSession(atSourceTime: pts)
            sessionStarted = true
        }
        videoInput.append(sampleBuffer)
    }

    func finish() async throws {
        videoInput.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting {
                cont.resume()
            }
        }
        // Check writer status after finishWriting completes.
        if writer.status == .failed {
            throw writer.error ?? NSError(domain: "ScreenRecordTool", code: 2,
                                           userInfo: [NSLocalizedDescriptionKey: "AVAssetWriter.finishWriting failed"])
        }
    }
}
