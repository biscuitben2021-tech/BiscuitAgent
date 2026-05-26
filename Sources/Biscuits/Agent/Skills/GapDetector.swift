import Foundation

// MARK: - Skill Gap Detector
// Analyzes event logs, memory, and router data to identify capability gaps
// that the skill engine should address.

final class SkillGapDetector {
    private let eventStore: AgentEventStore
    private let memoryGraph: MemoryGraphStore?
    private let router: IntelligentToolRouter

    init(eventStore: AgentEventStore, memoryGraph: MemoryGraphStore? = nil, router: IntelligentToolRouter) {
        self.eventStore = eventStore
        self.memoryGraph = memoryGraph
        self.router = router
    }

    /// Run all detection strategies and return deduplicated gaps sorted by severity.
    func detectGaps(lookbackHours: Int = 24) -> [SkillGap] {
        let since = Date().addingTimeInterval(-Double(lookbackHours) * 3600)
        var gaps: [SkillGap] = []

        gaps.append(contentsOf: detectToolFailures(since: since))
        gaps.append(contentsOf: detectRepeatedStruggles(since: since))
        gaps.append(contentsOf: detectMissingCapabilities(since: since))
        gaps.append(contentsOf: detectSlowPerformance(since: since))

        // Deduplicate by description similarity
        return deduplicateGaps(gaps).sorted { $0.severity > $1.severity }
    }

    // MARK: - Strategy 1: Tool Failures

    /// Flag tools with >30% failure rate as WEAK, 100% as MISSING.
    private func detectToolFailures(since: Date) -> [SkillGap] {
        let stats = eventStore.toolCallStats(since: since)
        var gaps: [SkillGap] = []

        for (toolName, stat) in stats where stat.callCount >= 3 {
            let failRate = 1.0 - stat.successRate
            if failRate >= 1.0 {
                gaps.append(SkillGap(
                    type: .missing,
                    toolName: toolName,
                    description: "Tool '\(toolName)' fails on every invocation (\(stat.callCount) calls, 0 successes)",
                    evidence: ["callCount: \(stat.callCount)", "successRate: 0%"],
                    severity: 1.0
                ))
            } else if failRate > 0.3 {
                gaps.append(SkillGap(
                    type: .weak,
                    toolName: toolName,
                    description: "Tool '\(toolName)' has high failure rate (\(Int(failRate * 100))% failures over \(stat.callCount) calls)",
                    evidence: ["callCount: \(stat.callCount)", "failRate: \(Int(failRate * 100))%"],
                    severity: min(failRate, 0.9)
                ))
            }
        }

        return gaps
    }

    // MARK: - Strategy 2: Repeated Struggles

    /// Detect when the same or similar queries are retried in short windows.
    private func detectRepeatedStruggles(since: Date) -> [SkillGap] {
        let events = eventStore.query(type: .toolCall, since: since, limit: 500)
        var gaps: [SkillGap] = []

        // Group by toolName and look for clusters of failures
        var failuresByTool: [String: [AgentEvent]] = [:]
        for event in events where event.outputStatus == false {
            let tool = event.toolName ?? "unknown"
            failuresByTool[tool, default: []].append(event)
        }

        for (tool, failures) in failuresByTool where failures.count >= 3 {
            // Check if failures are clustered in time (within 5 minutes of each other)
            let sorted = failures.sorted { $0.timestamp < $1.timestamp }
            var clusterCount = 1
            for i in 1..<sorted.count {
                if sorted[i].timestamp.timeIntervalSince(sorted[i-1].timestamp) < 300 {
                    clusterCount += 1
                }
            }

            if clusterCount >= 3 {
                gaps.append(SkillGap(
                    type: .weak,
                    toolName: tool,
                    description: "Repeated failures on '\(tool)' — \(clusterCount) failures in quick succession",
                    evidence: ["clusteredFailures: \(clusterCount)", "totalFailures: \(failures.count)"],
                    severity: min(Double(clusterCount) * 0.2, 0.8)
                ))
            }
        }

        return gaps
    }

    // MARK: - Strategy 3: Missing Capabilities

    /// Detect requests where the router couldn't find a good tool match.
    private func detectMissingCapabilities(since: Date) -> [SkillGap] {
        // Look for tool-call events that failed with TOOL_ERROR — these are
        // the ones emitted by AssistantService/CodeActRPCWatcher when tool
        // dispatch fails. We query .toolCall (not .error) because TOOL_ERROR
        // is only attached to .toolCall rows.
        let toolCallEvents = eventStore.query(type: .toolCall, since: since, limit: 500)
        var gaps: [SkillGap] = []

        // Count events that indicate missing/unmatched tools
        var missingToolErrors = 0
        for event in toolCallEvents {
            if event.errorCode == "TOOL_ERROR" {
                missingToolErrors += 1
            }
        }

        if missingToolErrors >= 3 {
            gaps.append(SkillGap(
                type: .missing,
                description: "\(missingToolErrors) requests couldn't find a matching tool in the recent lookback window",
                evidence: ["unmatchedRequests: \(missingToolErrors)"],
                severity: min(Double(missingToolErrors) * 0.15, 0.85)
            ))
        }

        return gaps
    }

    // MARK: - Strategy 4: Slow Performance

    /// Flag tools where average duration exceeds 10 seconds.
    private func detectSlowPerformance(since: Date) -> [SkillGap] {
        let stats = eventStore.toolCallStats(since: since)
        var gaps: [SkillGap] = []

        for (toolName, stat) in stats where stat.callCount >= 5 {
            if stat.avgDurationMs > 10000 {
                gaps.append(SkillGap(
                    type: .weak,
                    toolName: toolName,
                    description: "Tool '\(toolName)' is slow — average \(Int(stat.avgDurationMs))ms per call (\(stat.callCount) calls)",
                    evidence: ["avgDurationMs: \(Int(stat.avgDurationMs))", "callCount: \(stat.callCount)"],
                    severity: min(stat.avgDurationMs / 30000, 0.6)
                ))
            }
        }

        return gaps
    }

    // MARK: - Deduplication

    private func deduplicateGaps(_ gaps: [SkillGap]) -> [SkillGap] {
        var seen: [String: SkillGap] = [:]
        for gap in gaps {
            let key = gap.toolName ?? gap.description.prefix(50).lowercased()
            if let existing = seen[key] {
                // Keep the higher severity one
                if gap.severity > existing.severity { seen[key] = gap }
            } else {
                seen[key] = gap
            }
        }
        return Array(seen.values)
    }
}
