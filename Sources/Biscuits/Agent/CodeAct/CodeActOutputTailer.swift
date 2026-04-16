import Foundation
import Combine

// MARK: - CodeAct Output Tailer

/// Tails the per-call stdout/stderr log on the host side of the virtiofs
/// shared directory and publishes new bytes as `CodeActOutputChunk` events on
/// the executor's output stream. The Python wrapper script writes one log
/// line per stdout/stderr chunk, prefixed with `O ` for stdout or `E ` for
/// stderr so we can route into the right column in the UI.
@MainActor
final class CodeActOutputTailer {
    private let conversationID: UUID
    private let toolCallID: String
    private let logURL: URL
    private let subject: PassthroughSubject<CodeActOutputChunk, Never>
    private var task: Task<Void, Never>?
    private var fileOffset: UInt64 = 0
    /// 50ms tail interval — fast enough to feel live in the UI without burning
    /// the main actor on a hot file-stat loop.
    private let pollIntervalNs: UInt64 = 50_000_000

    init(
        conversationID: UUID,
        toolCallID: String,
        logURL: URL,
        subject: PassthroughSubject<CodeActOutputChunk, Never>
    ) {
        self.conversationID = conversationID
        self.toolCallID = toolCallID
        self.logURL = logURL
        self.subject = subject
    }

    /// Start the tail loop. Returns immediately; cancel via `stop()`.
    func start() {
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.pollOnce()
                try? await Task.sleep(nanoseconds: self.pollIntervalNs)
            }
        }
    }

    /// Stop the tail loop and drain any final bytes that landed between the
    /// last poll and the python process exit.
    func stop() async {
        task?.cancel()
        task = nil
        // One last drain — the python process is guaranteed to have flushed
        // before runCommand returned, so any remaining bytes are now visible.
        await pollOnce()
    }

    private func pollOnce() async {
        guard let handle = try? FileHandle(forReadingFrom: logURL) else {
            return // file not created yet — first call hasn't written anything
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: fileOffset)
        } catch {
            return
        }
        let data = handle.availableData
        if data.isEmpty { return }
        fileOffset += UInt64(data.count)
        guard let chunk = String(data: data, encoding: .utf8) else { return }

        // The wrapper script emits one prefixed line per write:
        //     O <bytes>     for stdout
        //     E <bytes>     for stderr
        // Lines without a prefix are treated as stdout (defensive default).
        for line in chunk.split(separator: "\n", omittingEmptySubsequences: false) {
            let s = String(line)
            guard !s.isEmpty else { continue }
            let isStderr: Bool
            let body: String
            if s.hasPrefix("E ") {
                isStderr = true
                body = String(s.dropFirst(2))
            } else if s.hasPrefix("O ") {
                isStderr = false
                body = String(s.dropFirst(2))
            } else {
                isStderr = false
                body = s
            }
            subject.send(CodeActOutputChunk(
                conversationID: conversationID,
                toolCallID: toolCallID,
                text: body + "\n",
                isStderr: isStderr,
                timestamp: Date()
            ))
        }
    }
}
