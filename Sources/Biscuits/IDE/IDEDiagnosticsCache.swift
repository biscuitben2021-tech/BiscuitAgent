// IDEDiagnosticsCache.swift — Per-URI cache of the latest diagnostics
// published by a language server, with async subscription support.
// Location: Sources/Biscuits/v2/IDE/
//
// When a server emits `textDocument/publishDiagnostics`, we stash the
// latest list keyed by URI. A SwiftUI view (or the agent's `lsp_diagnostics`
// tool) can read the current snapshot for any URI in O(1). Subscribers get
// an `AsyncStream` that replays the current snapshot on connect and then
// yields every future update for that URI.
//
// Threading: `actor` — heavy I/O type per the the project guardrails convention. All
// reads/writes serialise through the actor.

import Foundation

actor IDEDiagnosticsCache {

    /// Latest diagnostics per URI. Replaced whole-list each time the server
    /// publishes; LSP's `publishDiagnostics` notification always delivers the
    /// full list for a file, so any URI that's been silenced since the last
    /// publish will have an empty array here, not a stale one.
    private var snapshots: [String: [LSPDiagnostic]] = [:]

    /// Per-URI subscriber continuations. Keyed by URI so a file opened in
    /// two editor tabs only walks its own subscriber list on publish.
    private var subscribers: [String: [UUID: AsyncStream<[LSPDiagnostic]>.Continuation]] = [:]

    /// Fan-out subscribers that want every URI's diagnostics. Used by the
    /// "Problems" panel that shows a global list.
    private var globalSubscribers: [UUID: AsyncStream<(String, [LSPDiagnostic])>.Continuation] = [:]

    // MARK: - Write

    /// Store the latest diagnostics for a URI and fan out to subscribers.
    /// Called by the `IDELanguageServer` notification handler.
    func publish(uri: String, diagnostics: [LSPDiagnostic]) {
        snapshots[uri] = diagnostics

        if let perURI = subscribers[uri] {
            for continuation in perURI.values {
                continuation.yield(diagnostics)
            }
        }
        for continuation in globalSubscribers.values {
            continuation.yield((uri, diagnostics))
        }
    }

    // MARK: - Read

    /// Snapshot of the diagnostics for a single URI, or an empty array if
    /// the server hasn't published anything for that file yet.
    func snapshot(for uri: String) -> [LSPDiagnostic] {
        snapshots[uri] ?? []
    }

    /// Snapshot of every URI with at least one published diagnostic.
    /// Sorted by URI for deterministic rendering.
    func allSnapshots() -> [(uri: String, diagnostics: [LSPDiagnostic])] {
        snapshots
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    /// Drop the cache for a URI. Called when a document is closed — the
    /// server will stop publishing for it, so any UI that kept observing
    /// would otherwise get stuck on the last snapshot.
    func clear(uri: String) {
        snapshots.removeValue(forKey: uri)
        if let perURI = subscribers[uri] {
            for continuation in perURI.values {
                continuation.yield([])
            }
        }
        for continuation in globalSubscribers.values {
            continuation.yield((uri, []))
        }
    }

    /// Wipe every snapshot and notify every subscriber. Called when the LSP
    /// subsystem is disabled at runtime so the UI doesn't keep showing old
    /// squiggles.
    func clearAll() {
        let urisToClear = Array(snapshots.keys)
        snapshots.removeAll()
        for uri in urisToClear {
            if let perURI = subscribers[uri] {
                for continuation in perURI.values {
                    continuation.yield([])
                }
            }
            for continuation in globalSubscribers.values {
                continuation.yield((uri, []))
            }
        }
    }

    // MARK: - Subscribe

    /// Subscribe to per-URI diagnostics updates. The stream replays the
    /// current snapshot immediately on connect so views don't have to make
    /// a separate "load then subscribe" call.
    func stream(for uri: String) -> AsyncStream<[LSPDiagnostic]> {
        let snapshot = snapshots[uri] ?? []
        let id = UUID()
        return AsyncStream<[LSPDiagnostic]> { continuation in
            continuation.yield(snapshot)
            if subscribers[uri] == nil { subscribers[uri] = [:] }
            subscribers[uri]?[id] = continuation
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                Task { await self.removeSubscriber(id: id, uri: uri) }
            }
        }
    }

    /// Subscribe to diagnostics for every URI. Yields `(uri, diagnostics)`
    /// pairs. Used by the global "Problems" panel.
    func globalStream() -> AsyncStream<(String, [LSPDiagnostic])> {
        let id = UUID()
        return AsyncStream<(String, [LSPDiagnostic])> { continuation in
            for (uri, diags) in snapshots where !diags.isEmpty {
                continuation.yield((uri, diags))
            }
            globalSubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                Task { await self.removeGlobalSubscriber(id: id) }
            }
        }
    }

    private func removeSubscriber(id: UUID, uri: String) {
        subscribers[uri]?.removeValue(forKey: id)
        if subscribers[uri]?.isEmpty == true {
            subscribers.removeValue(forKey: uri)
        }
    }

    private func removeGlobalSubscriber(id: UUID) {
        globalSubscribers.removeValue(forKey: id)
    }
}
