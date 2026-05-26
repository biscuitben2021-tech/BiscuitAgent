import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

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
    /// BUG FIX: buffer holding bytes that were read but could not be decoded
    /// because the read happened to land mid-multibyte UTF-8 character. The
    /// previous implementation dropped these bytes silently while still
    /// advancing `fileOffset`, so any non-ASCII output that straddled a poll
    /// boundary was lost. We now prepend the partial bytes to the next poll's
    /// data before attempting to decode.
    private var pendingBytes: Data = Data()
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
        // Open with O_NOFOLLOW so a symlink planted by the guest VM cannot
        // redirect the tailer into reading arbitrary host files. On ELOOP
        // (symlink encountered), return early — the file is no longer the
        // executor-created log.
        let fd = open(logURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return // file not created yet, or symlink encountered
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.seek(toOffset: fileOffset)
        } catch {
            return
        }
        let data = handle.availableData
        if data.isEmpty && pendingBytes.isEmpty { return }
        fileOffset += UInt64(data.count)

        // BUG FIX: prepend any bytes left over from a previous poll that
        // could not be decoded (e.g. read truncated mid-multibyte char).
        var combined: Data
        if pendingBytes.isEmpty {
            combined = data
        } else {
            combined = pendingBytes
            combined.append(data)
            pendingBytes.removeAll(keepingCapacity: true)
        }

        // Find the largest prefix of `combined` that is valid UTF-8. Any
        // trailing partial sequence is stashed in `pendingBytes` for the
        // next poll so we never silently drop output.
        var decodedChunk: String? = String(data: combined, encoding: .utf8)
        if decodedChunk == nil && combined.count > 0 {
            // Walk back up to 3 trailing bytes (UTF-8 sequences are at most
            // 4 bytes long, so the partial tail can't exceed 3 bytes).
            let maxTrim = min(3, combined.count)
            for trim in 1...maxTrim {
                let candidate = combined.prefix(combined.count - trim)
                if let attempt = String(data: candidate, encoding: .utf8) {
                    decodedChunk = attempt
                    pendingBytes = Data(combined.suffix(trim))
                    break
                }
            }
        }
        guard let chunk = decodedChunk else {
            // Truly undecodable bytes — stash up to the trailing 3 so a
            // belated continuation can complete on the next poll, but cap
            // the pending buffer so persistently-broken output cannot grow
            // it without bound.
            pendingBytes = combined.count <= 4 ? combined : Data(combined.suffix(3))
            return
        }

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
