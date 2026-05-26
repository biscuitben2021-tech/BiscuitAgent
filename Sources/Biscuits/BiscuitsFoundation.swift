import Foundation
import os.log

// MARK: - Storage

enum BiscuitsStorage {
    /// Single source of truth for every subsystem that asks "where do I
    /// store my JSON/SQLite/blob files?". ~90 call sites across the
    /// codebase go through here (memory graph, conversations, skills,
    /// plans, backups, training data, grounding, replays, etc.).
    ///
    /// Resolution:
    ///   1. If the user has picked an AgentOS root → use
    ///      `<AgentOSRoot>/.biscuits/<name>`. Everything lives inside
    ///      that one user-visible folder. Deleting it wipes all app state.
    ///   2. Otherwise fall back to the legacy Application Support path so
    ///      the app can still function pre-setup (the setup overlay
    ///      itself needs some storage for UserDefaults migration, etc.).
    ///
    /// This is the single change that makes "delete one folder → clean
    /// slate" actually true for file-based state.
    static func directory(named name: String) -> URL {
        let fm = FileManager.default
        let base: URL
        if AgentOSPaths.isConfigured {
            // `.biscuits` prefix makes it hidden in Finder by default,
            // so the user's AgentOS folder stays visually organized with
            // just `home/`, `documents/`, `code/`, etc. on top.
            base = AgentOSPaths.root.appendingPathComponent(".biscuits", isDirectory: true)
        } else {
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            base = appSupport.appendingPathComponent("Biscuits", isDirectory: true)
        }
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// The .biscuits meta-directory inside the current AgentOS root, when
    /// configured. Used by the setup migration + the "nuke everything"
    /// flow. Returns `nil` when unconfigured.
    static var appDataRoot: URL? {
        guard AgentOSPaths.isConfigured else { return nil }
        return AgentOSPaths.root.appendingPathComponent(".biscuits", isDirectory: true)
    }

    static func makeEncoder(prettyPrinted: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Logging

enum BiscuitsLog {
    static let storage = Logger(subsystem: "com.biscuits.app", category: "storage")
    static let assistant = Logger(subsystem: "com.biscuits.app", category: "assistant")
    static let plugin = Logger(subsystem: "com.biscuits.app", category: "plugin")
    static let vm = Logger(subsystem: "com.biscuits.app", category: "vm")
    static let mcp = Logger(subsystem: "com.biscuits.app", category: "mcp")
    static let gateway = Logger(subsystem: "com.biscuits.app", category: "gateway")
    static let speech = Logger(subsystem: "com.biscuits.app", category: "speech")
    static let memory = Logger(subsystem: "com.biscuits.app", category: "memory")
    static let hostControl = Logger(subsystem: "com.biscuits.app", category: "hostControl")
    static let email = Logger(subsystem: "com.biscuits.app", category: "email")
    static let models = Logger(subsystem: "com.biscuits.app", category: "models")
    static let learning = Logger(subsystem: "com.biscuits.app", category: "learning")
    static let autonomous = Logger(subsystem: "com.biscuits.app", category: "autonomous")
    static let security = Logger(subsystem: "com.biscuits.app", category: "security")
    static let diagnostics = Logger(subsystem: "com.biscuits.app", category: "diagnostics")
}

// MARK: - String Helpers

extension String {
    var trimmedBiscuitsValue: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
    var nilIfBiscuitsEmpty: String? {
        let t = trimmedBiscuitsValue
        return t.isEmpty ? nil : t
    }
}

// MARK: - Array Helpers

extension Array where Element: Hashable {
    func orderedUnique() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
