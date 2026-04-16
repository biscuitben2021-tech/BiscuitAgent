import Foundation

/// Builds the memory subsystem: graph + vector + KV stores, ingestion +
/// retrieval pipelines, and the file-based user profile (soul.md / memories.md)
/// plumbing — including the post-turn `MemoryExtractor` and the
/// `user_profile_*` tools the agent can call mid-conversation.
///
/// Wires everything that lives on `chat.assistantService` (retrieval engine,
/// profile store, ingestion pipeline) and registers the profile tool with
/// the chat tool router. Returned bundle is stored on `AppCoordinator`.
@MainActor
struct MemoryBootstrap {
    struct Bundle {
        let memoryGraph: MemoryGraphStore?
        let vectorStore: MemoryVectorStore?
        let kvStore: MemoryKVStore?
        let ingestionPipeline: MemoryIngestionPipeline?
        let retrievalEngine: MemoryRetrievalEngine?
        let userProfileStore: UserProfileStore
        let userProfileTool: UserProfileTool
        let memoryExtractor: MemoryExtractor
    }

    // Note: Marked sync (not `async`) so it can be called from
    // `AppCoordinator.init`, which is the sync initializer SwiftUI's
    // `@StateObject` requires. All work is MainActor-bound and the few
    // genuinely async pieces (profile seed) are kicked off via fire-and-forget
    // `Task { }` blocks.
    static func build(
        database: AgentDatabase?,
        eventStore: AgentEventStore?,
        settingsStore: BiscuitsSettingsStore,
        chat: ChatViewModel
    ) -> Bundle {
        // Memory graph + vector + KV + ingestion + retrieval — only when the
        // agent database opened successfully. Each store is gated on `db`.
        let memoryGraph: MemoryGraphStore?
        let vectorStore: MemoryVectorStore?
        let kvStore: MemoryKVStore?
        let ingestionPipeline: MemoryIngestionPipeline?
        let retrievalEngine: MemoryRetrievalEngine?

        if let db = database {
            let graph = MemoryGraphStore(database: db)
            let vec = MemoryVectorStore(database: db)
            let kv = MemoryKVStore(database: db)
            let ingestion = MemoryIngestionPipeline(
                graph: graph, vectorStore: vec, kvStore: kv,
                eventStore: eventStore, settingsStore: settingsStore
            )
            let retrieval = MemoryRetrievalEngine(graph: graph, vectorStore: vec, kvStore: kv)
            memoryGraph = graph
            vectorStore = vec
            kvStore = kv
            ingestionPipeline = ingestion
            retrievalEngine = retrieval
        } else {
            memoryGraph = nil
            vectorStore = nil
            kvStore = nil
            ingestionPipeline = nil
            retrievalEngine = nil
        }

        // Wire memory pieces into the chat / assistant service.
        chat.assistantService.retrievalEngine = retrievalEngine
        chat.ingestionPipeline = ingestionPipeline

        // File-based user profile store (soul.md + memories.md). Both files are
        // injected into the system prompt every turn so cross-platform
        // conversations (Telegram/Slack/etc.) share the same persistent memory.
        let profileStore = UserProfileStore.shared
        chat.assistantService.userProfileStore = profileStore
        Task { try? await profileStore.ensureSeeded() }

        // Register user_profile_remember/forget/read tools so the agent can
        // explicitly write memories at any point in a conversation.
        let profileTool = UserProfileTool(profileStore: profileStore)
        chat.toolRouter.register(profileTool)

        // Post-turn memory extractor (LLM-based; respects memoryUpdateMode).
        let extractor = MemoryExtractor(
            assistantService: chat.assistantService,
            profileStore: profileStore,
            settingsStore: settingsStore
        )
        extractor.attach()

        return Bundle(
            memoryGraph: memoryGraph,
            vectorStore: vectorStore,
            kvStore: kvStore,
            ingestionPipeline: ingestionPipeline,
            retrievalEngine: retrievalEngine,
            userProfileStore: profileStore,
            userProfileTool: profileTool,
            memoryExtractor: extractor
        )
    }
}
