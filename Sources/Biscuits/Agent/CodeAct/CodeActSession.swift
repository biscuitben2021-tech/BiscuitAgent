import Foundation

// MARK: - CodeAct Session

/// Per-conversation Python session metadata. The actual `globals()` dict lives
/// inside the wrapper script as a pickled file at `<dir>/state.pkl`. This
/// struct is just the bookkeeping the executor needs to find the dir, generate
/// unique inbox/outbox filenames, and order the activity log.
struct CodeActSession {
    let conversationID: UUID
    /// Linux-side path of the session dir, e.g. `/mnt/shared/codeact/<uuid>`.
    /// Same physical bytes as `hostDir`; the two views are needed because the
    /// host writes via `sharedDirectory` URLs and the VM reads via the absolute
    /// `/mnt/shared` path.
    let linuxDir: String
    /// Host-side URL of the session dir under `LinuxBridge.sharedDirectory`.
    let hostDir: URL
    /// Monotonic call counter — incremented once per `python_act` invocation.
    /// Surfaced in the activity log + event metadata so the user can tell
    /// successive calls in the same conversation apart at a glance.
    var seq: Int
}

// MARK: - CodeAct Result

/// Result of a single `python_act` invocation. Returned by `CodeActExecutor.run`
/// and rendered into the tool result text by `CodeActTool`.
struct CodeActResult {
    let stdout: String
    let stderr: String
    let exitCode: Int
    let timedOut: Bool
    /// Names of globals that the wrapper script could not pickle at end-of-call.
    /// They are dropped from the cross-turn state, and the next call's stdout
    /// will be prefixed with a one-line warning so the model knows.
    let droppedGlobals: [String]
    /// Total wall-clock duration of the python_act call (Python process +
    /// watcher join), in milliseconds.
    let durationMs: Double

    var isError: Bool { exitCode != 0 || timedOut }
}

// MARK: - CodeAct Output Chunk

/// One incremental chunk of stdout/stderr published while a `python_act` call
/// is running. Subscribed to by ChatViewModel and forwarded to the bubble
/// view's `CodeActCallView` so the user sees output appear live instead of
/// waiting for the whole block to finish.
struct CodeActOutputChunk {
    let conversationID: UUID
    let toolCallID: String
    let text: String
    let isStderr: Bool
    let timestamp: Date
}
