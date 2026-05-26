// ChatViewDiagnostics.swift — Lightweight instrumentation for tracking the
// "blank white chat pane" class of bugs.
// Location: Sources/Biscuits/v2/Diagnostics/
//
// Three independent signals, all designed so they cannot lag the app:
//
//   1. Mount/unmount log — a single line appended to
//      `~/Library/Logs/Biscuits/chatview.log` each time `ChatView.body`
//      mounts or unmounts. Rare events; disk I/O is negligible.
//
//   2. Main-thread watchdog — a `Timer.scheduledTimer` fires every 500 ms
//      on the main runloop. It only ever captures `Date()` and compares
//      the delta to the previous tick. If the gap is >1.0 s the main
//      actor has been blocked for that long — log a STALL line with
//      the duration. Total overhead: one Date() comparison per 500 ms.
//
//   3. `OSSignposter` intervals — zero runtime overhead unless the user
//      opens Instruments.app and points it at this app's signposts.
//      Wraps `AssistantService.send` (the whole agent turn) and
//      `MulticastDelegate.invoke` (delegate fanout). Call sites use
//      `Diagnostics.signposter.beginInterval(...)` /
//      `Diagnostics.signposter.endInterval(...)` which the compiler
//      inlines to no-ops when signposts aren't being collected.
//
// None of this writes to disk on the per-token hot path. os_log is async
// and batched by the OS; signposts are lock-free. The only disk writes
// are mount, unmount, and stall — which are supposed to be rare.

import Foundation
import os

@MainActor
enum ChatViewDiagnostics {

    // MARK: - Signpost (Instruments-readable, effectively zero overhead)

    /// Single shared signposter. Use
    /// `ChatViewDiagnostics.signposter.beginInterval("<name>", id: <id>)` to
    /// open an interval, `endInterval("<name>", <state>)` to close it.
    /// Calls become no-ops when the app is not being profiled.
    static let signposter = OSSignposter(
        subsystem: "com.biscuits.app",
        category: "diagnostics"
    )

    // MARK: - Log file

    /// Path to the persistent log. Created lazily on first write.
    private static let logURL: URL = {
        let dir = FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Biscuits", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("chatview.log", isDirectory: false)
    }()

    /// Format a timestamp for the log. Using ISO8601 keeps lines grep-able.
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func append(_ line: String) {
        let full = "\(isoFormatter.string(from: Date()))  \(line)\n"
        guard let data = full.data(using: .utf8) else { return }
        // `FileHandle(forWritingTo:)` appends when we seek to end. Open
        // fresh each time — rare event, cheaper than keeping a handle
        // open across the app lifetime and worrying about close ordering.
        if !FileManager.default.fileExists(atPath: logURL.path) {
            try? Data().write(to: logURL)
        }
        if let handle = try? FileHandle(forWritingTo: logURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }

    // MARK: - Mount / unmount

    static func recordMount() {
        append("MOUNT  ChatView.body onAppear")
        BiscuitsLog.diagnostics.info("ChatView mounted")
        startWatchdog()
    }

    static func recordUnmount() {
        append("UNMOUNT ChatView.body onDisappear")
        BiscuitsLog.diagnostics.info("ChatView unmounted")
    }

    // MARK: - Main-thread watchdog

    private static var watchdogTimer: Timer?
    private static var lastTick: Date = Date()

    /// Start the main-thread stall watchdog. Idempotent — safe to call on
    /// every ChatView mount. If the timer doesn't fire within 1.0 s of
    /// its scheduled tick, the main runloop was blocked for that long:
    /// write a STALL line with the exact duration. This is the direct
    /// fingerprint of the "blank chat pane" bug class.
    static func startWatchdog() {
        guard watchdogTimer == nil else { return }
        lastTick = Date()
        let timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in
                let now = Date()
                let delta = now.timeIntervalSince(lastTick)
                if delta > 1.0 {
                    let line = String(
                        format: "STALL  main runloop blocked for %.3fs",
                        delta
                    )
                    append(line)
                    BiscuitsLog.diagnostics.warning("main-thread stall: \(delta, format: .fixed(precision: 3))s")
                }
                lastTick = now
            }
        }
        // Add to .common so it fires during sheet presentations / scrolling
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
        append("WATCHDOG start")
    }

    static func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        append("WATCHDOG stop")
    }
}
