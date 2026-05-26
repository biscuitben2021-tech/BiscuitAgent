import Foundation
import NaturalLanguage

// MARK: - Errors

enum VMFileIndexError: LocalizedError {
    case embeddingUnavailable
    case embeddingRequestFailed(String)
    case noProvider

    var errorDescription: String? {
        switch self {
        case .embeddingUnavailable:
            return "No embedding provider available — semantic file index disabled."
        case .embeddingRequestFailed(let m):
            return "Embedding request failed: \(m)"
        case .noProvider:
            return "VM file index is not configured with an embedding provider."
        }
    }
}

// MARK: - Embedding Provider

/// A pluggable embedding source. The file index uses this to turn chunk text and
/// query text into vectors. The same provider must be used for indexing and
/// querying — mixing dimensions silently breaks cosine similarity. The actor
/// detects model changes and re-indexes from scratch when this happens.
protocol VMFileEmbeddingProvider: Sendable {
    var modelName: String { get }
    var dimensions: Int { get }
    func embed(_ texts: [String]) async throws -> [[Float]]
}

/// On-device fallback. Free, fast, and offline — but the sentence embedding is
/// trained on short text so very long chunks degrade gracefully rather than
/// being a perfect fit.
struct NLFileEmbeddingProvider: VMFileEmbeddingProvider {
    let modelName: String = "nl_embedding"
    let dimensions: Int

    init?() {
        guard let nl = NLEmbedding.sentenceEmbedding(for: .english) else { return nil }
        self.dimensions = nl.dimension
    }

    func embed(_ texts: [String]) async throws -> [[Float]] {
        guard let nl = NLEmbedding.sentenceEmbedding(for: .english) else {
            throw VMFileIndexError.embeddingUnavailable
        }
        return texts.map { text in
            if let v = nl.vector(for: text) {
                return v.map(Float.init)
            }
            return [Float](repeating: 0, count: nl.dimension)
        }
    }
}

/// OpenAI `text-embedding-3-small` provider. 1536-dim, batch up to 64 inputs
/// per request to stay under the JSON payload sweet spot.
// MARK: - Concurrency
// `@unchecked Sendable` is correct because:
//  - `modelName`, `dimensions`, `apiKey`, `baseURL`, and `session` are
//    all `let`-bound after init.
//  - `URLSession` is documented thread-safe.
// No mutable state exists on this provider — Sendable conformance is
// purely formal so it can cross actor isolation boundaries.
final class OpenAIFileEmbeddingProvider: VMFileEmbeddingProvider, @unchecked Sendable {
    let modelName: String = "text-embedding-3-small"
    let dimensions: Int = 1536
    private let apiKey: String
    private let baseURL: String
    private let session: URLSession

    init(apiKey: String, baseURL: String = "https://api.openai.com", session: URLSession = .shared) {
        self.apiKey = apiKey
        self.baseURL = baseURL.isEmpty ? "https://api.openai.com" : baseURL
        self.session = session
    }

    func embed(_ texts: [String]) async throws -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        var results: [[Float]] = []
        results.reserveCapacity(texts.count)
        for batch in texts.chunkedForEmbedding(size: 64) {
            let batchVectors = try await embedOneBatch(batch)
            results.append(contentsOf: batchVectors)
        }
        return results
    }

    private func embedOneBatch(_ texts: [String]) async throws -> [[Float]] {
        guard let url = URL(string: baseURL)?.appendingPathComponent("v1/embeddings") else {
            throw VMFileIndexError.embeddingRequestFailed("Bad base URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["model": modelName, "input": texts]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let snippet = String(data: data, encoding: .utf8)?.prefix(200) ?? ""
            throw VMFileIndexError.embeddingRequestFailed("HTTP error: \(snippet)")
        }
        guard
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let arr = json["data"] as? [[String: Any]]
        else {
            throw VMFileIndexError.embeddingRequestFailed("Malformed response")
        }
        // Preserve input order using the `index` field if present. The `index`
        // field is provider-controlled (the user picks `baseURL`); a hostile or
        // buggy embedding endpoint could return `index: 99999` or a negative
        // value and trip `ordered[pos]` out-of-bounds. Clamp/skip rather than
        // crash the indexer.
        var ordered = [[Float]](repeating: [], count: arr.count)
        for (i, entry) in arr.enumerated() {
            let pos = (entry["index"] as? Int) ?? i
            guard pos >= 0 && pos < ordered.count else { continue }
            if let raw = entry["embedding"] as? [Double] {
                ordered[pos] = raw.map(Float.init)
            } else if let raw = entry["embedding"] as? [NSNumber] {
                ordered[pos] = raw.map { Float(truncating: $0) }
            }
        }
        return ordered
    }
}

private extension Array {
    func chunkedForEmbedding(size: Int) -> [[Element]] {
        guard size > 0 else { return [self] }
        var out: [[Element]] = []
        var i = 0
        while i < count {
            out.append(Array(self[i..<Swift.min(i + size, count)]))
            i += size
        }
        return out
    }
}

// MARK: - Search Result Types

struct VMFileChunkMetadata: Codable, Sendable {
    let path: String
    let chunkIndex: Int
    let startLine: Int
    let endLine: Int
    let model: String
    let mtime: TimeInterval?
}

struct VMFileSearchHit: Sendable {
    let path: String
    let chunkIndex: Int
    let startLine: Int
    let endLine: Int
    let similarity: Double
    let snippet: String
}

// MARK: - VM File Index Actor

/// Walks `/root/Workspace/`, embeds text-like files into chunks, stores them
/// in `MemoryVectorStore`, and answers semantic search + RAG questions over
/// the user's workspace files.
actor VMFileIndex {
    // External services. LinuxBridge and AssistantService are @MainActor and
    // therefore implicitly Sendable; the two stores have internal locking and
    // are bridged through Sendable shims at the bottom of this file.
    private let bridge: LinuxBridge
    private let vectorStore: MemoryVectorStore
    private let kvStore: MemoryKVStore
    private weak var assistantService: AssistantService?

    private var provider: VMFileEmbeddingProvider?
    private let workspaceRoot: String

    /// Tracked file state — driven from KV store on startup so re-indexing
    /// across launches doesn't re-embed unchanged files.
    private var fileMtimes: [String: TimeInterval] = [:]
    private var chunkIDsByFile: [String: [String]] = [:]

    private var pollTask: Task<Void, Never>?
    private var isScanning = false

    private static let chunksNamespace = "vm_file_chunks"
    private static let stateNamespace = "vm_file_index_state"
    private static let stateModelKey = "embedding_model"
    private static let pollIntervalSeconds: UInt64 = 30
    private static let chunkSourceType = "vm_file_chunk"
    private static let maxFileSize: Int64 = 256 * 1024
    private static let chunkTargetChars = 2000
    private static let chunkOverlapLines = 1
    private static let maxWalkDepth = 8

    init(
        bridge: LinuxBridge,
        vectorStore: MemoryVectorStore,
        kvStore: MemoryKVStore,
        provider: VMFileEmbeddingProvider?,
        assistantService: AssistantService?,
        workspaceRoot: String = "/root/Workspace"
    ) {
        self.bridge = bridge
        self.vectorStore = vectorStore
        self.kvStore = kvStore
        self.provider = provider
        self.assistantService = assistantService
        self.workspaceRoot = workspaceRoot
    }

    /// Begin background indexing + polling. Idempotent.
    func start() {
        guard pollTask == nil else { return }
        loadStateFromKV()
        pollTask = Task { [weak self] in
            await self?.runPollLoop()
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Replace the embedding provider — wipes existing chunks because dimensions
    /// won't match. Used by tests/diagnostics; the production setup picks a
    /// provider once at init time.
    func setProvider(_ newProvider: VMFileEmbeddingProvider?) async {
        provider = newProvider
        await wipeAllChunks()
    }

    var indexedFileCount: Int { fileMtimes.count }
    var indexedChunkCount: Int { chunkIDsByFile.values.reduce(0) { $0 + $1.count } }

    // MARK: - Search

    /// Top-K semantic matches across the indexed workspace.
    func searchSemantic(query: String, k: Int = 10) async -> [VMFileSearchHit] {
        guard let provider else { return [] }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }

        let queryVectors: [[Float]]
        do {
            queryVectors = try await provider.embed([query])
        } catch {
            BiscuitsLog.memory.error("VMFileIndex query embed failed: \(error.localizedDescription)")
            return []
        }
        guard let queryVector = queryVectors.first, !queryVector.isEmpty else { return [] }

        let raw = vectorStore.search(
            vector: queryVector,
            topK: max(1, k),
            sourceType: Self.chunkSourceType
        )
        return raw.compactMap { result -> VMFileSearchHit? in
            guard let meta = loadMetadata(chunkID: result.sourceID) else { return nil }
            let snippet = (try? snippetText(meta: meta)) ?? ""
            return VMFileSearchHit(
                path: meta.path,
                chunkIndex: meta.chunkIndex,
                startLine: meta.startLine,
                endLine: meta.endLine,
                similarity: result.similarity,
                snippet: snippet
            )
        }
    }

    /// RAG over the indexed files: retrieves top chunks and asks the model to
    /// answer the question with citations.
    func ask(query: String, k: Int = 5) async -> String {
        let hits = await searchSemantic(query: query, k: k)
        guard !hits.isEmpty else {
            return "No relevant files found in /root/Workspace/."
        }
        guard let svc = assistantService else {
            // Without an assistant service, return the raw top-K so the agent
            // can still synthesize an answer in its own outer loop.
            return formatHitsAsContext(hits, query: query)
        }
        var context = "You are answering a question using ONLY the workspace excerpts below. Cite each fact with the source number in square brackets, e.g. [1]. If the answer isn't in the excerpts, say so.\n\nQuestion: \(query)\n\nExcerpts:\n"
        for (i, hit) in hits.enumerated() {
            context += "[\(i + 1)] \(hit.path) (lines \(hit.startLine)-\(hit.endLine))\n\(hit.snippet)\n\n"
        }
        let answer = await svc.utilityCompletion(
            system: "You are a precise file-aware assistant. Quote sources and stay grounded.",
            user: context
        ) ?? ""

        var sourcesBlock = "\n\nSources:\n"
        for (i, hit) in hits.enumerated() {
            sourcesBlock += "  [\(i + 1)] \(hit.path):\(hit.startLine)-\(hit.endLine)\n"
        }
        return (answer.isEmpty ? formatHitsAsContext(hits, query: query) : answer) + sourcesBlock
    }

    private func formatHitsAsContext(_ hits: [VMFileSearchHit], query: String) -> String {
        var s = "Top matches for \"\(query)\":\n"
        for (i, hit) in hits.enumerated() {
            s += "[\(i + 1)] \(hit.path):\(hit.startLine)-\(hit.endLine) (score \(String(format: "%.2f", hit.similarity)))\n"
            s += "    \(hit.snippet.prefix(200))…\n"
        }
        return s
    }

    // MARK: - Indexing Loop

    private func runPollLoop() async {
        // First scan happens immediately so the index is hot soon after launch.
        await scanOnce()
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: Self.pollIntervalSeconds * 1_000_000_000)
            if Task.isCancelled { return }
            await scanOnce()
        }
    }

    /// One pass over the workspace. Re-indexes any file whose mtime changed
    /// and removes chunks for files that disappeared.
    func scanOnce() async {
        guard provider != nil else { return }
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }

        let files = await collectFiles(at: workspaceRoot, depth: 0)
        var seenPaths = Set<String>()

        for file in files {
            seenPaths.insert(file.path)
            // Skip non-text or oversized files.
            guard isTextLike(file.path) else { continue }
            if let size = file.fileSize, size > Self.maxFileSize { continue }

            let mtime = file.modifiedAt?.timeIntervalSince1970 ?? 0
            if let prev = fileMtimes[file.path], abs(prev - mtime) < 1 {
                continue
            }
            await indexFile(file, mtime: mtime)
        }

        // Remove vanished files.
        let stalePaths = Set(fileMtimes.keys).subtracting(seenPaths)
        for path in stalePaths {
            removeFile(path)
        }
    }

    private func collectFiles(at path: String, depth: Int) async -> [LinuxFileNode] {
        guard depth < Self.maxWalkDepth else { return [] }
        let nodes: [LinuxFileNode]
        do {
            nodes = try await bridge.listDirectory(path)
        } catch {
            return []
        }
        var out: [LinuxFileNode] = []
        for n in nodes {
            // Skip dotfiles and obvious build dirs to keep the index lean.
            if n.name.hasPrefix(".") { continue }
            if n.isDirectory {
                if Self.skipDirNames.contains(n.name) { continue }
                let kids = await collectFiles(at: n.path, depth: depth + 1)
                out.append(contentsOf: kids)
            } else {
                out.append(n)
            }
        }
        return out
    }

    private static let skipDirNames: Set<String> = [
        "node_modules", ".git", "venv", ".venv", "__pycache__", "build", ".build", "dist", "target"
    ]

    private static let textExtensions: Set<String> = [
        "md", "markdown", "txt", "rst", "org",
        "swift", "py", "js", "ts", "jsx", "tsx", "go", "rs", "rb", "java", "kt", "c", "cc", "cpp", "h", "hpp",
        "json", "yaml", "yml", "toml", "ini", "cfg", "conf",
        "html", "htm", "css", "scss",
        "csv", "tsv", "log", "sh", "bash", "zsh", "fish",
        "sql", "graphql", "proto"
    ]

    private func isTextLike(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        if ext.isEmpty {
            // Allow common no-extension docs (README, LICENSE, etc.)
            let name = (path as NSString).lastPathComponent.uppercased()
            return ["README", "LICENSE", "NOTES", "TODO", "CHANGELOG"].contains(name)
        }
        return Self.textExtensions.contains(ext)
    }

    private func indexFile(_ node: LinuxFileNode, mtime: TimeInterval) async {
        guard let provider else { return }
        let path = node.path

        // Drop any old chunks for this file before re-indexing.
        removeFile(path, persist: false)

        let content: String
        do {
            content = try await bridge.readFile(path)
        } catch {
            return
        }
        let chunks = chunk(content)
        guard !chunks.isEmpty else {
            fileMtimes[path] = mtime
            persistFileState(path: path, mtime: mtime)
            return
        }

        let texts = chunks.map { $0.text }
        let vectors: [[Float]]
        do {
            vectors = try await provider.embed(texts)
        } catch {
            BiscuitsLog.memory.error("VMFileIndex embed failed for \(path): \(error.localizedDescription)")
            return
        }

        var newChunkIDs: [String] = []
        for (i, chunk) in chunks.enumerated() {
            guard i < vectors.count else { break }
            let v = vectors[i]
            guard !v.isEmpty else { continue }
            let chunkID = "vmfc:\(path)#\(i)"
            let record = VectorRecord(
                sourceID: chunkID,
                sourceType: Self.chunkSourceType,
                embedding: v,
                model: provider.modelName
            )
            do {
                try vectorStore.storeEmbedding(record: record)
            } catch {
                continue
            }
            let meta = VMFileChunkMetadata(
                path: path,
                chunkIndex: i,
                startLine: chunk.startLine,
                endLine: chunk.endLine,
                model: provider.modelName,
                mtime: mtime
            )
            kvStore.setCodable(namespace: Self.chunksNamespace, key: chunkID, value: meta)
            newChunkIDs.append(chunkID)
        }
        chunkIDsByFile[path] = newChunkIDs
        fileMtimes[path] = mtime
        persistFileState(path: path, mtime: mtime)
    }

    private func removeFile(_ path: String, persist: Bool = true) {
        if let ids = chunkIDsByFile[path] {
            for id in ids {
                try? vectorStore.removeEmbedding(sourceID: id)
                kvStore.delete(namespace: Self.chunksNamespace, key: id)
            }
        }
        chunkIDsByFile.removeValue(forKey: path)
        fileMtimes.removeValue(forKey: path)
        if persist {
            kvStore.delete(namespace: Self.stateNamespace, key: "file:\(path)")
        }
    }

    private func wipeAllChunks() async {
        for path in Array(fileMtimes.keys) {
            removeFile(path)
        }
    }

    // MARK: - Chunking

    private func chunk(_ content: String) -> [(text: String, startLine: Int, endLine: Int)] {
        let lines = content.components(separatedBy: "\n")
        guard !lines.isEmpty else { return [] }

        var out: [(String, Int, Int)] = []
        var current: [String] = []
        var currentChars = 0
        var startLine = 1

        for (i, line) in lines.enumerated() {
            current.append(line)
            currentChars += line.count + 1
            if currentChars >= Self.chunkTargetChars {
                let endLine = i + 1
                out.append((current.joined(separator: "\n"), startLine, endLine))
                let overlap = Swift.min(Self.chunkOverlapLines, current.count)
                let tail = Array(current.suffix(overlap))
                current = tail
                currentChars = tail.reduce(0) { $0 + $1.count + 1 }
                startLine = endLine - tail.count + 1
            }
        }
        if !current.isEmpty {
            out.append((current.joined(separator: "\n"), startLine, lines.count))
        }
        return out
    }

    // MARK: - Snippet Reload

    /// Re-reads the requested line range from disk so the snippet returned to
    /// the agent reflects the current file state, not whatever happened to be
    /// embedded at index time.
    private func snippetText(meta: VMFileChunkMetadata) throws -> String {
        // Best-effort: read the file fully and slice. Files are <=256KB so this
        // is cheap. If reading fails, fall back to an empty snippet.
        //
        // BUG FIX: previously this function captured a `var snippet` local
        // into a `Task` closure and read it back after a 2s `semaphore.wait`.
        // If the Task hadn't finished before the timeout (or finished racing
        // the read), the main thread could read `snippet` while the Task was
        // mid-mutation — an actual data race on a String var. Route the
        // result through a lock-guarded box so reads always observe a
        // complete value (or the initial empty string on timeout).
        let box = SnippetBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            do {
                let content = try await bridge.readFile(meta.path)
                let lines = content.components(separatedBy: "\n")
                let start = max(0, meta.startLine - 1)
                let end = Swift.min(lines.count, meta.endLine)
                if start < end {
                    box.set(lines[start..<end].joined(separator: "\n"))
                }
            } catch {
                // leave the box at its default empty string
            }
            semaphore.signal()
        }
        // Bridge IO over the serial console can be slow; cap snippet read at
        // 2 seconds and return whatever we have.
        _ = semaphore.wait(timeout: .now() + 2.0)
        return box.value
    }

    // MARK: - State Persistence

    private func loadStateFromKV() {
        let pairs = kvStore.all(in: Self.stateNamespace)
        for (key, value) in pairs {
            guard key.hasPrefix("file:") else { continue }
            let path = String(key.dropFirst("file:".count))
            if let mtime = TimeInterval(value) {
                fileMtimes[path] = mtime
            }
        }
        // Reconstruct chunkIDsByFile from chunk metadata. This walks every
        // chunk record once at startup; ~5K files × 5 chunks each = ~25K KV
        // reads, which is a few hundred ms via the SQLite cache.
        let chunkPairs = kvStore.all(in: Self.chunksNamespace)
        for (chunkID, _) in chunkPairs {
            if let meta = loadMetadata(chunkID: chunkID) {
                chunkIDsByFile[meta.path, default: []].append(chunkID)
            }
        }
        // Drop any tracked file whose stored model no longer matches the
        // current provider. Different dimensions would silently corrupt search.
        if let provider {
            let savedModel = kvStore.get(namespace: Self.stateNamespace, key: Self.stateModelKey)
            if savedModel != provider.modelName {
                Task { await self.wipeAllChunks() }
                kvStore.set(namespace: Self.stateNamespace, key: Self.stateModelKey, value: provider.modelName)
            }
        }
    }

    private func persistFileState(path: String, mtime: TimeInterval) {
        kvStore.set(namespace: Self.stateNamespace, key: "file:\(path)", value: String(mtime))
    }

    private func loadMetadata(chunkID: String) -> VMFileChunkMetadata? {
        kvStore.getCodable(namespace: Self.chunksNamespace, key: chunkID, type: VMFileChunkMetadata.self)
    }
}

// MARK: - Sendable Shims
//
// MemoryVectorStore and MemoryKVStore have internal locking (NSLock + GRDB
// DatabasePool) but were never marked Sendable. The actor needs to hold them
// across isolation domains, so we declare them safe to share here. This is the
// minimal change to existing files; both stores genuinely are thread-safe.
//
// MARK: - Concurrency (MemoryVectorStore)
// `@unchecked Sendable` is correct because:
//  - `dbPool: DatabasePool` is GRDB's thread-safe pool — reads/writes
//    serialize internally on its dedicated queue.
//  - `index: [String: [Float]]` and `indexSourceTypes: [String: String]`
//    are mutable but every read and write enters `indexLock: NSLock`
//    before touching them. Audits #71, #86, and #105 (April 2026)
//    explicitly co-located DB writes inside `indexLock` so there is no
//    interleaving between persistent and in-memory views of the store.
//  - `onDeviceEmbedding: NLEmbedding?` is `let`-bound after init.
// All mutation is gated through `indexLock: NSLock` and GRDB's internal
// `DatabasePool` synchronization.
// Conversion to `actor` was considered but rejected: `search`,
// `embedOnDevice`, and `storeEmbedding` are called synchronously from
// SLL post-turn hooks and from MainActor SwiftUI code. Forcing every
// caller to `await` cascades wide.
//
// MARK: - Concurrency (MemoryKVStore)
// `@unchecked Sendable` is correct because every method routes through
// GRDB's `DatabasePool`, which provides its own serial-queue
// synchronization. There is no in-memory mutable state on `MemoryKVStore`
// outside the GRDB pool's bookkeeping.
extension MemoryVectorStore: @unchecked Sendable {}
extension MemoryKVStore: @unchecked Sendable {}

// MARK: - Concurrency
// Lock-guarded String box used by `VMFileIndex.snippetText` so the
// background Task that reads bridge content can hand its result back to
// the synchronous caller without exposing the mutation to a torn read
// when the caller's 2-second semaphore wait times out.
// `@unchecked Sendable` is correct because:
//  - Mutable state: `_value: String`. The only other field is `lock`.
//  - Synchronization: NSLock held during every read and write — `set`
//    overwrites under the lock, `value` returns a copy under the lock.
//  - Callers: the Task closure (on a cooperative pool thread) and the
//    surrounding synchronous function (any caller of `snippetText`,
//    typically the file-index search path). Both converge on the same
//    NSLock.
private final class SnippetBox: @unchecked Sendable {
    private var _value: String = ""
    private let lock = NSLock()
    func set(_ v: String) { lock.lock(); _value = v; lock.unlock() }
    var value: String { lock.lock(); defer { lock.unlock() }; return _value }
}
