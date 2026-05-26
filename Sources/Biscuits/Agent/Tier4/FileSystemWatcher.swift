// FileSystemWatcher.swift — actor-isolated FSEventStream wrapper
// (Tier 4 substrate per tooladd4-22-4:16plan.md §"Cross-cutting
// infrastructure", used by receipt_ingest_pipeline and form_filler).
//
// Semantics:
//   - Coalesced + debounced events via the FSEventStream latency param.
//   - Every watch persists to `<workspace>/.biscuits/fs_watches.json` so
//     the caller can `restoreAll()` on app launch. Handler closures do
//     NOT survive restart (they live in memory) — consumers that want
//     durable handlers run a small re-attachment pass in their init.
//   - Paths flow through `WorkspaceHandle.resolveSubpath` at watch time
//     so an agent-supplied path can't escape the workspace.
//
// Scope: intentionally small. This actor tracks the FSEventStream + the
// persistence file. The consumer decides what to DO with the events
// (e.g. `ReceiptIngestTool` OCRs every new PDF).

import Foundation
import CoreServices
#if canImport(Darwin)
import Darwin
#endif

/// Opaque handle returned by `watch`. Use to `unwatch`.
struct WatchID: Hashable, Codable {
    let value: String
    init(_ s: String = UUID().uuidString) { self.value = s }
}

/// Bitmask of events the consumer cares about. Defined as a Swift
/// option set so we don't leak FSEventStream raw constants into callers.
struct FSEventMask: OptionSet {
    let rawValue: UInt32
    static let created   = FSEventMask(rawValue: 1 << 0)
    static let modified  = FSEventMask(rawValue: 1 << 1)
    static let removed   = FSEventMask(rawValue: 1 << 2)
    static let renamed   = FSEventMask(rawValue: 1 << 3)
    static let any: FSEventMask = [.created, .modified, .removed, .renamed]
}

/// One coalesced event. `kind` is our typed flag; `rawFlags` exposes the
/// underlying FSEventStream flags for consumers that need more detail.
struct FSEvent {
    let path: String
    let kind: FSEventMask
    let rawFlags: FSEventStreamEventFlags
    let eventID: FSEventStreamEventId
}

actor FileSystemWatcher {
    /// Canonicalised workspace root path. The MainActor-bound
    /// `WorkspaceHandle.resolveSubpath` is called on the caller's side
    /// (usually a Tier 4 launch tool which is already @MainActor), and
    /// the already-resolved host URL is passed into `watch(resolvedPath:)`.
    /// This keeps the watcher actor free of MainActor cross-isolation.
    private let rootPath: String?

    /// Persistence: <root>/.biscuits/fs_watches.json
    private let persistenceRoot: URL?

    /// In-memory handler registry. The handler box is retained for the
    /// lifetime of the underlying FSEventStream.
    private var active: [WatchID: WatchRecord] = [:]

    /// Debounce period (ms). 200ms matches what Sublime/VS Code use for
    /// the same problem class.
    private let debounceLatencySeconds: CFTimeInterval = 0.2

    /// Construct from a workspace handle. The root URL is captured at
    /// init time — if the workspace is re-adopted, instantiate a fresh
    /// watcher.
    @MainActor
    init(workspace: WorkspaceHandle?) {
        if let ws = workspace {
            self.rootPath = ws.rootURL.path
            self.persistenceRoot = ws.rootURL.appendingPathComponent(".biscuits", isDirectory: true)
        } else {
            self.rootPath = nil
            self.persistenceRoot = nil
        }
    }

    // MARK: - Public API

    /// Begin watching a pre-resolved host path. The caller is responsible
    /// for routing through `WorkspaceHandle.resolveSubpath` first — the
    /// watcher sanity-checks containment against the recorded root but
    /// does NOT re-resolve symlinks.
    ///
    /// `handler` is called on a background queue with coalesced events.
    /// The returned `WatchID` is persisted so `loadPersisted()` after
    /// relaunch knows what to re-open. Handler closures themselves do
    /// NOT survive restart.
    @discardableResult
    func watch(resolvedPath: String,
               events: FSEventMask = .any,
               handler: @Sendable @escaping ([FSEvent]) async -> Void) throws -> WatchID {
        guard let rootPath else {
            throw NSError(domain: "FileSystemWatcher", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Workspace not adopted."])
        }
        // Containment check — the resolved path must sit under the root.
        // We use a conservative prefix + directory-boundary check to
        // avoid `/root/foo` matching `/roots/evil`.
        let rootComponents = (rootPath as NSString).pathComponents
        let pathComponents = (resolvedPath as NSString).pathComponents
        guard pathComponents.starts(with: rootComponents) else {
            throw NSError(domain: "FileSystemWatcher", code: 4,
                          userInfo: [NSLocalizedDescriptionKey:
                                     "Resolved path escapes workspace root."])
        }
        let id = WatchID()
        let record = WatchRecord(id: id, path: resolvedPath, events: events, handler: handler)
        try record.start(latency: debounceLatencySeconds)
        active[id] = record
        try persist()
        return id
    }

    /// Stop watching. Idempotent.
    func unwatch(_ id: WatchID) {
        active[id]?.stop()
        active.removeValue(forKey: id)
        try? persist()
    }

    /// Stop all active watches. Used on teardown or workspace reset.
    func unwatchAll() {
        for (_, r) in active { r.stop() }
        active.removeAll()
        try? persist()
    }

    /// Load persisted watches from disk and return their recorded paths.
    /// Caller is responsible for re-attaching handlers — we can't persist
    /// closures, so the consumer layer re-registers after reading the
    /// persistence snapshot.
    func loadPersisted() throws -> [PersistedWatch] {
        guard let url = try persistenceURL() else { return [] }
        if !FileManager.default.fileExists(atPath: url.path) { return [] }
        let data = try Data(contentsOf: url)
        return try BiscuitsStorage.makeDecoder().decode([PersistedWatch].self, from: data)
    }

    /// Clear the persistence file without tearing down active watches.
    /// Used during workspace adoption when the prior file may reference
    /// a different root.
    func clearPersistence() {
        if let url = try? persistenceURL() {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Persistence

    /// JSON-persisted shape (path + events mask + opaque id). Handlers
    /// do NOT round-trip — see class comment.
    struct PersistedWatch: Codable {
        let id: WatchID
        let path: String
        let eventsRaw: UInt32
    }

    private func persistenceURL() throws -> URL? {
        guard let dir = persistenceRoot else { return nil }
        // BUG FIX: narrow umask while creating the .biscuits dir so we
        // don't leave the agent's metadata directory at the user's default
        // permissive umask (commonly 0022 → 0755). Matches the same
        // belt-and-suspenders pattern used by every other sensitive
        // atomic-write site in the codebase.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: dir.path
        )
        return dir.appendingPathComponent("fs_watches.json", isDirectory: false)
    }

    private func persist() throws {
        guard let url = try persistenceURL() else { return }
        let snapshot: [PersistedWatch] = active.values.map {
            PersistedWatch(id: $0.id, path: $0.path, eventsRaw: $0.events.rawValue)
        }
        let data = try BiscuitsStorage.makeEncoder().encode(snapshot)
        // Atomic-write umask + setAttributes belt-and-suspenders per the canonical
        // pattern from fix #91 (and every drift-cleanup audit since). The umask
        // narrow ensures a brand-new temp file is born 0600; the post-write
        // setAttributes covers the overwrite-existing-file case where the prior
        // file might already sit at broader perms.
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path
        )
    }
}

// MARK: - Watch record (retained for FSEventStream callback lifetime)

/// Holds one FSEventStream + its handler. Not thread-safe on its own;
/// the owning `FileSystemWatcher` actor serializes all access.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `id`, `path`, `events`, and `handler` are all `let`-bound after
//    init.
//  - `stream: FSEventStreamRef?` is mutated only in `start(latency:)`
//    and `stop()`, both of which are called from the owning
//    `FileSystemWatcher` actor's isolated context. The FSEvent C
//    callback retains the stream pointer separately for its own
//    lifetime.
// All mutation is serialized by the owning `FileSystemWatcher` actor
// boundary; this Sendable conformance just lets the actor hold the
// record across isolation domains.
final class WatchRecord: @unchecked Sendable {
    let id: WatchID
    let path: String
    let events: FSEventMask
    let handler: @Sendable ([FSEvent]) async -> Void

    private var stream: FSEventStreamRef?

    init(id: WatchID,
         path: String,
         events: FSEventMask,
         handler: @Sendable @escaping ([FSEvent]) async -> Void) {
        self.id = id
        self.path = path
        self.events = events
        self.handler = handler
    }

    func start(latency: CFTimeInterval) throws {
        let paths = [path] as CFArray
        // BUG FIX (use-after-free): the prior code used
        // `Unmanaged.passUnretained(self).toOpaque()` for the FSEventStream
        // context info pointer, so the C callback's `takeUnretainedValue()`
        // could fire on the dispatch queue after the owning
        // `FileSystemWatcher` actor had already dropped its strong ref
        // (via `unwatch` -> `active.removeValue(forKey:)`), leaving the
        // callback dereferencing freed memory. We now hand the FSEventStream
        // its own retained reference via `passRetained` plus the standard
        // retain/release context callbacks, so the WatchRecord stays alive
        // for the full lifetime of the C stream regardless of when the
        // actor releases its dictionary entry. The matching release fires
        // on `FSEventStreamRelease(s)` inside `stop()`.
        let info = Unmanaged.passRetained(self).toOpaque()
        var ctx = FSEventStreamContext(
            version: 0,
            info: info,
            retain: fsEventRetain,
            release: fsEventRelease,
            copyDescription: nil
        )
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents |
                           kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(
            nil,
            fsEventCallback,
            &ctx,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else {
            // `FSEventStreamCreate` returned nil without taking ownership
            // of `info`, so the +1 from `passRetained` would leak. Balance
            // it here.
            Unmanaged<WatchRecord>.fromOpaque(info).release()
            throw NSError(domain: "FileSystemWatcher", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                                     "FSEventStreamCreate returned nil for \(path)"])
        }
        let queue = DispatchQueue(label: "FileSystemWatcher.\(id.value)",
                                  qos: .utility)
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        self.stream = s
    }

    func stop() {
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
        stream = nil
    }

    deinit {
        stop()
    }
}

// MARK: - C callback bridging

// FSEventStreamContext retain/release callbacks. Paired with `passRetained`
// in `WatchRecord.start(latency:)` so the FSEventStream owns its own +1 on
// the `WatchRecord` for the full stream lifetime. Without these the stream
// could fire its data callback on the dispatch queue while the actor has
// already dropped the dictionary entry — use-after-free in
// `takeUnretainedValue()`.
private let fsEventRetain: CFAllocatorRetainCallBack = { info in
    guard let info else { return nil }
    _ = Unmanaged<WatchRecord>.fromOpaque(info).retain()
    return info
}

private let fsEventRelease: CFAllocatorReleaseCallBack = { info in
    guard let info else { return }
    Unmanaged<WatchRecord>.fromOpaque(info).release()
}

private func fsEventCallback(
    streamRef: ConstFSEventStreamRef,
    clientCallBackInfo: UnsafeMutableRawPointer?,
    numEvents: Int,
    eventPaths: UnsafeMutableRawPointer,
    eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let info = clientCallBackInfo else { return }
    let rec = Unmanaged<WatchRecord>.fromOpaque(info).takeUnretainedValue()
    let pathsPtr = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
    var events: [FSEvent] = []
    for i in 0..<numEvents {
        let path = String(cString: pathsPtr[i])
        let raw = eventFlags[i]
        let id = eventIds[i]
        var kind: FSEventMask = []
        // Translate FSEventStream flags into our typed mask.
        if raw & UInt32(kFSEventStreamEventFlagItemCreated) != 0 {
            kind.insert(.created)
        }
        if raw & UInt32(kFSEventStreamEventFlagItemModified) != 0 {
            kind.insert(.modified)
        }
        if raw & UInt32(kFSEventStreamEventFlagItemRemoved) != 0 {
            kind.insert(.removed)
        }
        if raw & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 {
            kind.insert(.renamed)
        }
        // Apply the consumer's mask.
        if kind.intersection(rec.events).isEmpty { continue }
        events.append(FSEvent(path: path, kind: kind, rawFlags: raw, eventID: id))
    }
    if events.isEmpty { return }
    // Bridge into the async handler. We don't block the FSEvent dispatch
    // queue — if the handler is slow, events for the same watch queue up
    // naturally because FSEventStreamSetDispatchQueue uses a serial queue.
    let handler = rec.handler
    Task.detached { await handler(events) }
}
