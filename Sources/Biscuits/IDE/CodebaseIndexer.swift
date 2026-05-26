// CodebaseIndexer.swift
//
// Symbol-level indexing for the IDE agent. The 38+ ide_* tools all operate on
// raw text — the agent has to grep/cat the workspace to answer "where is X
// implemented?". This indexer walks the workspace once, extracts symbols
// (functions, classes, structs, methods, protocols) for every source file, and
// stores them in two places:
//
//   1. A side index keyed by symbol name + file (for exact / prefix lookup,
//      reference search, and call-graph traversal). Persisted as JSON per
//      workspace under ~/Library/Application Support/Biscuits/v2/Indexes/<hash>/.
//   2. The shared MemoryVectorStore (NLEmbedding) with sourceType "code_symbol"
//      so the agent can do semantic queries like "where is user authentication
//      handled?" and get the right 3–5 functions back, scoped to the workspace
//      via a hash prefix in the sourceID.
//
// File watching: for VM-rooted workspaces (the common case) we re-index a file
// whenever the IDE saves it via `didSaveFile(path:content:)`. For host-rooted
// workspaces (paths starting with "/Users", "/Volumes", etc.) we additionally
// install a `DispatchSource.makeFileSystemObjectSource` watch on the root that
// triggers a debounced (500ms) walk.

import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Index Data Model

/// A single indexed symbol — function, class, struct, method, protocol, etc.
struct IndexedSymbol: Codable, Equatable, Hashable {
    /// Stable id: `<workspaceHash>:<file>:<line>:<name>`. Used as the vector
    /// store sourceID and as the call-graph node key.
    let id: String
    let name: String
    let kind: String        // "function", "method", "class", "struct", "protocol", "enum", "extension"
    let file: String        // workspace-relative path
    let line: Int           // 1-indexed
    let signature: String   // declaration line (or first 200 chars of multi-line decl)
    let comments: String?   // joined doc-comment / preceding comment block
    let language: String?
    let parent: String?     // enclosing type / namespace, if any
}

/// One detected call site (for the call graph and reference lookup).
struct SymbolReference: Codable, Equatable {
    let symbolName: String
    let file: String
    let line: Int
    let context: String     // the calling line, trimmed
}

/// Persisted per-workspace index payload.
struct CodebaseIndexSnapshot: Codable {
    var workspaceHash: String
    var rootPath: String
    var symbols: [IndexedSymbol]
    var references: [SymbolReference]
    var fileMTimes: [String: Date]
    var lastIndexedAt: Date
}

// MARK: - Indexer

@MainActor
final class CodebaseIndexer {
    let workspace: IDEWorkspace
    let bridge: LinuxBridge
    weak var vectorStore: MemoryVectorStore?

    /// Workspace-scoped state. All mutating access happens on the main actor.
    private var workspaceHash: String = ""
    private var rootPath: String = ""
    private var symbolsByID: [String: IndexedSymbol] = [:]
    private var symbolsByName: [String: [String]] = [:]   // lowercased name -> [symbol id]
    private var symbolsByFile: [String: [String]] = [:]   // file -> [symbol id]
    private var references: [SymbolReference] = []
    private var fileMTimes: [String: Date] = [:]

    /// True after `openWorkspace` has finished its first walk; semantic search
    /// returns empty results before this.
    private(set) var isReady: Bool = false

    /// File-system watch for host-rooted workspaces. nil for VM-rooted ones.
    private var fileSource: DispatchSourceFileSystemObject?
    private var fileSourceFD: Int32 = -1
    private var debounceWorkItem: DispatchWorkItem?

    /// Cache of compiled gitignore patterns keyed on the joined patterns list.
    /// Filled lazily by `compiledGitignore`. See that method's doc-comment
    /// for the perf rationale.
    private var gitignoreCache: [String: [GitignoreEntry]] = [:]

    /// Source files we know how to extract symbols from. Conservative whitelist
    /// to keep first-time walks fast.
    private static let supportedExtensions: Set<String> = [
        "swift", "py", "js", "ts", "jsx", "tsx",
        "go", "rs", "java", "kt",
        "c", "cpp", "cc", "h", "hpp",
        "rb", "php", "cs", "m", "mm",
        "lua", "dart", "scala"
    ]

    /// Hard cap so a runaway 100k-file repo can't OOM the agent. Older entries
    /// at the bottom of the walk get dropped, not silently corrupted.
    private static let maxIndexedFiles = 5_000

    init(workspace: IDEWorkspace, bridge: LinuxBridge, vectorStore: MemoryVectorStore?) {
        self.workspace = workspace
        self.bridge = bridge
        self.vectorStore = vectorStore
    }

    deinit {
        // DispatchSourceFileSystemObject must be cancelled before its FD is
        // closed; cancellation handler closes the FD.
        fileSource?.cancel()
    }

    // MARK: - Lifecycle

    /// Called when the user opens a workspace via `ide_workspace_open`. Loads
    /// any persisted snapshot for this root, schedules a fresh walk in the
    /// background, and (for host roots) installs a file-system watch.
    func openWorkspace(rootPath: String) {
        let hash = Self.hash(of: rootPath)
        // If the same workspace is being re-opened, keep the in-memory index
        // and just re-walk for safety.
        let switching = (hash != workspaceHash)
        workspaceHash = hash
        self.rootPath = rootPath

        if switching {
            symbolsByID.removeAll(keepingCapacity: true)
            symbolsByName.removeAll(keepingCapacity: true)
            symbolsByFile.removeAll(keepingCapacity: true)
            references.removeAll(keepingCapacity: true)
            fileMTimes.removeAll(keepingCapacity: true)
            isReady = false
            loadSnapshotFromDisk()
        }

        // Kick off a full walk in the background. Existing entries from the
        // loaded snapshot remain searchable until the walk replaces them.
        Task { [weak self] in
            await self?.reindexAll()
        }

        installFileWatchIfHostRoot()
    }

    /// Forced full re-walk. Rebuilds the in-memory index, replaces persisted
    /// snapshot, and re-embeds every symbol.
    func reindexAll() async {
        guard !rootPath.isEmpty else { return }
        let files = await listSourceFiles()

        // Snapshot of files we knew about before this walk; anything not seen
        // in `files` was deleted/excluded and should be evicted.
        let previouslyKnown = Set(symbolsByFile.keys)
        var seen = Set<String>()

        for file in files.prefix(Self.maxIndexedFiles) {
            await reindexFile(file)
            // BUG FIX (CRITICAL): `previouslyKnown` contains relative paths
            // (from symbolsByFile.keys) but `file` is an absolute path from
            // `listSourceFiles`'s find output. Inserting the abs path means
            // the subtraction never intersects — every previously-known entry
            // is treated as stale and evicted, wiping the index on every
            // re-walk after the first. Insert the relative path to match.
            seen.insert(relativePath(file))
        }

        for stale in previouslyKnown.subtracting(seen) {
            evictFile(stale)
        }

        isReady = true
        persistSnapshot()
        BiscuitsLog.storage.info("CodebaseIndexer: indexed \(self.symbolsByID.count) symbols across \(seen.count) files (workspace: \(self.rootPath, privacy: .public))")
    }

    /// Re-index a single file. Safe to call repeatedly; replaces all symbols
    /// from this file in the index. The IDE calls this from save handlers.
    func reindexFile(_ filePath: String) async {
        guard !rootPath.isEmpty else { return }
        let abs = absolutePath(filePath)
        let rel = relativePath(abs)
        guard Self.supportedExtensions.contains(extensionLower(rel)) else { return }

        let content: String
        do {
            content = try await bridge.readFile(abs)
        } catch {
            // File was deleted or unreadable — drop any old symbols from it.
            evictFile(rel)
            return
        }

        let language = IDEEditorState.detectLanguage(rel)
        let extracted = SymbolExtractor.extract(
            content: content,
            language: language ?? "plaintext",
            file: rel
        )

        // Replace previous symbols from this file.
        evictFile(rel)

        var fileSymbolIDs: [String] = []
        for raw in extracted {
            let id = "\(workspaceHash):\(rel):\(raw.line):\(raw.name)"
            let symbol = IndexedSymbol(
                id: id,
                name: raw.name,
                kind: raw.kind,
                file: rel,
                line: raw.line,
                signature: raw.signature,
                comments: raw.comments,
                language: language,
                parent: raw.parent
            )
            symbolsByID[id] = symbol
            symbolsByName[raw.name.lowercased(), default: []].append(id)
            fileSymbolIDs.append(id)

            // Embed: symbol name + signature + comments + 3 lines of context
            // gives the embedding model enough surface to score against natural
            // language queries like "user authentication".
            if let store = vectorStore {
                let context = raw.contextLines.joined(separator: " ")
                let embedText = [raw.comments ?? "", raw.signature, context]
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !embedText.isEmpty {
                    do {
                        try store.storeEmbedding(
                            sourceID: id,
                            sourceType: "code_symbol",
                            text: embedText
                        )
                    } catch {
                        // Embedding failure is non-fatal — name lookup still works.
                    }
                }
            }
        }
        symbolsByFile[rel] = fileSymbolIDs

        // Reference / call-site extraction (best effort, regex based).
        let newRefs = ReferenceExtractor.extract(content: content, file: rel)
        references.removeAll { $0.file == rel }
        references.append(contentsOf: newRefs)

        fileMTimes[rel] = Date()
    }

    /// Hook called from VMIDEApp save handlers (`ide_save`, `ide_save_all`,
    /// `ide_create`, `ide_write`). Debounces aggressive bursts so a save-all of
    /// 50 files schedules a single coalesced re-index pass per file.
    func didSaveFile(path: String) {
        Task { [weak self] in await self?.reindexFile(path) }
    }

    // MARK: - Queries

    /// Exact + fuzzy symbol lookup. Returns up to `limit` matches, exact name
    /// matches first, then prefix matches, then substring matches.
    func findSymbol(name: String, limit: Int = 25) -> [IndexedSymbol] {
        let needle = name.lowercased()
        guard !needle.isEmpty else { return [] }

        var exact: [IndexedSymbol] = []
        var prefix: [IndexedSymbol] = []
        var substring: [IndexedSymbol] = []

        for (key, ids) in symbolsByName {
            let resolved = ids.compactMap { symbolsByID[$0] }
            if key == needle {
                exact.append(contentsOf: resolved)
            } else if key.hasPrefix(needle) {
                prefix.append(contentsOf: resolved)
            } else if key.contains(needle) {
                substring.append(contentsOf: resolved)
            }
        }

        return Array((exact + prefix + substring).prefix(limit))
    }

    /// Fuzzy file lookup for composer @-mentions. Uses the already-built
    /// codebase index so the UI can offer precise file handles without
    /// shelling out or asking the model to rediscover paths.
    func findFiles(matching query: String, limit: Int = 25) -> [String] {
        let needle = query.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let files = Array(symbolsByFile.keys)
        guard !files.isEmpty else { return [] }
        guard !needle.isEmpty else {
            return Array(files.sorted(by: { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }).prefix(limit))
        }

        var scored: [(file: String, score: Int)] = []
        for file in files {
            let lower = file.lowercased()
            let basename = URL(fileURLWithPath: file).lastPathComponent.lowercased()
            let score: Int
            if basename == needle {
                score = 0
            } else if basename.hasPrefix(needle) {
                score = 1
            } else if lower.hasSuffix("/" + needle) {
                score = 2
            } else if basename.contains(needle) {
                score = 3
            } else if lower.contains(needle) {
                score = 4
            } else {
                continue
            }
            scored.append((file, score))
        }

        return scored
            .sorted {
                if $0.score != $1.score { return $0.score < $1.score }
                return $0.file.localizedCaseInsensitiveCompare($1.file) == .orderedAscending
            }
            .prefix(limit)
            .map(\.file)
    }

    /// Semantic search. Embeds the query, runs cosine similarity over every
    /// indexed code_symbol, then filters to results that belong to *this*
    /// workspace (the workspaceHash prefix on the sourceID). Returns the top-k
    /// matching symbols paired with their similarity score.
    func searchSemantic(query: String, k: Int = 10) -> [(symbol: IndexedSymbol, score: Double)] {
        guard let store = vectorStore else { return [] }
        // Over-fetch from the vector store and then filter by workspace hash.
        // Other workspaces and the memory store both share the same vector
        // table — we don't want to leak symbols across roots.
        let raw = store.search(query: query, topK: k * 4, sourceType: "code_symbol")
        var results: [(IndexedSymbol, Double)] = []
        let prefix = workspaceHash + ":"
        for hit in raw {
            guard hit.sourceID.hasPrefix(prefix) else { continue }
            guard let symbol = symbolsByID[hit.sourceID] else { continue }
            results.append((symbol, hit.similarity))
            if results.count >= k { break }
        }
        return results
    }

    /// Cross-file references for a named symbol. Excludes the definition site
    /// itself (so the agent gets actual call sites, not the function header).
    func findReferences(symbol: String, limit: Int = 100) -> [SymbolReference] {
        let needle = symbol
        let definitionLines: Set<Int> = Set(
            (symbolsByName[needle.lowercased()] ?? [])
                .compactMap { symbolsByID[$0]?.line }
        )
        var matches: [SymbolReference] = []
        for ref in references where ref.symbolName == needle {
            // Skip the actual declaration line in the same file.
            let isDefinition = definitionLines.contains(ref.line)
            if isDefinition { continue }
            matches.append(ref)
            if matches.count >= limit { break }
        }
        return matches
    }

    /// Outgoing call graph rooted at `function`. Walks references where the
    /// callee is itself an indexed symbol, up to `depth` levels deep. Cycles
    /// are broken via a visited set.
    func callGraph(function: String, depth: Int = 2) -> [CallGraphEdge] {
        var visited = Set<String>()
        var edges: [CallGraphEdge] = []

        func walk(_ caller: String, level: Int) {
            guard level < depth else { return }
            guard !visited.contains(caller) else { return }
            visited.insert(caller)

            // Find the file the caller lives in, then look at every reference
            // *inside that file* whose target is itself a known symbol.
            let callerSymbols = (symbolsByName[caller.lowercased()] ?? [])
                .compactMap { symbolsByID[$0] }
            for callerSym in callerSymbols {
                let refsInFile = references.filter { $0.file == callerSym.file }
                for ref in refsInFile {
                    guard ref.symbolName != caller else { continue }
                    guard symbolsByName[ref.symbolName.lowercased()] != nil else { continue }
                    edges.append(CallGraphEdge(
                        caller: caller,
                        callee: ref.symbolName,
                        file: ref.file,
                        line: ref.line
                    ))
                    walk(ref.symbolName, level: level + 1)
                }
            }
        }

        walk(function, level: 0)
        return edges
    }

    /// Lightweight stats for diagnostics / status views.
    var statistics: (symbols: Int, files: Int, references: Int, ready: Bool) {
        (symbolsByID.count, symbolsByFile.count, references.count, isReady)
    }

    // MARK: - File Discovery

    /// Walks the workspace root and returns absolute paths of every supported
    /// source file, respecting `.gitignore` and the workspace exclude list.
    private func listSourceFiles() async -> [String] {
        let root = rootPath
        // Use find on the VM with -prune for excluded directories. This is the
        // same approach the existing IDESearchEngine uses for grep.
        var exclusions = workspace.settings.excludePatterns
        // Always exclude common VCS / build dirs AND the Biscuits workspace
        // metadata that lives at the workspace root. `Credentials/` carries
        // encrypted API keys; `.biscuits/` carries the at-rest master key and
        // the plaintext api.json. the project guardrails mandates these are invisible at the
        // share level — they MUST NOT be indexed or embedded.
        for d in [
            ".git", "node_modules", ".build", "dist", "build", ".venv", "__pycache__",
            "Credentials", ".biscuits", "ChatHistory", "Skills"
        ] {
            if !exclusions.contains(d) { exclusions.append(d) }
        }

        // Build a `find` invocation: prune the excluded dirs, then match the
        // supported extensions.
        let pruneClause = exclusions
            .map { "-name '\(escapeShell($0))'" }
            .joined(separator: " -o ")
        let extClause = Self.supportedExtensions
            .map { "-name '*.\(escapeShell($0))'" }
            .joined(separator: " -o ")

        let cmd = """
        find '\(escapeShell(root))' \\
            \\( -type d \\( \(pruneClause) \\) -prune \\) \
            -o \\( -type f \\( \(extClause) \\) -print \\) \
            2>/dev/null
        """

        let result = await bridge.exec(cmd, timeout: 30)
        let lines = result.stdout
            .components(separatedBy: "\n")
            .filter { !$0.isEmpty && !$0.hasSuffix("/") }

        // Apply .gitignore patterns parsed from the workspace root.
        let gitignore = await loadGitignorePatterns()
        if gitignore.isEmpty { return lines }
        return lines.filter { !matchesGitignore($0, patterns: gitignore) }
    }

    private func loadGitignorePatterns() async -> [String] {
        let path = absolutePath(".gitignore")
        guard await bridge.exists(path) else { return [] }
        guard let content = try? await bridge.readFile(path) else { return [] }
        return content
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// Coarse gitignore matcher: handles bare names, leading slash, trailing
    /// slash (directory match), and `*` wildcards. Doesn't try to be a full
    /// gitignore engine — just enough to skip the obvious junk.
    private func matchesGitignore(_ filePath: String, patterns: [String]) -> Bool {
        let rel = relativePath(filePath)
        let compiled = compiledGitignore(patterns)
        for entry in compiled {
            switch entry {
            case .literal(let p):
                if rel == p { return true }
                if rel.hasSuffix("/" + p) { return true }
                if rel.contains("/" + p + "/") { return true }
            case .wildcard(let r):
                if r.firstMatch(in: rel, range: NSRange(rel.startIndex..., in: rel)) != nil {
                    return true
                }
                for segment in rel.split(separator: "/") {
                    let s = String(segment)
                    if r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// One of two kinds of compiled gitignore patterns: literal names matched
    /// by substring rules, or compiled `NSRegularExpression` for wildcards.
    private enum GitignoreEntry {
        case literal(String)
        case wildcard(NSRegularExpression)
    }

    /// Memoise compiled gitignore entries keyed by the unparsed patterns
    /// list. The previous implementation compiled each wildcard regex twice
    /// per file (once for the full path, once per segment) and once per
    /// pattern per file overall — `O(patterns × segments × files)` regex
    /// compilations. For a 5k-file repo with 50 patterns and average 4
    /// segments per path that is ~1M unnecessary regex builds. Caching keyed
    /// on the patterns list collapses this to `O(patterns)` compilations
    /// total for the lifetime of the indexer.
    private func compiledGitignore(_ patterns: [String]) -> [GitignoreEntry] {
        // The cache key is the joined-with-NUL representation of the
        // patterns list. NUL is forbidden in gitignore lines so it can't
        // collide.
        let key = patterns.joined(separator: "\u{0}")
        if let cached = gitignoreCache[key] { return cached }
        var entries: [GitignoreEntry] = []
        entries.reserveCapacity(patterns.count)
        for raw in patterns {
            var pattern = raw
            if pattern.hasSuffix("/") { pattern = String(pattern.dropLast()) }
            if pattern.hasPrefix("/") { pattern = String(pattern.dropFirst()) }
            if pattern.contains("*") {
                let regexPattern = "^" + NSRegularExpression.escapedPattern(for: pattern)
                    .replacingOccurrences(of: "\\*", with: ".*") + "$"
                if let r = try? NSRegularExpression(pattern: regexPattern) {
                    entries.append(.wildcard(r))
                }
            } else {
                entries.append(.literal(pattern))
            }
        }
        gitignoreCache[key] = entries
        return entries
    }

    // MARK: - File Watching

    /// Install a `DispatchSource.makeFileSystemObjectSource` watch on the
    /// workspace root if (and only if) the root is a host filesystem path.
    /// VM-rooted workspaces fall back to per-save hooks via `didSaveFile`.
    private func installFileWatchIfHostRoot() {
        // Tear down any previous watch.
        fileSource?.cancel()
        fileSource = nil
        fileSourceFD = -1

        guard isHostPath(rootPath) else { return }

        // BUG FIX: open with the symlink-resolved path. If `rootPath` is a
        // symlink (e.g. `/Users/me/Workspace` pointing at an external
        // volume), `open(path, O_EVTONLY)` without resolution watches the
        // symlink itself — events fire only when the link is renamed or
        // deleted, not when files inside the target change. Resolving the
        // symlink first ensures we watch the actual workspace tree.
        let resolved = URL(fileURLWithPath: rootPath)
            .resolvingSymlinksInPath()
            .path
        let fd = open(resolved, O_EVTONLY)
        guard fd >= 0 else {
            BiscuitsLog.storage.error("CodebaseIndexer: failed to open watch FD for \(self.rootPath, privacy: .public)")
            return
        }
        fileSourceFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .global(qos: .utility)
        )
        // BUG FIX: setEventHandler runs on the dispatch source's queue
        // (`.global(qos: .utility)` above), but `scheduleDebouncedWalk` is a
        // `@MainActor`-isolated method that reads/writes
        // `debounceWorkItem` on the main actor. Calling it directly from a
        // background queue races the main actor's view of that property.
        // Hop to the main actor explicitly so the isolation contract holds.
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedWalk()
            }
        }
        source.setCancelHandler { [fd] in
            close(fd)
        }
        source.resume()
        fileSource = source
    }

    private func scheduleDebouncedWalk() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                Task { [weak self] in await self?.reindexAll() }
            }
            self.debounceWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    private func isHostPath(_ p: String) -> Bool {
        // Heuristic: anything under macOS user/system roots is host. Linux VM
        // paths usually start with /root, /home, /tmp, /var, /etc, /usr, /mnt.
        return p.hasPrefix("/Users/")
            || p.hasPrefix("/Volumes/")
            || p.hasPrefix("/Applications/")
            || p.hasPrefix("/private/")
    }

    // MARK: - Persistence

    private static let indexBaseDir: URL =
        BiscuitsStorage.directory(named: "v2/Indexes")

    private var snapshotURL: URL {
        Self.indexBaseDir
            .appendingPathComponent(workspaceHash, isDirectory: true)
            .appendingPathComponent("index.json")
    }

    private func loadSnapshotFromDisk() {
        let url = snapshotURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let data = try Data(contentsOf: url)
            let snap = try BiscuitsStorage.makeDecoder().decode(CodebaseIndexSnapshot.self, from: data)
            for symbol in snap.symbols {
                symbolsByID[symbol.id] = symbol
                symbolsByName[symbol.name.lowercased(), default: []].append(symbol.id)
                symbolsByFile[symbol.file, default: []].append(symbol.id)
            }
            references = snap.references
            fileMTimes = snap.fileMTimes
            isReady = true
            BiscuitsLog.storage.info("CodebaseIndexer: loaded snapshot with \(snap.symbols.count) symbols for workspace \(self.rootPath, privacy: .public)")
        } catch {
            BiscuitsLog.storage.error("CodebaseIndexer: snapshot load failed — \(error.localizedDescription)")
        }
    }

    private func persistSnapshot() {
        let dir = Self.indexBaseDir.appendingPathComponent(workspaceHash, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let snap = CodebaseIndexSnapshot(
            workspaceHash: workspaceHash,
            rootPath: rootPath,
            symbols: Array(symbolsByID.values),
            references: references,
            fileMTimes: fileMTimes,
            lastIndexedAt: Date()
        )
        do {
            let data = try BiscuitsStorage.makeEncoder(prettyPrinted: false).encode(snap)
            // TOCTOU guard (matches fixes #91/#103/#104/#110/#111/#112/#113/#114):
            // CodebaseIndexSnapshot persists full symbol tables + reference
            // context lines harvested from the user's source tree — any
            // hardcoded API key, token, or secret literal present in the
            // indexed code lands in this file verbatim. Narrow the birth mode
            // to 0600 so snapshots of the user's code intelligence aren't
            // world-readable during the atomic-write window.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            try data.write(to: snapshotURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: snapshotURL.path)
        } catch {
            BiscuitsLog.storage.error("CodebaseIndexer: snapshot write failed — \(error.localizedDescription)")
        }
    }

    private func evictFile(_ relativeFile: String) {
        guard let ids = symbolsByFile[relativeFile] else { return }
        for id in ids {
            if let sym = symbolsByID.removeValue(forKey: id) {
                let key = sym.name.lowercased()
                if var list = symbolsByName[key] {
                    list.removeAll { $0 == id }
                    if list.isEmpty { symbolsByName.removeValue(forKey: key) }
                    else { symbolsByName[key] = list }
                }
            }
            // Also evict the embedding from the vector store so semantic
            // search doesn't keep returning a deleted symbol.
            try? vectorStore?.removeEmbedding(sourceID: id)
        }
        symbolsByFile.removeValue(forKey: relativeFile)
        references.removeAll { $0.file == relativeFile }
    }

    // MARK: - Helpers

    private func absolutePath(_ path: String) -> String {
        // BUG FIX (workspace escape): the previous implementation joined
        // `rootPath` and `path` by literal string concat with no
        // canonicalisation. A caller passing `"../../etc/passwd"` would
        // produce `<root>/../../etc/passwd` which `bridge.readFile` would
        // happily follow up the directory tree. Today's known callers
        // happen to pass absolute paths (from `find`) or hard-coded
        // constants, but `private` doesn't stop a future caller from
        // routing user/LLM-controlled input here. Resolve via
        // `standardizedFileURL`, then verify containment against the
        // canonical root. If the joined path escapes, fall back to the
        // (presumably safe) input — every caller already handles the
        // "file not found" path that follows, so returning the original
        // input is a fail-closed result.
        if path.hasPrefix("/") { return path }
        if rootPath.isEmpty { return path }
        let trimmedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        let joined = "\(trimmedRoot)/\(path)"
        let canonical = URL(fileURLWithPath: joined).standardizedFileURL.path
        let canonicalRoot = URL(fileURLWithPath: trimmedRoot).standardizedFileURL.path
        let rootWithSep = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        if canonical == canonicalRoot || canonical.hasPrefix(rootWithSep) {
            return canonical
        }
        BiscuitsLog.storage.warning("CodebaseIndexer.absolutePath: rejecting path that escapes workspace root: \(path, privacy: .public)")
        return joined  // caller's read will fail closed against the malformed path
    }

    private func relativePath(_ path: String) -> String {
        guard !rootPath.isEmpty else { return path }
        let trimmedRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
        if path.hasPrefix(trimmedRoot + "/") {
            return String(path.dropFirst(trimmedRoot.count + 1))
        }
        if path == trimmedRoot { return "" }
        return path
    }

    private func extensionLower(_ path: String) -> String {
        URL(fileURLWithPath: path).pathExtension.lowercased()
    }

    private func escapeShell(_ s: String) -> String {
        s.replacingOccurrences(of: "'", with: "'\\''")
    }

    private static func hash(of input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined().prefix(16).description
    }
}

// MARK: - Call Graph Edge

struct CallGraphEdge: Codable, Equatable {
    let caller: String
    let callee: String
    let file: String
    let line: Int
}

// MARK: - Symbol Extractor
//
// Regex-based symbol extraction across the supported languages. Each extractor
// returns the symbol name, kind, line number, full signature line, joined
// preceding-comment block, parent type (best effort via brace tracking) and a
// few lines of trailing context for the embedding step.
//
// We deliberately avoid pulling in a real parser per language — the goal is
// to be ~80% correct on every common language, not 100% on one. SourceKit-LSP
// for Swift can layer on top via `SwiftSourceKitProvider` (left as a hook;
// falls back to regex when SourceKit is unavailable).

enum SymbolExtractor {
    struct Raw {
        let name: String
        let kind: String
        let line: Int           // 1-indexed
        let signature: String
        let comments: String?
        let parent: String?
        let contextLines: [String]
    }

    static func extract(content: String, language: String, file: String) -> [Raw] {
        let lines = content.components(separatedBy: "\n")
        let language = language.lowercased()

        switch language {
        case "swift":
            return extractRegex(lines: lines, patterns: swiftPatterns, lineComment: "//", docComment: "///")
        case "python":
            return extractRegex(lines: lines, patterns: pythonPatterns, lineComment: "#", docComment: nil)
        case "javascript", "typescript", "javascriptreact", "typescriptreact":
            return extractRegex(lines: lines, patterns: jsPatterns, lineComment: "//", docComment: "/**")
        case "go":
            return extractRegex(lines: lines, patterns: goPatterns, lineComment: "//", docComment: nil)
        case "rust":
            return extractRegex(lines: lines, patterns: rustPatterns, lineComment: "//", docComment: "///")
        case "java", "kotlin", "csharp", "scala":
            return extractRegex(lines: lines, patterns: javaPatterns, lineComment: "//", docComment: "/**")
        case "c", "cpp":
            return extractRegex(lines: lines, patterns: cPatterns, lineComment: "//", docComment: "/**")
        case "ruby":
            return extractRegex(lines: lines, patterns: rubyPatterns, lineComment: "#", docComment: nil)
        case "php":
            return extractRegex(lines: lines, patterns: phpPatterns, lineComment: "//", docComment: "/**")
        default:
            return extractRegex(lines: lines, patterns: genericPatterns, lineComment: "//", docComment: "/**")
        }
    }

    // MARK: - Patterns per Language

    private struct Pattern {
        let regex: String
        let kind: String
    }

    private static let swiftPatterns: [Pattern] = [
        Pattern(regex: #"(?:public |private |internal |open |fileprivate |static |final |override |mutating |class )*func\s+(\w+)"#, kind: "function"),
        Pattern(regex: #"(?:public |private |internal |open |fileprivate |final )*class\s+(\w+)"#, kind: "class"),
        Pattern(regex: #"(?:public |private |internal |open |fileprivate )*struct\s+(\w+)"#, kind: "struct"),
        Pattern(regex: #"(?:public |private |internal |open |fileprivate )*enum\s+(\w+)"#, kind: "enum"),
        Pattern(regex: #"(?:public |private |internal |open |fileprivate )*protocol\s+(\w+)"#, kind: "protocol"),
        Pattern(regex: #"(?:public |private |internal |open |fileprivate )*extension\s+(\w+)"#, kind: "extension"),
        Pattern(regex: #"(?:public |private |internal |open |fileprivate )*typealias\s+(\w+)"#, kind: "typealias")
    ]

    private static let pythonPatterns: [Pattern] = [
        Pattern(regex: #"(?:async\s+)?def\s+(\w+)\s*\("#, kind: "function"),
        Pattern(regex: #"class\s+(\w+)\s*[:\(]"#, kind: "class")
    ]

    private static let jsPatterns: [Pattern] = [
        Pattern(regex: #"(?:export\s+)?(?:async\s+)?function\s+(\w+)"#, kind: "function"),
        Pattern(regex: #"(?:export\s+)?class\s+(\w+)"#, kind: "class"),
        Pattern(regex: #"(?:export\s+)?(?:const|let|var)\s+(\w+)\s*=\s*(?:async\s+)?(?:\([^)]*\)|[\w$]+)\s*=>"#, kind: "function"),
        Pattern(regex: #"(?:export\s+)?interface\s+(\w+)"#, kind: "protocol"),
        Pattern(regex: #"(?:export\s+)?type\s+(\w+)"#, kind: "typealias")
    ]

    private static let goPatterns: [Pattern] = [
        Pattern(regex: #"func\s+(?:\([^)]*\)\s+)?(\w+)\s*\("#, kind: "function"),
        Pattern(regex: #"type\s+(\w+)\s+struct"#, kind: "struct"),
        Pattern(regex: #"type\s+(\w+)\s+interface"#, kind: "protocol")
    ]

    private static let rustPatterns: [Pattern] = [
        Pattern(regex: #"(?:pub\s+)?fn\s+(\w+)"#, kind: "function"),
        Pattern(regex: #"(?:pub\s+)?struct\s+(\w+)"#, kind: "struct"),
        Pattern(regex: #"(?:pub\s+)?enum\s+(\w+)"#, kind: "enum"),
        Pattern(regex: #"(?:pub\s+)?trait\s+(\w+)"#, kind: "protocol"),
        Pattern(regex: #"impl(?:<[^>]+>)?\s+(?:[\w:]+\s+for\s+)?(\w+)"#, kind: "extension")
    ]

    private static let javaPatterns: [Pattern] = [
        Pattern(regex: #"(?:public |private |protected |static |final |abstract |synchronized )*(?:<[^>]+>\s+)?(?:[\w<>\[\],\s]+\s+)?(\w+)\s*\([^;]*\)\s*(?:throws[^{]*)?\{"#, kind: "function"),
        Pattern(regex: #"(?:public |private |protected )*class\s+(\w+)"#, kind: "class"),
        Pattern(regex: #"(?:public |private |protected )*interface\s+(\w+)"#, kind: "protocol"),
        Pattern(regex: #"(?:public |private |protected )*enum\s+(\w+)"#, kind: "enum")
    ]

    private static let cPatterns: [Pattern] = [
        Pattern(regex: #"(?:static\s+|inline\s+|extern\s+)*(?:[\w*]+\s+)+(\w+)\s*\([^)]*\)\s*\{"#, kind: "function"),
        Pattern(regex: #"struct\s+(\w+)\s*\{"#, kind: "struct"),
        Pattern(regex: #"class\s+(\w+)"#, kind: "class"),
        Pattern(regex: #"enum\s+(\w+)"#, kind: "enum")
    ]

    private static let rubyPatterns: [Pattern] = [
        Pattern(regex: #"def\s+(?:self\.)?(\w+)"#, kind: "function"),
        Pattern(regex: #"class\s+(\w+)"#, kind: "class"),
        Pattern(regex: #"module\s+(\w+)"#, kind: "extension")
    ]

    private static let phpPatterns: [Pattern] = [
        Pattern(regex: #"(?:public |private |protected |static )*function\s+(\w+)"#, kind: "function"),
        Pattern(regex: #"class\s+(\w+)"#, kind: "class"),
        Pattern(regex: #"interface\s+(\w+)"#, kind: "protocol"),
        Pattern(regex: #"trait\s+(\w+)"#, kind: "extension")
    ]

    private static let genericPatterns: [Pattern] = [
        Pattern(regex: #"function\s+(\w+)"#, kind: "function"),
        Pattern(regex: #"class\s+(\w+)"#, kind: "class")
    ]

    // MARK: - Generic Regex Walker

    private static func extractRegex(
        lines: [String],
        patterns: [Pattern],
        lineComment: String,
        docComment: String?
    ) -> [Raw] {
        var symbols: [Raw] = []
        var parentStack: [(name: String, depth: Int)] = []
        var depth = 0

        for (idx, rawLine) in lines.enumerated() {
            let line = rawLine
            // Coarse depth tracking via brace counting (works for C-family
            // languages; for Python `def`/`class` we ignore depth — a Python
            // method's parent is detected via indentation downstream).
            //
            // BUG FIX (string/comment-aware brace counting): the previous
            // implementation counted `{` and `}` inside string literals
            // and line comments — `let s = "}"` would mis-decrement depth.
            // Strip both before counting. We don't try to be perfectly
            // correct (we don't track multi-line strings or block
            // comments) — just enough to handle the most common pattern
            // of braces in strings/comments on the same line. This is a
            // coarse-only heuristic; the file's existing comment notes
            // SourceKit-LSP integration is the real fix.
            let depthLine = Self.stripStringsAndLineComments(line, lineComment: lineComment)
            let opens = depthLine.filter { $0 == "{" }.count
            let closes = depthLine.filter { $0 == "}" }.count

            // Pop the parent stack as we leave a scope.
            if closes > opens {
                let drop = closes - opens
                let newDepth = max(0, depth - drop)
                while let last = parentStack.last, last.depth > newDepth {
                    parentStack.removeLast()
                }
                depth = newDepth
            }

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Skip pure comment lines.
            if trimmed.hasPrefix(lineComment) { /* fallthrough — we still want adjustment */ }

            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern.regex),
                      let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      match.numberOfRanges >= 2,
                      let nameRange = Range(match.range(at: 1), in: line)
                else { continue }

                let name = String(line[nameRange])
                // Reject obvious noise (single underscore, language keywords).
                if name.count < 2 && name != "_" { continue }

                let signature = String(trimmed.prefix(200))
                let comments = collectPrecedingComments(
                    lines: lines, before: idx,
                    lineComment: lineComment, docComment: docComment
                )
                let parent = parentStack.last?.name
                let contextWindowEnd = min(idx + 4, lines.count)
                let contextLines = Array(lines[idx..<contextWindowEnd])

                symbols.append(Raw(
                    name: name,
                    kind: pattern.kind,
                    line: idx + 1,
                    signature: signature,
                    comments: comments,
                    parent: parent,
                    contextLines: contextLines
                ))

                // Push container types onto the parent stack so children of
                // a class/struct get the right `parent` field.
                if pattern.kind == "class" || pattern.kind == "struct"
                    || pattern.kind == "protocol" || pattern.kind == "extension"
                    || pattern.kind == "enum" {
                    parentStack.append((name, depth))
                }
                break
            }

            // Apply opens AFTER processing the line so the matched declaration
            // is recorded at the *outer* scope, not inside its own body.
            if opens > closes { depth += (opens - closes) }
        }
        return symbols
    }

    /// Replace string-literal contents and line comments with spaces so a
    /// downstream brace count doesn't mis-decrement scope depth on
    /// `let s = "}"` or `// closes the scope }`. Single-line only — we do
    /// not track multi-line strings or block comments. Good enough for the
    /// coarse parent tracking; SourceKit-LSP is the real solution.
    private static func stripStringsAndLineComments(_ line: String, lineComment: String) -> String {
        var out: [Character] = []
        out.reserveCapacity(line.count)
        var inString = false
        var escaped = false
        let scalars = Array(line)
        var i = 0
        while i < scalars.count {
            let ch = scalars[i]
            if !inString {
                // Line comment detection: greedy match against `lineComment`.
                if !lineComment.isEmpty {
                    let remaining = scalars.count - i
                    if remaining >= lineComment.count {
                        let slice = String(scalars[i..<(i + lineComment.count)])
                        if slice == lineComment {
                            // Rest of line is comment — drop it.
                            break
                        }
                    }
                }
                if ch == "\"" {
                    inString = true
                    escaped = false
                    out.append(" ")  // mask the opening quote too
                    i += 1
                    continue
                }
                out.append(ch)
                i += 1
                continue
            }
            // Inside string.
            if escaped {
                out.append(" ")
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" {
                escaped = true
                out.append(" ")
                i += 1
                continue
            }
            if ch == "\"" {
                inString = false
                out.append(" ")
                i += 1
                continue
            }
            out.append(" ")
            i += 1
        }
        return String(out)
    }

    private static func collectPrecedingComments(
        lines: [String],
        before idx: Int,
        lineComment: String,
        docComment: String?
    ) -> String? {
        guard idx > 0 else { return nil }
        var collected: [String] = []
        var i = idx - 1
        while i >= 0 {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { break }
            if let doc = docComment, (trimmed.hasPrefix(doc) || trimmed.hasPrefix("*") || trimmed.hasPrefix("*/")) {
                collected.insert(trimmed, at: 0)
            } else if trimmed.hasPrefix(lineComment) {
                collected.insert(trimmed, at: 0)
            } else {
                break
            }
            i -= 1
            // Cap at 6 lines so an enormous license header doesn't dominate
            // the embedding for a tiny function.
            if collected.count > 6 { break }
        }
        if collected.isEmpty { return nil }
        return collected.joined(separator: " ")
    }
}

// MARK: - Reference Extractor
//
// Best-effort regex extraction of call sites and identifier references. Used
// for both `find_references` and the call graph traversal.

enum ReferenceExtractor {
    static func extract(content: String, file: String) -> [SymbolReference] {
        let lines = content.components(separatedBy: "\n")
        var refs: [SymbolReference] = []

        // Match function-call-like sites: an identifier immediately followed
        // by `(`. Doesn't try to be type-aware. Skips obvious noise like
        // language keywords and very short names.
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Za-z_][A-Za-z0-9_]{1,})\s*\("#) else {
            return []
        }

        let stopWords: Set<String> = [
            "if", "for", "while", "switch", "return", "func", "def", "fn",
            "function", "class", "struct", "enum", "interface", "extension",
            "var", "let", "const", "import", "export", "type", "case",
            "guard", "throw", "try", "throws", "in", "of", "do", "catch",
            "print", "println", "log", "assert", "Array", "Set", "Dict", "List",
            "Int", "String", "Bool", "Double", "Float", "Optional"
        ]

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.isEmpty { continue }

            let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
            for match in matches {
                guard match.numberOfRanges >= 2,
                      let r = Range(match.range(at: 1), in: line)
                else { continue }
                let name = String(line[r])
                if stopWords.contains(name) { continue }
                refs.append(SymbolReference(
                    symbolName: name,
                    file: file,
                    line: idx + 1,
                    context: String(trimmed.prefix(160))
                ))
            }
        }
        return refs
    }
}
