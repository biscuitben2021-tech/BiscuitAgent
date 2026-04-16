import Foundation

// MARK: - Workspace Settings

struct IDEWorkspaceSettings: Codable, Equatable {
    var indentSize: Int = 4
    var useTabs: Bool = false
    var encoding: String = "utf-8"
    var lineEnding: String = "lf"
    var excludePatterns: [String] = [".git", "node_modules", ".DS_Store", "__pycache__", ".build"]
    var fileAssociations: [String: String] = [:]

    var description: String {
        """
        Indent: \(useTabs ? "tabs" : "\(indentSize) spaces")
        Encoding: \(encoding)
        Line ending: \(lineEnding)
        Exclude: \(excludePatterns.joined(separator: ", "))
        """
    }
}

// MARK: - Workspace

final class IDEWorkspace {
    let bridge: LinuxBridge
    var rootPath: String?
    var settings = IDEWorkspaceSettings()
    var recentFiles: [String] = []
    var bookmarks: [String] = []

    private let maxRecentFiles = 20

    init(bridge: LinuxBridge) {
        self.bridge = bridge
    }

    func open(rootPath: String) {
        self.rootPath = rootPath
    }

    func trackRecentFile(_ path: String) {
        recentFiles.removeAll { $0 == path }
        recentFiles.insert(path, at: 0)
        if recentFiles.count > maxRecentFiles { recentFiles = Array(recentFiles.prefix(maxRecentFiles)) }
    }

    func info() -> String {
        guard let root = rootPath else { return "No workspace open. Use ide_workspace_open to open a folder." }
        var lines = ["Workspace: \(root)"]
        lines.append(settings.description)
        if !recentFiles.isEmpty {
            lines.append("\nRecent files:")
            for f in recentFiles.prefix(10) { lines.append("  \(f)") }
        }
        if !bookmarks.isEmpty {
            lines.append("\nBookmarks:")
            for b in bookmarks { lines.append("  \(b)") }
        }
        return lines.joined(separator: "\n")
    }

    func updateSettings(indentSize: Int?, useTabs: Bool?, encoding: String?, excludePatterns: String?) -> String {
        var changed: [String] = []
        if let v = indentSize { settings.indentSize = max(1, min(v, 8)); changed.append("indent_size=\(settings.indentSize)") }
        if let v = useTabs { settings.useTabs = v; changed.append("use_tabs=\(v)") }
        if let v = encoding { settings.encoding = v; changed.append("encoding=\(v)") }
        if let v = excludePatterns {
            settings.excludePatterns = v.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            changed.append("exclude_patterns=[\(settings.excludePatterns.joined(separator: ", "))]")
        }
        if changed.isEmpty { return "Current settings:\n\(settings.description)" }
        return "Updated: \(changed.joined(separator: ", "))\n\n\(settings.description)"
    }

    func shouldExclude(_ path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return settings.excludePatterns.contains { pattern in
            if pattern.hasPrefix("*.") { return name.hasSuffix(String(pattern.dropFirst())) }
            return name == pattern || path.contains("/\(pattern)/")
        }
    }

    // MARK: - Test Command Detection

    /// One detected test command and the parser flavour the harness should use
    /// for the runner's stdout. The flavour drives which regexes parse pass/fail
    /// counts — pytest's "5 passed, 1 failed" is nothing like swift test's
    /// "Test Suite ... passed" lines.
    struct DetectedTestCommand: Equatable {
        enum Flavour: String {
            case swift          // swift test
            case node           // npm/yarn test (jest, mocha, vitest)
            case pytest         // pytest
            case cargo          // cargo test
            case go             // go test
            case ruby           // rspec / rake test
            case generic        // unknown — falls back to exit-code only
        }
        let command: String
        let flavour: Flavour
        let markerFile: String   // the file we discovered to pick this command
    }

    /// Probe the workspace root for the first build/manifest file we recognise
    /// and return the canonical test command for that ecosystem. Returns nil
    /// when no workspace is open or no marker file is present.
    ///
    /// Order matters: a polyglot repo (e.g. a Swift project with a node tooling
    /// folder) should prefer the language whose marker is at the workspace root,
    /// so we walk a fixed list rather than racing checks in parallel.
    func detectTestCommand() async -> DetectedTestCommand? {
        guard let root = rootPath else { return nil }

        // (markerFile, command, flavour) tuples in priority order. The first
        // marker that exists wins.
        let probes: [(marker: String, command: String, flavour: DetectedTestCommand.Flavour)] = [
            ("Package.swift",   "cd '\(root)' && swift test 2>&1",                                           .swift),
            ("Cargo.toml",      "cd '\(root)' && cargo test --quiet 2>&1",                                   .cargo),
            ("go.mod",          "cd '\(root)' && go test ./... 2>&1",                                        .go),
            ("pyproject.toml",  "cd '\(root)' && pytest -q --tb=no 2>&1",                                    .pytest),
            ("pytest.ini",      "cd '\(root)' && pytest -q --tb=no 2>&1",                                    .pytest),
            ("setup.py",        "cd '\(root)' && pytest -q --tb=no 2>&1",                                    .pytest),
            ("package.json",    "cd '\(root)' && npm test --silent 2>&1",                                    .node),
            ("Gemfile",         "cd '\(root)' && bundle exec rspec --format progress 2>&1",                  .ruby)
        ]

        for probe in probes {
            let check = await bridge.exec(
                "test -f '\(root)/\(probe.marker)' && echo YES || echo NO",
                timeout: 5
            )
            if check.stdout.contains("YES") {
                return DetectedTestCommand(
                    command: probe.command,
                    flavour: probe.flavour,
                    markerFile: probe.marker
                )
            }
        }
        return nil
    }
}
