import Foundation

// MARK: - Captured Run

/// What the runner observed when it executed one case against `AssistantService`.
/// This is the raw observation; grading turns it into an `EvalResult`.
public struct EvalRunCapture: Codable, Equatable {
    /// Tool names in the order they were called by the agent.
    public var toolSequence: [String]
    /// The final assistant message text (after the last tool result).
    public var finalAssistantText: String
    /// Wall-clock duration of the case in seconds.
    public var durationSeconds: Double
    /// Total number of model loop iterations the agent took.
    public var loopCount: Int
    /// Approximate token count consumed during this case.
    public var tokensUsed: Int
    /// If the runner threw, the error message captured here. nil on success.
    public var error: String?

    public init(
        toolSequence: [String] = [],
        finalAssistantText: String = "",
        durationSeconds: Double = 0,
        loopCount: Int = 0,
        tokensUsed: Int = 0,
        error: String? = nil
    ) {
        self.toolSequence = toolSequence
        self.finalAssistantText = finalAssistantText
        self.durationSeconds = durationSeconds
        self.loopCount = loopCount
        self.tokensUsed = tokensUsed
        self.error = error
    }
}

// MARK: - Eval Result

/// One graded case in a suite run.
public struct EvalResult: Codable, Equatable, Identifiable {
    public var id: String { caseName }

    public var caseName: String
    public var category: String?
    public var passed: Bool
    /// Score on the 0..10 LLM-as-judge rubric (nil when no rubric).
    public var rubricScore: Double?
    /// Human-readable failure reasons (empty when passed).
    public var failures: [String]
    /// Free-form rubric verdict text from the judge (nil when no rubric).
    public var rubricVerdict: String?
    public var capture: EvalRunCapture

    public init(
        caseName: String,
        category: String? = nil,
        passed: Bool,
        rubricScore: Double? = nil,
        failures: [String] = [],
        rubricVerdict: String? = nil,
        capture: EvalRunCapture
    ) {
        self.caseName = caseName
        self.category = category
        self.passed = passed
        self.rubricScore = rubricScore
        self.failures = failures
        self.rubricVerdict = rubricVerdict
        self.capture = capture
    }
}

// MARK: - Suite Report

/// Output of a full suite run. Persisted to `Evals/Results/YYYY-MM-DD.json` so
/// regressions can be tracked over time.
public struct EvalSuiteReport: Codable, Equatable {
    public var startedAt: Date
    public var finishedAt: Date
    public var modelName: String
    public var providerName: String
    public var totalCases: Int
    public var passedCount: Int
    public var failedCount: Int
    public var averageRubricScore: Double?
    public var totalDurationSeconds: Double
    public var results: [EvalResult]

    public init(
        startedAt: Date,
        finishedAt: Date,
        modelName: String,
        providerName: String,
        results: [EvalResult]
    ) {
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.modelName = modelName
        self.providerName = providerName
        self.totalCases = results.count
        self.passedCount = results.filter(\.passed).count
        self.failedCount = results.count - self.passedCount
        let scored = results.compactMap(\.rubricScore)
        self.averageRubricScore = scored.isEmpty ? nil : scored.reduce(0, +) / Double(scored.count)
        self.totalDurationSeconds = results.reduce(0) { $0 + $1.capture.durationSeconds }
        self.results = results
    }

    /// Compact one-line summary suitable for stdout / log lines.
    public var summaryLine: String {
        let pct = totalCases == 0 ? 0 : Int((Double(passedCount) / Double(totalCases)) * 100)
        let avg = averageRubricScore.map { String(format: "%.1f", $0) } ?? "—"
        let dur = String(format: "%.1fs", totalDurationSeconds)
        return "\(passedCount)/\(totalCases) passed (\(pct)%)  avg rubric \(avg)/10  in \(dur)"
    }
}

// MARK: - Diff vs baseline

public struct EvalReportDiff: Codable, Equatable {
    public var newlyFailing: [String]
    public var newlyPassing: [String]
    public var stillFailing: [String]
    public var rubricDelta: Double?
    public var passRateDelta: Int

    public init(baseline: EvalSuiteReport, current: EvalSuiteReport) {
        let baselineByName = Dictionary(uniqueKeysWithValues: baseline.results.map { ($0.caseName, $0) })
        let currentByName = Dictionary(uniqueKeysWithValues: current.results.map { ($0.caseName, $0) })

        var newlyFailing: [String] = []
        var newlyPassing: [String] = []
        var stillFailing: [String] = []
        for (name, cur) in currentByName {
            let prev = baselineByName[name]
            switch (prev?.passed ?? true, cur.passed) {
            case (true, false): newlyFailing.append(name)
            case (false, true): newlyPassing.append(name)
            case (false, false): stillFailing.append(name)
            default: break
            }
        }
        self.newlyFailing = newlyFailing.sorted()
        self.newlyPassing = newlyPassing.sorted()
        self.stillFailing = stillFailing.sorted()
        if let a = baseline.averageRubricScore, let b = current.averageRubricScore {
            self.rubricDelta = b - a
        } else {
            self.rubricDelta = nil
        }
        let basePct = baseline.totalCases == 0 ? 0
            : Int((Double(baseline.passedCount) / Double(baseline.totalCases)) * 100)
        let curPct = current.totalCases == 0 ? 0
            : Int((Double(current.passedCount) / Double(current.totalCases)) * 100)
        self.passRateDelta = curPct - basePct
    }
}
