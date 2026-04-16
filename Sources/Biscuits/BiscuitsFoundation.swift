import Foundation
import os.log

// MARK: - Storage

enum BiscuitsStorage {
    static func directory(named name: String) -> URL {
        // Fallback to ~/Library/Application Support if the system call returns empty (sandbox/permission edge case)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let base = appSupport.appendingPathComponent("Biscuits", isDirectory: true)
        let dir = base.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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
