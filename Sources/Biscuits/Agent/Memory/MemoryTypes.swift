import Foundation
import GRDB

// MARK: - Memory Types (from memory-system.md)

/// The four memory categories, each with different decay rates and retrieval priority.
enum MemoryType: String, Codable, DatabaseValueConvertible, CaseIterable {
    case episodic    // Events/interactions — decays in days to weeks
    case semantic    // Stable facts — decays in months
    case procedural  // Preferences/patterns — decays in ~90 days
    case relational  // People/connections — decays in ~365 days

    /// Base half-life in days for natural decay.
    var baseHalfLifeDays: Double {
        switch self {
        case .episodic:   return 7
        case .procedural: return 90
        case .semantic:   return 180
        case .relational: return 365
        }
    }

    /// Priority when token budget is tight (higher = kept first).
    var budgetPriority: Int {
        switch self {
        case .procedural: return 4
        case .relational: return 3
        case .semantic:   return 2
        case .episodic:   return 1
        }
    }
}

/// How a memory was learned.
enum MemorySource: String, Codable, DatabaseValueConvertible {
    case explicitStatement  // User directly stated it (confidence 0.90-0.95)
    case strongImplication  // User strongly implied (0.70-0.85)
    case behaviorInference  // Inferred from repeated behavior (0.50-0.70)
    case documentExtraction // Extracted from documents (0.60-0.80)
    case thirdParty         // From external data (0.40-0.60)
    case consolidation      // Created by consolidating episodes

    var baseConfidence: ClosedRange<Double> {
        switch self {
        case .explicitStatement:  return 0.90...0.95
        case .strongImplication:  return 0.70...0.85
        case .behaviorInference:  return 0.50...0.70
        case .documentExtraction: return 0.60...0.80
        case .thirdParty:         return 0.40...0.60
        case .consolidation:      return 0.70...0.85
        }
    }
}

/// Privacy sensitivity tiers (from memory-system.md).
enum SensitivityTier: String, Codable, DatabaseValueConvertible {
    case standard    // Normal retrieval and use
    case sensitive   // Only surfaced when directly relevant; no unsolicited use
    case restricted  // Never stored — immediately discarded if detected
}

// MARK: - Memory Record

/// A single memory stored in the system.
struct MemoryRecord: Identifiable, Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "memories"

    let id: String
    var type: MemoryType
    var content: String
    var confidence: Double
    var source: MemorySource
    var sensitivity: SensitivityTier
    var decayRate: Double         // Multiplier on base half-life (0 = permanent, 1 = normal)
    var isPinned: Bool            // Immune to decay
    var createdAt: Date
    var lastAccessed: Date
    var lastUpdated: Date
    var accessCount: Int
    var conversationID: String?   // Which conversation this came from
    var metadata: String?         // JSON-encoded extra data

    init(
        type: MemoryType,
        content: String,
        confidence: Double,
        source: MemorySource,
        sensitivity: SensitivityTier = .standard,
        conversationID: String? = nil,
        metadata: [String: String]? = nil
    ) {
        self.id = UUID().uuidString
        self.type = type
        self.content = Redactor.scrubOrRedactSensitiveText(
            content,
            replacement: "[REDACTED — possible secret in memory record]"
        )
        self.confidence = min(max(confidence, 0), 1)
        self.source = source
        self.sensitivity = sensitivity
        self.decayRate = 1.0
        self.isPinned = false
        self.createdAt = Date()
        self.lastAccessed = Date()
        self.lastUpdated = Date()
        self.accessCount = 0
        self.conversationID = conversationID
        if let metadata {
            self.metadata = try? String(data: JSONEncoder().encode(metadata), encoding: .utf8)
        } else {
            self.metadata = nil
        }
    }

    /// Current effective confidence after time-based decay.
    func effectiveConfidence(at date: Date = Date()) -> Double {
        guard !isPinned, decayRate > 0 else { return confidence }
        let daysSinceAccess = max(0, date.timeIntervalSince(lastAccessed)) / 86400
        let halfLife = type.baseHalfLifeDays / decayRate
        let decayFactor = pow(0.5, daysSinceAccess / halfLife)
        return confidence * decayFactor
    }
}

// MARK: - Knowledge Graph: Entity

/// An entity node in the knowledge graph.
struct GraphEntity: Identifiable, Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "entities"

    let id: String
    var type: EntityType
    var name: String
    var attributes: String?    // JSON-encoded [String: String]
    var confidence: Double
    var source: MemorySource
    var createdAt: Date
    var lastAccessed: Date
    var lastUpdated: Date
    var clusterID: String?

    init(type: EntityType, name: String, confidence: Double, source: MemorySource, attributes: [String: String]? = nil) {
        self.id = UUID().uuidString
        self.type = type
        self.name = Redactor.scrubOrRedactSensitiveText(
            name,
            replacement: "[REDACTED — possible secret in memory entity]"
        )
        self.confidence = confidence
        self.source = source
        self.createdAt = Date()
        self.lastAccessed = Date()
        self.lastUpdated = Date()
        self.clusterID = nil
        if let attributes {
            let scrubbedAttributes = attributes.mapValues {
                Redactor.scrubOrRedactSensitiveText(
                    $0,
                    replacement: "[REDACTED — possible secret in memory entity attribute]"
                )
            }
            self.attributes = try? String(data: JSONEncoder().encode(scrubbedAttributes), encoding: .utf8)
        } else {
            self.attributes = nil
        }
    }

    var decodedAttributes: [String: String] {
        guard let data = attributes?.data(using: .utf8) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }
}

/// Types of entities in the knowledge graph.
enum EntityType: String, Codable, DatabaseValueConvertible {
    case person, project, company, tool, place, topic, event, document, skill
}

// MARK: - Knowledge Graph: Edge

/// A relationship between two entities.
struct GraphEdge: Identifiable, Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "edges"

    let id: String
    var fromEntityID: String
    var toEntityID: String
    var type: EdgeType
    var strength: Double      // 0.0-1.0
    var decayRate: Double     // How fast this weakens without reinforcement
    var createdAt: Date
    var lastReinforced: Date

    init(from: String, to: String, type: EdgeType, strength: Double = 0.8) {
        self.id = UUID().uuidString
        self.fromEntityID = from
        self.toEntityID = to
        self.type = type
        self.strength = strength
        self.decayRate = 1.0
        self.createdAt = Date()
        self.lastReinforced = Date()
    }

    /// Effective strength after decay.
    func effectiveStrength(at date: Date = Date()) -> Double {
        guard decayRate > 0 else { return strength }
        let daysSince = max(0, date.timeIntervalSince(lastReinforced)) / 86400
        return strength * pow(0.95, daysSince * decayRate)
    }
}

/// Types of relationships between entities.
enum EdgeType: String, Codable, DatabaseValueConvertible {
    case reportsTo, worksOn, worksAt, memberOf, manages
    case prefers, uses, mentions, knows, owns
    case relatedTo, partOf, dependsOn, happenedBefore
    case createdBy, locatedIn, scheduledFor
}

// MARK: - Knowledge Graph: Cluster

/// An auto-detected group of related entities (e.g., "work context", "health context").
struct GraphCluster: Identifiable, Codable, Equatable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "clusters"

    let id: String
    var name: String
    var description: String?
    var createdAt: Date
    var lastUpdated: Date

    init(name: String, description: String? = nil) {
        self.id = UUID().uuidString
        self.name = name
        self.description = description
        self.createdAt = Date()
        self.lastUpdated = Date()
    }
}

// MARK: - Vector Embedding Record

/// Stores a vector embedding alongside its source memory or entity.
struct VectorRecord: Identifiable, Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "vectors"

    let id: String
    var sourceID: String        // Memory or entity ID
    var sourceType: String      // "memory" or "entity"
    var embedding: Data         // Float array stored as blob
    var embeddingModel: String  // "nl_embedding" or "text-embedding-3-small"
    var dimensions: Int
    var createdAt: Date

    init(sourceID: String, sourceType: String, embedding: [Float], model: String) {
        self.id = UUID().uuidString
        self.sourceID = sourceID
        self.sourceType = sourceType
        self.embedding = embedding.withUnsafeBufferPointer { Data(buffer: $0) }
        self.embeddingModel = model
        self.dimensions = embedding.count
        self.createdAt = Date()
    }

    /// Decode the embedding blob back to a Float array.
    /// Returns empty if the blob is not a valid Float array (byte count not a multiple of 4).
    var floatArray: [Float] {
        guard embedding.count % MemoryLayout<Float>.size == 0 else { return [] }
        return embedding.withUnsafeBytes { ptr in
            Array(ptr.bindMemory(to: Float.self))
        }
    }
}

// MARK: - Extraction Result

/// The structured output from the ingestion pipeline's LLM extraction step.
struct ConversationExtraction: Codable {
    var entities: [ExtractedEntity]
    var facts: [ExtractedFact]
    var preferences: [ExtractedPreference]
    var events: [ExtractedEvent]
    var relationships: [ExtractedRelationship]
}

struct ExtractedEntity: Codable {
    let name: String
    let type: String       // Maps to EntityType
    let attributes: [String: String]?
}

struct ExtractedFact: Codable {
    let subject: String
    let fact: String
    let confidence: String // "high", "medium", "low"
}

struct ExtractedPreference: Codable {
    let preference: String
    let isExplicit: Bool
}

struct ExtractedEvent: Codable {
    let description: String
    let date: String?
    let participants: [String]?
}

struct ExtractedRelationship: Codable {
    let from: String
    let to: String
    let type: String       // Maps to EdgeType
}
