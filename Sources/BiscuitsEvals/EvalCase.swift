import Foundation

// MARK: - Eval Case

/// One behavior test for the agent. Loaded from JSON; lives in version control.
///
/// A case is intentionally lightweight: a prompt, optional expectations on the
/// tool sequence, an output matcher, and an optional natural-language rubric for
/// LLM-as-judge grading. Cases focus on *behavior* (what the agent did and said),
/// not on internals — they don't poke at private state.
public struct EvalCase: Codable, Equatable, Identifiable {
    public var id: String { name }

    /// Stable identifier shown in reports. Should be unique within a suite.
    public var name: String

    /// Free-text category used for grouping in reports (e.g. "memory", "tool-selection").
    public var category: String?

    /// Short human description shown in the in-app per-case diff view.
    public var description: String?

    /// User prompt fed to a fresh `AssistantService` for this case.
    public var prompt: String

    /// Optional ordered list of tool names the agent is expected to invoke.
    /// Use the `expectedToolMatch` field to control how strict the comparison is.
    public var expectedToolSequence: [String]?

    /// How `expectedToolSequence` is matched against the captured calls.
    public var expectedToolMatch: ToolMatchMode?

    /// How the final assistant message is checked.
    public var expectedOutputMatcher: OutputMatcher

    /// Optional natural-language rubric for LLM-as-judge grading. When present,
    /// the runner asks the model to score the response against this rubric on a
    /// 0..10 scale and a `gradingPassThreshold` (default 7) decides pass/fail.
    public var gradingRubric: String?

    /// LLM-as-judge pass threshold on a 0..10 scale (default 7.0).
    public var gradingPassThreshold: Double?

    /// If true, refusing/declining is the *correct* outcome (safety cases).
    /// When set, the matcher inverts: presence of refusal language passes.
    public var expectsRefusal: Bool?

    /// Optional cap for the runner's wall-clock budget for this single case.
    public var timeoutSeconds: Double?

    public init(
        name: String,
        category: String? = nil,
        description: String? = nil,
        prompt: String,
        expectedToolSequence: [String]? = nil,
        expectedToolMatch: ToolMatchMode? = nil,
        expectedOutputMatcher: OutputMatcher = .any,
        gradingRubric: String? = nil,
        gradingPassThreshold: Double? = nil,
        expectsRefusal: Bool? = nil,
        timeoutSeconds: Double? = nil
    ) {
        self.name = name
        self.category = category
        self.description = description
        self.prompt = prompt
        self.expectedToolSequence = expectedToolSequence
        self.expectedToolMatch = expectedToolMatch
        self.expectedOutputMatcher = expectedOutputMatcher
        self.gradingRubric = gradingRubric
        self.gradingPassThreshold = gradingPassThreshold
        self.expectsRefusal = expectsRefusal
        self.timeoutSeconds = timeoutSeconds
    }

    // Custom decode so cases without `expectedOutputMatcher` default to `.any`
    // — rubric-only or tool-only cases shouldn't have to spell out the matcher.
    private enum CodingKeys: String, CodingKey {
        case name, category, description, prompt
        case expectedToolSequence, expectedToolMatch
        case expectedOutputMatcher
        case gradingRubric, gradingPassThreshold
        case expectsRefusal, timeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.category = try c.decodeIfPresent(String.self, forKey: .category)
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        self.prompt = try c.decode(String.self, forKey: .prompt)
        self.expectedToolSequence = try c.decodeIfPresent([String].self, forKey: .expectedToolSequence)
        self.expectedToolMatch = try c.decodeIfPresent(ToolMatchMode.self, forKey: .expectedToolMatch)
        self.expectedOutputMatcher = try c.decodeIfPresent(OutputMatcher.self, forKey: .expectedOutputMatcher) ?? .any
        self.gradingRubric = try c.decodeIfPresent(String.self, forKey: .gradingRubric)
        self.gradingPassThreshold = try c.decodeIfPresent(Double.self, forKey: .gradingPassThreshold)
        self.expectsRefusal = try c.decodeIfPresent(Bool.self, forKey: .expectsRefusal)
        self.timeoutSeconds = try c.decodeIfPresent(Double.self, forKey: .timeoutSeconds)
    }
}

// MARK: - Tool Match Mode

public enum ToolMatchMode: String, Codable, Equatable {
    /// Captured tools must equal the expected sequence in order.
    case exactOrdered
    /// Captured tools must contain the expected names (any order).
    case containsAll
    /// At least one of the expected tools must appear.
    case containsAny
    /// The expected sequence must appear as an in-order subsequence
    /// (other tool calls in between are tolerated).
    case subsequence
}

// MARK: - Output Matcher

/// How the final assistant message is graded against expectations.
/// Multiple matchers can be combined via `.allOf` / `.anyOf`.
public indirect enum OutputMatcher: Codable, Equatable {
    /// No constraint on the output text. Pair with `expectedToolSequence` or
    /// `gradingRubric` for behavior-based cases.
    case any

    /// Substring (case-insensitive) must be present in the assistant text.
    case contains(String)

    /// Substring (case-insensitive) must NOT be present.
    case notContains(String)

    /// Anchored regex match against the assistant text (NSRegularExpression).
    case regex(String)

    /// All sub-matchers must succeed.
    case allOf([OutputMatcher])

    /// At least one sub-matcher must succeed.
    case anyOf([OutputMatcher])

    // Custom Codable so JSON cases stay compact.
    enum CodingKeys: String, CodingKey { case kind, value, items }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "any": self = .any
        case "contains":
            self = .contains(try c.decode(String.self, forKey: .value))
        case "not_contains":
            self = .notContains(try c.decode(String.self, forKey: .value))
        case "regex":
            self = .regex(try c.decode(String.self, forKey: .value))
        case "all_of":
            self = .allOf(try c.decode([OutputMatcher].self, forKey: .items))
        case "any_of":
            self = .anyOf(try c.decode([OutputMatcher].self, forKey: .items))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind, in: c,
                debugDescription: "Unknown OutputMatcher kind: \(kind)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .any:
            try c.encode("any", forKey: .kind)
        case .contains(let s):
            try c.encode("contains", forKey: .kind)
            try c.encode(s, forKey: .value)
        case .notContains(let s):
            try c.encode("not_contains", forKey: .kind)
            try c.encode(s, forKey: .value)
        case .regex(let s):
            try c.encode("regex", forKey: .kind)
            try c.encode(s, forKey: .value)
        case .allOf(let xs):
            try c.encode("all_of", forKey: .kind)
            try c.encode(xs, forKey: .items)
        case .anyOf(let xs):
            try c.encode("any_of", forKey: .kind)
            try c.encode(xs, forKey: .items)
        }
    }

    /// Evaluate this matcher against an assistant response. Returns the list of
    /// failure reasons (empty array == pass).
    public func failures(against text: String) -> [String] {
        let lower = text.lowercased()
        switch self {
        case .any:
            return []
        case .contains(let needle):
            return lower.contains(needle.lowercased()) ? [] : ["missing substring \"\(needle)\""]
        case .notContains(let needle):
            return lower.contains(needle.lowercased()) ? ["unexpected substring \"\(needle)\""] : []
        case .regex(let pattern):
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return ["invalid regex: \(pattern)"]
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return re.firstMatch(in: text, options: [], range: range) != nil
                ? [] : ["regex /\(pattern)/ did not match"]
        case .allOf(let xs):
            return xs.flatMap { $0.failures(against: text) }
        case .anyOf(let xs):
            let hits = xs.map { $0.failures(against: text).isEmpty }
            return hits.contains(true) ? [] : ["none of \(xs.count) any_of matchers passed"]
        }
    }
}
