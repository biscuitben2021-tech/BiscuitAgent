import Foundation
import GRDB

// MARK: - Skill Engine
// Top-level orchestrator for the adaptive skill system.
// Conforms to AgentToolProvider so skills appear as tools to the LLM.
// Manages the full lifecycle: load → detect → author → test → evolve → deploy.

final class SkillEngine: AgentToolProvider {
    let appID = "skill_engine"
    let toolVersion = "1.0.0"

    private let store: SkillStore
    private let gapDetector: SkillGapDetector
    private let author: SkillAuthor
    private let settingsStore: BiscuitsSettingsStore
    private let eventStore: AgentEventStore?
    private let router: IntelligentToolRouter
    private let database: AgentDatabase?

    /// Called after deploying a skill to invalidate the AssistantToolRouter
    /// definition cache so newly deployed skills appear in the LLM tool catalog.
    /// Wired by IntelligenceBootstrap after registration.
    var onDefinitionCacheInvalidation: (() -> Void)?

    /// Called after each direct LLM call in executeWithSkill / gradeAssertions
    /// so CostGovernor can track tokens/cost that would otherwise be invisible.
    /// Receives (inputTokens, outputTokens, estimatedCostUSD).
    var onSkillLLMUsage: ((_ inputTokens: Int, _ outputTokens: Int, _ estimatedCost: Double) -> Void)?

    /// Currently loaded skill manifests (in-memory cache).
    private var loadedSkills: [String: SkillManifest] = [:]  // id -> manifest

    var providedToolNames: [String] {
        loadedSkills.values.map { "skill_\($0.name)" }
    }

    init(store: SkillStore, gapDetector: SkillGapDetector, author: SkillAuthor,
         settingsStore: BiscuitsSettingsStore, eventStore: AgentEventStore? = nil,
         router: IntelligentToolRouter, database: AgentDatabase? = nil) {
        self.store = store
        self.gapDetector = gapDetector
        self.author = author
        self.settingsStore = settingsStore
        self.eventStore = eventStore
        self.router = router
        self.database = database
    }

    // MARK: - Initialization

    /// Load all skills from disk and register them in the router.
    func initialize() async {
        let manifests = await store.loadAll()
        for manifest in manifests {
            loadedSkills[manifest.id] = manifest
            registerInRouter(manifest)
        }
        BiscuitsLog.assistant.info("Skill engine loaded \(manifests.count) skills")
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        loadedSkills.values.map { manifest in
            let schema = MCPToolHelper.schema(
                properties: [
                    "request": MCPToolHelper.stringProp("The user's request that this skill should handle."),
                ],
                required: ["request"]
            )
            return MCPToolHelper.tool(
                name: "skill_\(manifest.name)",
                description: manifest.triggerDescription,
                schema: schema,
                format: format
            )
        }
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let skillName = input.toolName.hasPrefix("skill_") ? String(input.toolName.dropFirst(6)) : input.toolName

        guard let manifest = loadedSkills.values.first(where: { $0.name == skillName }) else {
            return .failure(.notFound("Skill '\(skillName)' not found"), metadata: .measured(start: start, toolVersion: toolVersion))
        }

        guard let body = await store.loadBody(skillID: manifest.id) else {
            return .failure(.permanent("Skill body not found on disk"), metadata: .measured(start: start, toolVersion: toolVersion))
        }

        let request = input.parameters["request"]?.stringValue ?? ""

        // Execute: inject the SKILL.md as system context and run the request through LLM
        do {
            let result = try await executeWithSkill(body: body, request: request, manifest: manifest)

            // Log metric
            logMetric(skillID: manifest.id, query: request, success: true, durationMs: Date().timeIntervalSince(start) * 1000)

            return .success(.text(result), metadata: .measured(start: start, toolVersion: toolVersion))
        } catch {
            logMetric(skillID: manifest.id, query: request, success: false, durationMs: Date().timeIntervalSince(start) * 1000)
            return .failure(.transient("Skill execution failed: \(error.localizedDescription)"),
                          metadata: .measured(start: start, toolVersion: toolVersion))
        }
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let skillName = call.name.hasPrefix("skill_") ? String(call.name.dropFirst(6)) : call.name
        return "Using skill: \(skillName)"
    }

    func isReadOnly(_ toolName: String) -> Bool { true }

    // MARK: - Gap Detection & Building

    /// Run the full detect → author → deploy cycle for new gaps.
    func detectAndBuildSkills() async {
        let gaps = gapDetector.detectGaps()
        guard !gaps.isEmpty else { return }

        BiscuitsLog.assistant.info("Skill engine detected \(gaps.count) gaps")

        for gap in gaps.prefix(3) where gap.severity > 0.5 {
            do {
                let (manifest, body) = try await author.authorSkill(for: gap)
                try await store.save(manifest: manifest, body: body)

                // Generate test cases
                let testCases = try await author.generateTestCases(for: manifest, body: body)
                if !testCases.isEmpty {
                    try await store.saveTestCases(skillID: manifest.id, cases: testCases)
                }

                // Deploy immediately (testing and evolution can happen in background)
                await deploySkill(manifest: manifest)

                eventStore?.log(AgentEvent(
                    type: .skillInvocation,
                    level: .userFacing,
                    toolName: "skill_\(manifest.name)",
                    outputStatus: true,
                    metadata: ["action": "created", "gap": gap.type.rawValue, "version": manifest.version]
                ))
            } catch {
                BiscuitsLog.assistant.error("Failed to build skill for gap: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Test Execution & Grading

    /// Run a single test case through the skill and return (response, durationSeconds).
    private func executeTestCase(_ testCase: SkillTestCase, withBody body: String, manifest: SkillManifest) async -> (String, Double) {
        let start = Date()
        do {
            let response = try await executeWithSkill(body: body, request: testCase.prompt, manifest: manifest)
            return (response, Date().timeIntervalSince(start))
        } catch {
            return ("ERROR: \(error.localizedDescription)", Date().timeIntervalSince(start))
        }
    }

    /// Grade assertions against a skill response using LLM-as-judge.
    private func gradeAssertions(_ assertions: [SkillAssertion], against response: String) async -> [AssertionResult] {
        var results: [AssertionResult] = []

        for assertion in assertions {
            switch assertion.type {
            case .noError:
                // Grade locally: response should be non-empty and not contain error markers
                let hasError = response.hasPrefix("ERROR:") || response.isEmpty
                results.append(AssertionResult(text: assertion.text, passed: !hasError, evidence: hasError ? "Response contains error or is empty" : "No error detected"))

            case .containsText:
                let passed = response.lowercased().contains(assertion.text.lowercased())
                results.append(AssertionResult(text: assertion.text, passed: passed, evidence: passed ? "Text found in response" : "Text not found in response"))

            case .structuralMatch, .countMatch, .accuracyThreshold:
                // Use LLM-as-judge for complex assertions
                do {
                    let judgeResponse = try await author.callLLM(
                        system: """
                        You are a test assertion evaluator. Given a response and an assertion, determine if the assertion passes.
                        Reply ONLY with JSON: {"passed": true/false, "evidence": "brief explanation"}
                        """,
                        user: "Response:\n\(response.prefix(2000))\n\nAssertion (\(assertion.type.rawValue)): \(assertion.text)"
                    )
                    if let data = judgeResponse.data(using: .utf8),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let passed = json["passed"] as? Bool {
                        let evidence = json["evidence"] as? String ?? ""
                        results.append(AssertionResult(text: assertion.text, passed: passed, evidence: evidence))
                    } else {
                        // Extract from text if JSON parse fails
                        let passed = judgeResponse.lowercased().contains("\"passed\": true") || judgeResponse.lowercased().contains("\"passed\":true")
                        results.append(AssertionResult(text: assertion.text, passed: passed, evidence: judgeResponse.prefix(200).description))
                    }
                } catch {
                    results.append(AssertionResult(text: assertion.text, passed: false, evidence: "Judge call failed: \(error.localizedDescription)"))
                }
            }
        }

        return results
    }

    /// Run dual-path benchmark: with-skill vs baseline. Returns nil if no test cases exist.
    private func runBenchmark(skillID: String, body: String, manifest: SkillManifest, iteration: Int = 0) async -> SkillBenchmark? {
        let testCases = await store.loadTestCases(skillID: skillID)
        guard !testCases.isEmpty else { return nil }

        // Run with skill
        var skillResults: [SkillTestResult] = []
        var skillTotalTokens = 0
        var skillTotalDuration: Double = 0

        for testCase in testCases {
            let (response, duration) = await executeTestCase(testCase, withBody: body, manifest: manifest)
            let assertionResults = await gradeAssertions(testCase.assertions, against: response)
            skillResults.append(SkillTestResult(evalID: testCase.id, expectations: assertionResults))
            skillTotalTokens += response.count / 4  // Rough token estimate
            skillTotalDuration += duration
        }

        // Run baseline (minimal system prompt, no skill)
        let baselineBody = "You are a helpful assistant. Answer the user's request to the best of your ability."
        var baselineResults: [SkillTestResult] = []
        var baselineTotalTokens = 0
        var baselineTotalDuration: Double = 0

        for testCase in testCases {
            let (response, duration) = await executeTestCase(testCase, withBody: baselineBody, manifest: manifest)
            let assertionResults = await gradeAssertions(testCase.assertions, against: response)
            baselineResults.append(SkillTestResult(evalID: testCase.id, expectations: assertionResults))
            baselineTotalTokens += response.count / 4
            baselineTotalDuration += duration
        }

        let count = max(1.0, Double(testCases.count))
        let skillMetrics = BenchmarkMetrics(
            passRate: skillResults.map(\.passRate).reduce(0, +) / count,
            avgTokens: Int(Double(skillTotalTokens) / count),
            avgDurationSeconds: skillTotalDuration / count
        )
        let baselineMetrics = BenchmarkMetrics(
            passRate: baselineResults.map(\.passRate).reduce(0, +) / count,
            avgTokens: Int(Double(baselineTotalTokens) / count),
            avgDurationSeconds: baselineTotalDuration / count
        )

        let benchmark = SkillBenchmark(
            skillName: manifest.name,
            withSkill: skillMetrics,
            baseline: baselineMetrics,
            iterationNumber: iteration,
            timestamp: Date()
        )

        try? await store.saveBenchmark(skillID: skillID, benchmark: benchmark)
        return benchmark
    }

    /// Analyze eval quality to detect non-discriminating, always-failing, or flaky assertions.
    private func analyzeEvalQuality(_ results: [SkillTestResult]) -> String {
        var diagnostics: [String] = []

        // Check for always-passing assertions (non-discriminating)
        let allAssertions = results.flatMap(\.expectations)
        let grouped = Dictionary(grouping: allAssertions, by: \.text)
        for (text, instances) in grouped {
            let passCount = instances.filter(\.passed).count
            if passCount == instances.count && instances.count > 1 {
                diagnostics.append("Non-discriminating assertion (always passes): '\(text)'")
            }
            if passCount == 0 && instances.count > 1 {
                diagnostics.append("Always-failing assertion: '\(text)' — may be too strict or incorrectly specified")
            }
        }

        // Check for flaky evals (inconsistent across same-type assertions)
        for result in results {
            let rates = result.expectations.map(\.passed)
            if rates.contains(true) && rates.contains(false) && rates.count >= 3 {
                diagnostics.append("Flaky eval \(result.evalID): mixed pass/fail across assertions")
            }
        }

        return diagnostics.isEmpty ? "All assertions look healthy." : diagnostics.joined(separator: "\n")
    }

    // MARK: - Evolution

    /// Evolve a skill through mutation rounds. Stops after 5 iterations or when improvement plateaus.
    func evolveSkill(skillID: String, feedback: String) async {
        var manifest: SkillManifest
        if let cached = loadedSkills[skillID] {
            manifest = cached
        } else if let loaded = await store.loadManifest(skillID: skillID) {
            manifest = loaded
        } else { return }
        guard var body = await store.loadBody(skillID: skillID) else { return }

        let strategies: [MutationStrategy] = [.rewriteInstructions, .addExamples, .addReferences]
        var bestScore = manifest.benchmarkScore ?? 0
        var bestTestResults: [SkillTestResult] = []
        var evolvedFeedback = feedback

        for iteration in 0..<5 {
            let strategy = strategies[iteration % strategies.count]

            do {
                // Snapshot current version before mutation
                let snapshot = SkillVersion(manifest: manifest, body: body, benchmark: await store.loadBenchmark(skillID: skillID))
                try await store.saveVersion(snapshot, skillID: skillID)

                // Mutate
                let (newManifest, newBody) = try await author.mutate(manifest: manifest, body: body, strategy: strategy, feedback: evolvedFeedback)

                // Run dual-path benchmark
                guard let benchmark = await runBenchmark(skillID: skillID, body: newBody, manifest: newManifest, iteration: iteration) else {
                    BiscuitsLog.assistant.info("Skill evolution: no test cases, skipping benchmark")
                    break
                }

                let newScore = benchmark.withSkill.passRate

                if newScore > bestScore {
                    manifest = newManifest
                    manifest.bumpPatch()
                    manifest.benchmarkScore = newScore
                    body = newBody
                    bestScore = newScore

                    // Collect test results for trigger optimization
                    let testCases = await store.loadTestCases(skillID: skillID)
                    bestTestResults = []
                    for testCase in testCases {
                        let (response, _) = await executeTestCase(testCase, withBody: body, manifest: manifest)
                        let assertionResults = await gradeAssertions(testCase.assertions, against: response)
                        bestTestResults.append(SkillTestResult(evalID: testCase.id, expectations: assertionResults))
                    }

                    // Analyze eval quality for next iteration feedback
                    let qualityDiagnostics = analyzeEvalQuality(bestTestResults)
                    evolvedFeedback = "\(feedback)\n\nEval diagnostics:\n\(qualityDiagnostics)"

                    try await store.save(manifest: manifest, body: body)

                    BiscuitsLog.assistant.info("Skill '\(manifest.name)' improved: \(String(format: "%.1f%%", newScore * 100)) (delta: +\(String(format: "%.1f%%", benchmark.passRateDelta * 100)))")
                } else {
                    // No improvement — stop evolving
                    BiscuitsLog.assistant.info("Skill '\(manifest.name)' evolution plateaued at iteration \(iteration)")
                    break
                }
            } catch {
                BiscuitsLog.assistant.error("Skill evolution iteration \(iteration) failed: \(error.localizedDescription)")
                break
            }
        }

        // Optimize trigger description if skill is good enough
        if bestScore > 0.7 && !bestTestResults.isEmpty {
            do {
                let optimized = try await author.optimizeTriggerDescription(manifest: manifest, evalResults: bestTestResults)
                if !optimized.isEmpty {
                    manifest.triggerDescription = optimized
                    try await store.save(manifest: manifest, body: body)
                    BiscuitsLog.assistant.info("Skill '\(manifest.name)' trigger description optimized")
                }
            } catch {
                BiscuitsLog.assistant.error("Trigger optimization failed: \(error.localizedDescription)")
            }
        }

        // Update loaded skill
        loadedSkills[skillID] = manifest
        registerInRouter(manifest)
    }

    // MARK: - Auto-test

    /// Auto-test a newly created skill if the setting is enabled.
    func autoTestIfEnabled(skillID: String) async {
        let enabled = await MainActor.run { settingsStore.settings.autoTestNewSkills }
        guard enabled else { return }
        guard let manifest = loadedSkills[skillID] else { return }
        guard let body = await store.loadBody(skillID: skillID) else { return }

        BiscuitsLog.assistant.info("Auto-testing new skill: \(manifest.name)")
        let benchmark = await runBenchmark(skillID: skillID, body: body, manifest: manifest)
        if let benchmark {
            BiscuitsLog.assistant.info("Auto-test result for '\(manifest.name)': pass rate \(String(format: "%.1f%%", benchmark.withSkill.passRate * 100)) (baseline \(String(format: "%.1f%%", benchmark.baseline.passRate * 100)))")
        } else {
            BiscuitsLog.assistant.info("Auto-test skipped for '\(manifest.name)': no test cases")
        }
    }

    /// Optional vector store for embedding skill descriptions on deploy.
    /// Set by SelfLearningCoordinator during setup.
    var vectorStore: MemoryVectorStore?

    // MARK: - Deployment

    func deploySkill(manifest: SkillManifest) async {
        loadedSkills[manifest.id] = manifest
        registerInRouter(manifest)

        // SLL: Embed the skill description in the vector store for semantic retrieval
        if let vectorStore {
            let embeddingText = "\(manifest.triggerDescription) \(manifest.description)"
            try? vectorStore.storeEmbedding(sourceID: manifest.id, sourceType: "skill", text: embeddingText)
            BiscuitsLog.learning.info("Embedded skill '\(manifest.name)' in vector store")
        }

        // Invalidate the AssistantToolRouter definition cache so the new
        // skill's tool definition appears in the LLM catalog immediately,
        // not only after an unrelated cache-bust event.
        onDefinitionCacheInvalidation?()

        BiscuitsLog.assistant.info("Deployed skill: \(manifest.name) v\(manifest.version)")
    }

    // MARK: - Helpers

    private func registerInRouter(_ manifest: SkillManifest) {
        router.registerTool(ToolRouteEntry(
            name: "skill_\(manifest.name)",
            description: manifest.triggerDescription,
            keywords: manifest.keywordSet,
            entityTypes: [],
            isSkill: true
        ))
    }

    private func executeWithSkill(body: String, request: String, manifest: SkillManifest) async throws -> String {
        let settings = await MainActor.run { settingsStore.settings }
        guard settings.isModelConfigured else { throw AssistantServiceError.noModelConfigured }
        let credential = settings.apiKey.trimmedBiscuitsValue
        // Local providers (Ollama, LM Studio) need no API key
        guard !credential.isEmpty || settings.modelProvider.isLocal else { throw AssistantServiceError.noModelConfigured }

        let systemPrompt = "You are executing the '\(manifest.name)' skill.\n\n\(body)"
        let messages: [[String: Any]] = [["role": "user", "content": request]]

        var httpRequest: URLRequest
        let reqBody: [String: Any]

        if settings.modelProvider.usesAnthropicAPI {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/messages") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            httpRequest = URLRequest(url: url)
            httpRequest.httpMethod = "POST"
            httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            httpRequest.setValue(credential, forHTTPHeaderField: "x-api-key")
            httpRequest.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            reqBody = ["model": settings.resolvedModelName, "max_tokens": 4096, "system": systemPrompt, "messages": messages]
        } else {
            let base = settings.resolvedBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !base.isEmpty, let url = URL(string: "\(base)/v1/chat/completions") else {
                throw AssistantServiceError.apiError("No API endpoint configured.")
            }
            httpRequest = URLRequest(url: url)
            httpRequest.httpMethod = "POST"
            httpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            httpRequest.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
            reqBody = ["model": settings.resolvedModelName, settings.openAIChatTokenParameterName: 4096,
                       "messages": [["role": "system", "content": systemPrompt]] + messages]
        }
        httpRequest.httpBody = try JSONSerialization.data(withJSONObject: reqBody)

        // SSRF: settings-derived host (LLM provider URL). See audit table in
        // SSRFGuardedFetcher.swift.
        let (data, resp) = try await URLSession.shared.data(for: httpRequest)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw AssistantServiceError.apiError("Skill execution LLM call failed")
        }

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        // Report usage to CostGovernor so per-skill LLM calls are tracked
        // against conversation / daily / monthly caps.
        if let usage = json?["usage"] as? [String: Any] {
            let inputTokens = (usage["input_tokens"] as? Int) ?? (usage["prompt_tokens"] as? Int) ?? 0
            let outputTokens = (usage["output_tokens"] as? Int) ?? (usage["completion_tokens"] as? Int) ?? 0
            onSkillLLMUsage?(inputTokens, outputTokens, 0)
        }
        if settings.modelProvider.usesAnthropicAPI {
            if let c = json?["content"] as? [[String: Any]], let t = c.first?["text"] as? String { return t }
        } else {
            if let c = json?["choices"] as? [[String: Any]], let m = c.first?["message"] as? [String: Any],
               let t = m["content"] as? String { return t }
        }
        throw AssistantServiceError.decodingError("Could not extract text from skill execution response")
    }

    private func logMetric(skillID: String, query: String, success: Bool, durationMs: Double) {
        guard let database else { return }
        let metric = SkillMetric(skillID: skillID, query: query, success: success, durationMs: durationMs)
        do {
            try database.dbPool.write { db in try metric.insert(db) }
        } catch {
            BiscuitsLog.storage.error("Failed to log skill metric: \(error.localizedDescription)")
        }
    }
}
