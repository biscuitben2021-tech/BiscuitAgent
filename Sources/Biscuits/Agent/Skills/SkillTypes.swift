import Foundation

// MARK: - Self-Learning Loop Types

/// Outcome of a task execution, used by the Self-Learning Loop to decide
/// whether to capture, fix, or skip skill extraction.
enum TaskOutcome: String, Codable {
    case success
    case failure
    case partial
}

/// Record of a single tool call during task execution. Used by the SLL
/// trigger evaluation and skill reflection pipeline.
struct ToolCallRecord: Codable, Equatable {
    let toolName: String
    let arguments: [String: String]
    let output: String
    let isError: Bool
    let durationMs: Double
    let timestamp: Date

    init(toolName: String, arguments: [String: String] = [:], output: String = "",
         isError: Bool = false, durationMs: Double = 0, timestamp: Date = Date()) {
        self.toolName = toolName
        self.arguments = arguments
        self.output = output
        self.isError = isError
        self.durationMs = durationMs
        self.timestamp = timestamp
    }
}

/// Lineage classification for skills created by the Self-Learning Loop.
enum SkillLineage: String, Codable {
    case captured   // brand new skill from novel execution trace
    case derived    // specialized version of existing skill
    case fixed      // repaired version of broken skill
    case manual     // user-created or gap-detector-created (pre-SLL)
}

// MARK: - Skill Gap Types

enum SkillGapType: String, Codable {
    case missing     // No skill exists for this domain
    case weak        // Skill exists but produces poor results
    case wrongMatch  // Router picks the wrong skill
    case stale       // Skill's knowledge is outdated
}

struct SkillGap: Identifiable, Codable {
    let id: String
    let type: SkillGapType
    let toolName: String?
    let description: String
    let evidence: [String]
    let severity: Double  // 0.0-1.0
    let detectedAt: Date

    init(type: SkillGapType, toolName: String? = nil, description: String, evidence: [String] = [], severity: Double = 0.5) {
        self.id = UUID().uuidString
        self.type = type
        self.toolName = toolName
        self.description = description
        self.evidence = evidence
        self.severity = min(max(severity, 0), 1)
        self.detectedAt = Date()
    }
}

// MARK: - Skill Manifest & Body

struct SkillManifest: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var description: String
    var version: String  // Semver: "1.0.0"
    var triggerDescription: String
    var keywords: [String]  // Stored as array for Codable; converted to Set when needed
    var createdAt: Date
    var updatedAt: Date
    var benchmarkScore: Double?
    var category: String?

    // MARK: - Lineage (Self-Learning Loop)
    /// Parent skill ID for derived or fixed skills. nil for root (captured/manual) skills.
    var parentSkillID: UUID?
    /// How this skill was created.
    var lineageType: SkillLineage
    /// IDs of skills that were derived from or fixed from this skill.
    var childSkillIDs: [UUID]

    init(name: String, description: String, triggerDescription: String = "", keywords: [String] = [],
         category: String? = nil, parentSkillID: UUID? = nil, lineageType: SkillLineage = .manual) {
        self.id = UUID().uuidString
        self.name = name
        self.description = description
        self.version = "1.0.0"
        self.triggerDescription = triggerDescription.isEmpty ? description : triggerDescription
        self.keywords = keywords
        self.createdAt = Date()
        self.updatedAt = Date()
        self.benchmarkScore = nil
        self.category = category
        self.parentSkillID = parentSkillID
        self.lineageType = lineageType
        self.childSkillIDs = []
    }

    var keywordSet: Set<String> { Set(keywords) }

    // MARK: - Backward-compatible decoding
    // Older manifests on disk may lack the lineageType and childSkillIDs keys
    // added with the SLL feature. Without a custom decoder, Codable synthesis
    // emits keyNotFound and SkillStore's `try?` silently drops the manifest,
    // causing silent skill loss after upgrade.
    enum CodingKeys: String, CodingKey {
        case id, name, description, version, triggerDescription, keywords
        case createdAt, updatedAt, benchmarkScore, category
        case parentSkillID, lineageType, childSkillIDs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decode(String.self, forKey: .description)
        version = try c.decode(String.self, forKey: .version)
        triggerDescription = try c.decode(String.self, forKey: .triggerDescription)
        keywords = try c.decode([String].self, forKey: .keywords)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        benchmarkScore = try c.decodeIfPresent(Double.self, forKey: .benchmarkScore)
        category = try c.decodeIfPresent(String.self, forKey: .category)
        parentSkillID = try c.decodeIfPresent(UUID.self, forKey: .parentSkillID)
        lineageType = try c.decodeIfPresent(SkillLineage.self, forKey: .lineageType) ?? .manual
        childSkillIDs = try c.decodeIfPresent([UUID].self, forKey: .childSkillIDs) ?? []
    }

    mutating func bumpMinor() {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return }
        version = "\(parts[0]).\(parts[1] + 1).0"
        updatedAt = Date()
    }

    mutating func bumpPatch() {
        let parts = version.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 3 else { return }
        version = "\(parts[0]).\(parts[1]).\(parts[2] + 1)"
        updatedAt = Date()
    }
}

// MARK: - Test Cases & Assertions

enum AssertionType: String, Codable {
    case containsText
    case structuralMatch
    case countMatch
    case accuracyThreshold
    case noError
}

struct SkillAssertion: Codable, Equatable {
    let text: String
    let type: AssertionType
}

struct SkillTestCase: Identifiable, Codable {
    let id: Int
    let prompt: String
    let expectedOutput: String
    let assertions: [SkillAssertion]
}

// MARK: - Test Results & Benchmarks

struct AssertionResult: Codable {
    let text: String
    let passed: Bool
    let evidence: String
}

struct SkillTestResult: Codable {
    let evalID: Int
    let expectations: [AssertionResult]

    var passRate: Double {
        guard !expectations.isEmpty else { return 0 }
        return Double(expectations.filter(\.passed).count) / Double(expectations.count)
    }
}

struct BenchmarkMetrics: Codable, Equatable {
    let passRate: Double
    let avgTokens: Int
    let avgDurationSeconds: Double
}

struct SkillBenchmark: Codable {
    let skillName: String
    let withSkill: BenchmarkMetrics
    let baseline: BenchmarkMetrics
    let iterationNumber: Int
    let timestamp: Date

    var passRateDelta: Double { withSkill.passRate - baseline.passRate }
    var tokensDelta: Double {
        guard baseline.avgTokens > 0 else { return 0 }
        return Double(withSkill.avgTokens - baseline.avgTokens) / Double(baseline.avgTokens)
    }
    var isImprovement: Bool { withSkill.passRate > baseline.passRate }
}

// MARK: - Mutation Strategies

enum MutationStrategy: String, Codable, CaseIterable {
    case rewriteInstructions
    case addExamples
    case bundleScript
    case splitSkill
    case mergeSkills
    case addReferences

    var description: String {
        switch self {
        case .rewriteInstructions: return "Rewrite instructions that caused failures"
        case .addExamples: return "Add input/output examples for edge cases"
        case .bundleScript: return "Bundle reusable helper scripts"
        case .splitSkill: return "Split overloaded skill into focused ones"
        case .mergeSkills: return "Merge overlapping skills"
        case .addReferences: return "Add domain reference documentation"
        }
    }
}

// MARK: - Skill Versioning

struct SkillVersion: Codable, Identifiable {
    var id: String { version }
    let version: String
    let manifest: SkillManifest
    let bodySnapshot: String
    let benchmark: SkillBenchmark?
    let createdAt: Date

    init(manifest: SkillManifest, body: String, benchmark: SkillBenchmark? = nil) {
        self.version = manifest.version
        self.manifest = manifest
        self.bodySnapshot = body
        self.benchmark = benchmark
        self.createdAt = Date()
    }
}

// MARK: - Skill Metrics (GRDB record)

import GRDB

struct SkillMetric: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "skill_metrics"

    var id: Int64?
    let skillID: String
    let query: String?
    let success: Bool
    let durationMs: Double?
    let timestamp: Date

    init(skillID: String, query: String? = nil, success: Bool, durationMs: Double? = nil) {
        self.id = nil
        self.skillID = skillID
        self.query = query
        self.success = success
        self.durationMs = durationMs
        self.timestamp = Date()
    }
}
