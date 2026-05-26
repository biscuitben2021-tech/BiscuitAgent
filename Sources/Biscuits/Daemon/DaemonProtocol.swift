import Foundation

// MARK: - Daemon IPC Protocol
//
// All communication between the GUI thin client and the BiscuitsDaemon process
// happens over a Unix domain socket at:
//
//   ~/Library/Application Support/Biscuits/v2/daemon.sock
//
// Wire format: length-prefixed JSON. Each frame is a 4-byte big-endian uint32
// payload length followed by exactly that many bytes of UTF-8-encoded JSON.
// One JSON object per frame, decoded as `DaemonEnvelope`. The envelope wraps
// either a `DaemonRequest`, `DaemonResponse`, or `DaemonNotification`.
//
// Auth: clients must include the auth token from
//   ~/Library/Application Support/Biscuits/v2/daemon.token
// in every request. The token is generated on first daemon start and stored
// with 0600 perms so other users on the machine can't talk to the daemon.
//
// Versioning: the protocol carries `protocolVersion` so a stale GUI talking to
// a newer daemon (or vice versa) gets a clean error instead of silently
// corrupting state.

enum DaemonProtocolConstants {
    static let currentVersion: Int = 1
    static let socketFilename = "daemon.sock"
    static let tokenFilename = "daemon.token"
    static let pidFilename = "daemon.pid"
    static let stateFilename = "daemon-state.json"
    static let logFilename = "daemon.log"

    /// Maximum frame size we'll accept on either side. Conservatively large
    /// enough to fit a full conversation snapshot.
    static let maxFrameBytes: Int = 16 * 1024 * 1024

    /// Resolved path to the Unix socket.
    static var socketPath: String {
        BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent(socketFilename).path
    }

    /// Resolved path to the auth token file.
    static var tokenPath: String {
        BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent(tokenFilename).path
    }

    /// Resolved path to the daemon PID file.
    static var pidPath: String {
        BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent(pidFilename).path
    }

    /// Resolved path to the daemon's persisted task list.
    static var statePath: String {
        BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent(stateFilename).path
    }

    /// Resolved path to the daemon log file.
    static var logPath: String {
        BiscuitsStorage.directory(named: "v2")
            .appendingPathComponent(logFilename).path
    }
}

// MARK: - Envelope

/// Top-level wrapper around every frame on the wire. Exactly one of `request`,
/// `response`, or `notification` is set.
struct DaemonEnvelope: Codable {
    /// Protocol version of the sender. Receivers reject mismatched versions
    /// rather than guessing how to interpret unknown fields.
    var protocolVersion: Int = DaemonProtocolConstants.currentVersion
    /// Auth token (omitted on responses/notifications). Validated on every
    /// request before any handler runs.
    var token: String?
    /// Correlation id pairing a response to its request. Notifications carry
    /// their own id but it's not paired with anything.
    var correlationID: UUID
    var request: DaemonRequest?
    var response: DaemonResponse?
    var notification: DaemonNotification?

    static func request(_ req: DaemonRequest, token: String, id: UUID = UUID()) -> DaemonEnvelope {
        DaemonEnvelope(
            protocolVersion: DaemonProtocolConstants.currentVersion,
            token: token,
            correlationID: id,
            request: req,
            response: nil,
            notification: nil
        )
    }

    static func response(_ resp: DaemonResponse, id: UUID) -> DaemonEnvelope {
        DaemonEnvelope(
            protocolVersion: DaemonProtocolConstants.currentVersion,
            token: nil,
            correlationID: id,
            request: nil,
            response: resp,
            notification: nil
        )
    }

    static func notification(_ note: DaemonNotification) -> DaemonEnvelope {
        DaemonEnvelope(
            protocolVersion: DaemonProtocolConstants.currentVersion,
            token: nil,
            correlationID: UUID(),
            request: nil,
            response: nil,
            notification: note
        )
    }
}

// MARK: - Request

/// Every operation the GUI thin client (or scripts) can ask the daemon to perform.
/// Tagged-enum encoding so adding a new variant doesn't break old clients.
enum DaemonRequest: Codable, Equatable {
    /// Liveness check. Daemon replies with `pong` carrying its uptime.
    case ping
    /// Snapshot of overall daemon state: task counts, CPU/memory, sleep status.
    case status
    /// Full list of tasks (active + completed in the last 24h).
    case listTasks
    /// Submit a new long-running autonomous task. The task runs in the daemon
    /// process from start to finish; the GUI is free to disconnect.
    case submitTask(SubmitTaskPayload)
    /// Stop a single task by id.
    case stopTask(taskID: UUID)
    /// Emergency: stop every task the daemon is currently running.
    case stopAllTasks
    /// Get detailed status for one task (current step, recent log lines).
    case taskDetail(taskID: UUID)
    /// Subscribe this connection to streaming notifications about task state
    /// changes. The daemon pushes `DaemonNotification` frames on the same
    /// socket until the client disconnects or sends `unsubscribe`.
    case subscribe
    /// Stop receiving notifications.
    case unsubscribe
    /// Ask the daemon to shut down cleanly. Used by the launchd uninstall
    /// script. Tasks in flight are checkpointed first.
    case shutdown
}

// MARK: - Response

enum DaemonResponse: Codable, Equatable {
    case pong(uptime: TimeInterval)
    case status(DaemonStatus)
    case taskList([DaemonTaskSummary])
    case taskSubmitted(taskID: UUID)
    case taskStopped(taskID: UUID)
    case taskDetail(DaemonTaskDetail)
    case subscribed
    case unsubscribed
    case acknowledged
    case error(DaemonError)
}

// MARK: - Notification (server → client push)

enum DaemonNotification: Codable, Equatable {
    case taskStateChanged(DaemonTaskSummary)
    case taskLogLine(taskID: UUID, line: String, timestamp: Date)
    case taskCompleted(taskID: UUID, summary: String?)
    case taskFailed(taskID: UUID, error: String)
    case daemonStateChanged(DaemonStatus)
}

// MARK: - Payloads

/// Everything the daemon needs to execute a long-running task end-to-end
/// without any further input from the GUI. The GUI snapshots the active
/// conversation, settings, and goal list, then ships it over the wire.
struct SubmitTaskPayload: Codable, Equatable {
    /// Stable id assigned by the GUI so it can correlate the response with
    /// its local pending state. The daemon adopts this id verbatim.
    let taskID: UUID
    /// Friendly title for the menu bar / status views.
    let title: String
    /// The user's literal request that kicked off this run. Persisted so
    /// resume after daemon restart can re-prime the model with full context.
    let originalRequest: String
    /// Pre-decomposed goals. If empty, the daemon runs the planner itself
    /// before executing.
    let goals: [String]
    /// Conversation id this task belongs to. Used by the daemon to write
    /// task results back to the same conversation row in the agent DB so
    /// the GUI sees them on next launch.
    let conversationID: UUID
    /// Display title of the conversation (for status pills).
    let conversationTitle: String
    /// Maximum wallclock the task is allowed to run before the daemon
    /// pauses it. 0 = no limit. Defaults to 24 hours.
    let maxRuntimeSeconds: TimeInterval
    /// When true, the daemon will keep retrying transient errors indefinitely
    /// until the task completes or maxRuntimeSeconds is hit. When false, it
    /// stops on the first hard failure.
    let retryUntilSuccess: Bool
}

/// Snapshot of the daemon's overall health and workload. Returned by `status`.
struct DaemonStatus: Codable, Equatable {
    let isRunning: Bool
    let pid: Int32
    let startedAt: Date
    let uptimeSeconds: TimeInterval
    /// Number of tasks in any non-terminal state (queued, running, paused).
    let activeTaskCount: Int
    /// Tasks completed since the daemon started.
    let completedTaskCount: Int
    /// Tasks that failed since the daemon started.
    let failedTaskCount: Int
    /// Wallclock CPU percent over the last sampling window. Comes from the
    /// resource governor; -1 means "no sample yet".
    let cpuPercent: Double
    /// Resident memory in MB. -1 means "no sample yet".
    let memoryMB: Double
    /// True when macOS has notified us of a sleep transition and the daemon
    /// is parked. Sleep waits keep socket I/O alive but pause task execution.
    let isPaused: Bool
    /// Total times macOS has put us to sleep since startup. Useful for
    /// debugging "task ran 17 hours but only 12 of them were actually awake".
    let sleepWakeCycles: Int
}

/// Compact view of one task. Used by `listTasks` and `taskStateChanged`.
struct DaemonTaskSummary: Codable, Equatable {
    let id: UUID
    let title: String
    let state: DaemonTaskState
    let conversationID: UUID
    let conversationTitle: String
    let createdAt: Date
    let updatedAt: Date
    /// 0..1 progress estimate (current step / total steps). -1 means "not
    /// yet decomposed into steps".
    let progress: Double
    /// Number of steps completed so far.
    let stepsCompleted: Int
    /// Total steps in the plan, or 0 if not yet planned.
    let stepsTotal: Int
    /// Number of retries the task has burned through. Compared against the
    /// run-level error budget.
    let errorCount: Int
}

/// Verbose detail returned by `taskDetail`. Includes recent log lines so the
/// GUI can show a per-task console without subscribing to a live stream.
struct DaemonTaskDetail: Codable, Equatable {
    let summary: DaemonTaskSummary
    let originalRequest: String
    let goals: [String]
    let recentLogLines: [DaemonTaskLogLine]
    let lastErrorMessage: String?
}

struct DaemonTaskLogLine: Codable, Equatable {
    let timestamp: Date
    let line: String
}

enum DaemonTaskState: String, Codable, Equatable {
    case queued
    case planning
    case running
    case paused          // explicitly paused (sleep, budget, user)
    case completed
    case failed
    case cancelled
}

// MARK: - Errors

struct DaemonError: Codable, Equatable, Error {
    let code: Code
    let message: String

    enum Code: String, Codable, Equatable {
        case unauthorized           // bad/missing token
        case protocolVersionMismatch
        case unknownTask
        case invalidPayload
        case taskCapacityExceeded
        case daemonShuttingDown
        case internalError
    }

    static func unauthorized(_ msg: String = "Invalid auth token") -> DaemonError {
        DaemonError(code: .unauthorized, message: msg)
    }
    static func unknownTask(_ id: UUID) -> DaemonError {
        DaemonError(code: .unknownTask, message: "No task with id \(id.uuidString)")
    }
    static func invalidPayload(_ msg: String) -> DaemonError {
        DaemonError(code: .invalidPayload, message: msg)
    }
    static func capacity(_ msg: String) -> DaemonError {
        DaemonError(code: .taskCapacityExceeded, message: msg)
    }
    static func shuttingDown() -> DaemonError {
        DaemonError(code: .daemonShuttingDown, message: "Daemon is shutting down")
    }
    static func versionMismatch(local: Int, remote: Int) -> DaemonError {
        DaemonError(
            code: .protocolVersionMismatch,
            message: "Protocol version mismatch: local=\(local) remote=\(remote)"
        )
    }
    static func wrap(_ error: Error) -> DaemonError {
        if let de = error as? DaemonError { return de }
        return DaemonError(code: .internalError, message: String(describing: error))
    }
}

// MARK: - Auth Token Helpers

enum DaemonTokenStore {
    /// Read the existing token, generating one on first call. The file is
    /// chmod 0600 so only the owning user can read it.
    static func loadOrCreate() throws -> String {
        let path = DaemonProtocolConstants.tokenPath
        if FileManager.default.fileExists(atPath: path),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let token = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            // BUG FIX: re-narrow perms to 0600 on every load. If a previous
            // daemon build wrote the file with looser perms (or the user's
            // umask was 0022 at write time), an existing token file could
            // still be world-readable. Best-effort: ignore failure (the
            // file's existing perms may already be 0600).
            _ = try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: path
            )
            return token
        }
        // Generate a new token: 32 random bytes, base64-encoded.
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if result != errSecSuccess {
            throw DaemonError(code: .internalError, message: "Failed to generate auth token")
        }
        let token = Data(bytes).base64EncodedString()
        // Tighten umask before the atomic write so the inode is CREATED
        // with 0600 permissions. Without this, `write(to:options:[.atomic])`
        // first creates a temp file with the process umask (typically 0644 =
        // world-readable), renames it into place, and only THEN gets the
        // `setAttributes` narrowing below — leaving a small window where
        // another local user could slurp the token off disk before the
        // chmod lands. Same posture fix as UnixSocketTransport bind().
        //
        // Process-global umask serialisation via UmaskGuard: see comment
        // in UnixSocketTransport for the race we are closing. Concurrent
        // atomic-write sites cannot overlap and corrupt each other's mask.
        let tokenBytes = Data(token.utf8)
        try UmaskGuard.withTight {
            try tokenBytes.write(to: URL(fileURLWithPath: path), options: [.atomic])
            // Belt-and-braces: explicitly narrow in case the atomic rename
            // inherited the destination's existing permissions on a rename-over.
            _ = try? FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: path
            )
        }
        return token
    }

    /// Read the token without creating one. Returns nil when missing.
    static func load() -> String? {
        let path = DaemonProtocolConstants.tokenPath
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let token = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        return token
    }
}

// MARK: - Codec

/// Length-prefixed JSON codec used by both client and server. Static so the
/// transport layer can call it without owning encoder/decoder state.
enum DaemonFrameCodec {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// Serialize an envelope into a complete frame (length prefix + JSON body).
    static func encode(_ envelope: DaemonEnvelope) throws -> Data {
        let body = try encoder.encode(envelope)
        guard body.count <= DaemonProtocolConstants.maxFrameBytes else {
            throw DaemonError(code: .invalidPayload, message: "Frame exceeds max size")
        }
        var frame = Data(capacity: 4 + body.count)
        var len = UInt32(body.count).bigEndian
        withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }

    /// Decode a single envelope from the body bytes (length prefix already
    /// stripped by the transport layer).
    static func decode(_ body: Data) throws -> DaemonEnvelope {
        try decoder.decode(DaemonEnvelope.self, from: body)
    }
}
