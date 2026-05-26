import Foundation

// MARK: - Agent Catalog
// Loads, indexes, and searches all collaboration agent definitions from disk.
// Agents are loaded from ~/Library/Application Support/Biscuits/v2/Agents/.
// On first launch, agents are copied from the bundled source directory.

@MainActor
final class AgentCatalog: ObservableObject {
    @Published private(set) var agents: [CollaborationAgent] = []
    @Published private(set) var divisions: [AgentDivision] = []
    @Published private(set) var isLoaded = false

    private let agentsDirectory: URL
    private let sourceDirectory: URL?

    /// - Parameters:
    ///   - agentsDirectory: Where agents are stored at runtime (App Support).
    ///   - sourceDirectory: Where to copy agents from on first launch (bundled directory).
    init(agentsDirectory: URL, sourceDirectory: URL? = nil) {
        self.agentsDirectory = agentsDirectory
        self.sourceDirectory = sourceDirectory
    }

    // MARK: - Loading

    /// Scan the agents directory and load all agent definitions.
    func loadAll() async {
        // Copy from source if the agents directory is empty
        await copySourceIfNeeded()

        var loadedAgents: [CollaborationAgent] = []
        let fm = FileManager.default

        guard let enumerator = fm.enumerator(
            at: agentsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            BiscuitsLog.assistant.warning("Could not enumerate agents directory: \(self.agentsDirectory.path)")
            isLoaded = true
            return
        }

        // Canonicalise the agents directory once so we can verify every loaded
        // file lives strictly underneath it. Resolves symlinks so a `..`-bearing
        // canonical comparison can't be tricked by an intermediate link.
        let canonicalRoot = URL(fileURLWithPath: agentsDirectory.path)
            .resolvingSymlinksInPath().standardizedFileURL.path

        while let fileURL = enumerator.nextObject() as? URL {
            guard fileURL.pathExtension == "md" else { continue }
            guard shouldInclude(fileURL) else { continue }

            // BUG FIX (path traversal): the agents directory lives under the
            // user's `~/Library/Application Support/Biscuits/v2/Agents/` and is
            // user-writable. A symlink (or symlinked subdir) placed inside it
            // would otherwise let `FileManager.enumerator` walk into arbitrary
            // filesystem locations and parse any `.md` it finds as agent
            // markdown — handing the resulting (attacker-controlled) prompt
            // body straight into every system prompt. Skip symlinked files
            // and verify each survivor resolves to a path inside the agents
            // directory.
            let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            let resolvedPath = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedPath.hasPrefix(canonicalRoot + "/") || resolvedPath == canonicalRoot else { continue }

            // Derive division from the parent directory name
            let division = fileURL.deletingLastPathComponent().lastPathComponent
            guard division != "Agents" else { continue } // Skip files at root level

            if let agent = AgentMarkdownParser.parse(url: fileURL, division: division) {
                loadedAgents.append(agent)
            }
        }

        // Sort agents by division then name
        loadedAgents.sort { ($0.division, $0.name) < ($1.division, $1.name) }

        // Group into divisions
        let grouped = Dictionary(grouping: loadedAgents) { $0.division }
        let divs = grouped.map { key, agents in
            AgentDivision(
                id: key,
                displayName: key.capitalized.replacingOccurrences(of: "_", with: " "),
                agents: agents
            )
        }.sorted { $0.displayName < $1.displayName }

        self.agents = loadedAgents
        self.divisions = divs
        self.isLoaded = true

        BiscuitsLog.assistant.info("Loaded \(loadedAgents.count) collaboration agents across \(divs.count) divisions")
    }

    // MARK: - Lookup

    func agent(byID id: String) -> CollaborationAgent? {
        agents.first { $0.id == id }
    }

    func agents(inDivision division: String) -> [CollaborationAgent] {
        agents.filter { $0.division == division }
    }

    /// Search agents by name, description, or vibe.
    func search(query: String) -> [CollaborationAgent] {
        guard !query.isEmpty else { return agents }
        let lower = query.lowercased()
        return agents.filter {
            $0.name.lowercased().contains(lower) ||
            $0.description.lowercased().contains(lower) ||
            $0.vibe.lowercased().contains(lower) ||
            $0.division.lowercased().contains(lower)
        }
    }

    // MARK: - First Launch Copy

    /// Copy agent files from source directory to the App Support agents directory on first launch.
    private func copySourceIfNeeded() async {
        let fm = FileManager.default

        // Check if agents directory already has agent subdirectories
        if let contents = try? fm.contentsOfDirectory(at: agentsDirectory, includingPropertiesForKeys: nil),
           contents.contains(where: { $0.hasDirectoryPath }) {
            return // Already populated
        }

        guard let source = sourceDirectory, fm.fileExists(atPath: source.path) else {
            BiscuitsLog.assistant.info("No source directory for agents — skipping copy")
            return
        }

        BiscuitsLog.assistant.info("Copying agents from \(source.path) to \(self.agentsDirectory.path)")

        guard let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return }

        // BUG FIX (path traversal on copy): the agents directory is
        // user-controlled. Even though the bundle source is trusted, the
        // computed destination must never escape `agentsDirectory` via a
        // `..`-bearing relative path. Canonicalise the destination root once
        // and refuse copies whose final path doesn't live underneath it.
        let canonicalDestRoot = URL(fileURLWithPath: agentsDirectory.path)
            .resolvingSymlinksInPath().standardizedFileURL.path

        while let fileURL = enumerator.nextObject() as? URL {
            // Skip symlinks inside the source — copying a link could either
            // smuggle attacker-controlled content (if the source dir is ever
            // user-editable in a future shipping configuration) or duplicate
            // unrelated files into the agents directory.
            let linkValues = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if linkValues?.isSymbolicLink == true { continue }

            // BUG FIX: `replacingOccurrences` replaces every match, not just
            // the prefix. If `source.path` happened to appear later in the
            // file URL (nested copy, symlink loop), inner copies would also
            // be stripped, producing a corrupted destination path. Use a
            // strict prefix strip.
            let sourcePath = source.path
            let relativePath: String
            if fileURL.path.hasPrefix(sourcePath) {
                relativePath = String(fileURL.path.dropFirst(sourcePath.count))
            } else {
                continue
            }
            let destURL = agentsDirectory.appendingPathComponent(relativePath)

            // Containment check: refuse any destination outside the agents root.
            let canonicalDest = destURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalDest.hasPrefix(canonicalDestRoot + "/") || canonicalDest == canonicalDestRoot else { continue }

            var isDir: ObjCBool = false
            fm.fileExists(atPath: fileURL.path, isDirectory: &isDir)

            if isDir.boolValue {
                try? fm.createDirectory(at: destURL, withIntermediateDirectories: true)
            } else if fileURL.pathExtension == "md" && shouldInclude(fileURL) {
                try? fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.copyItem(at: fileURL, to: destURL)
            }
        }
    }

    // MARK: - Helpers

    /// Filter out non-agent files (README, strategy docs, scripts, etc.).
    private func shouldInclude(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let path = url.path.lowercased()

        // Skip non-agent files
        let skipNames = ["readme.md", "contributing.md", "license.md", "changelog.md", "quickstart.md", "executive-brief.md"]
        if skipNames.contains(name) { return false }

        // Skip non-agent directories
        let skipDirs = ["/strategy/", "/scripts/", "/examples/", "/integrations/"]
        if skipDirs.contains(where: { path.contains($0) }) { return false }

        return true
    }
}
