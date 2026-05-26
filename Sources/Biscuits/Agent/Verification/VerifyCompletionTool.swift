import Foundation

// MARK: - VerifyCompletionTool
//
// AgentToolProvider that exposes the `verify_completion` tool to the model.
// The tool accepts a list of structured Claims, runs each one against the
// LinuxBridge / URLSession via VerificationGate, and returns a textual report
// of which claims passed and which failed. AutonomousAgentLoop reads the
// gate's session state separately to decide whether to mark a task complete.

@MainActor
final class VerifyCompletionTool: AgentToolProvider {
    let appID = "agent_verify_completion"
    let providedToolNames = ["verify_completion"]
    let toolVersion = "1.0.0"

    private let gate: VerificationGate

    init(gate: VerificationGate) {
        self.gate = gate
    }

    // MARK: - Tool Definitions

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        // Each claim is a free-form object with a `type` discriminator. We
        // describe the shape in the description because nested oneOf schemas
        // confuse some providers (Gemini in particular).
        let claimsProp: [String: Any] = [
            "type": "array",
            "description": """
            List of concrete claims that prove the task is done. Each claim is an object with a `type` field plus type-specific fields:
              • {"type": "fileExists", "path": "/abs/or/relative/path"}
              • {"type": "fileContains", "path": "...", "substring": "expected text"}
              • {"type": "commandSucceeds", "cmd": "shell command to run; passes if exit code == 0"}
              • {"type": "urlReturns", "url": "https://...", "statusCode": 200}
              • {"type": "testPasses", "testName": "name or filter; runs the project's test suite"}
            """,
            "items": ["type": "object"]
        ]

        let schema = MCPToolHelper.schema(
            properties: ["claims": claimsProp],
            required: ["claims"]
        )

        return [
            MCPToolHelper.tool(
                name: "verify_completion",
                description: "Run pre-completion verification. Submit concrete checkable claims (file exists, command succeeds, URL returns N, test passes). The autonomous loop will not let you mark a task complete until verify_completion returns overallPass=true. Use this BEFORE saying you are done.",
                schema: schema,
                format: format
            )
        ]
    }

    // MARK: - Execution

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()

        guard let claimsRaw = input.parameters["claims"]?.arrayValue else {
            return .failure(
                .permanent("Missing required parameter: 'claims' (array of claim objects)."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        var claims: [Claim] = []
        var decodeErrors: [String] = []
        for (idx, raw) in claimsRaw.enumerated() {
            guard let dict = raw.objectValue else {
                decodeErrors.append("claims[\(idx)]: not an object")
                continue
            }
            switch Self.decodeClaim(dict) {
            case .success(let claim):
                claims.append(claim)
            case .failure(let msg):
                decodeErrors.append("claims[\(idx)]: \(msg)")
            }
        }

        if !decodeErrors.isEmpty {
            return .failure(
                .permanent("Could not decode claims:\n" + decodeErrors.joined(separator: "\n")),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        guard !claims.isEmpty else {
            return .failure(
                .permanent("No claims provided. Submit at least one claim that proves the task is done."),
                metadata: .measured(start: start, toolVersion: toolVersion)
            )
        }

        let verification = await gate.runClaims(claims)
        let report = Self.formatReport(verification)
        return .success(
            .text(report),
            metadata: .measured(start: start, toolVersion: toolVersion)
        )
    }

    func describeToolCall(_ call: ToolCall) -> String {
        let count = call.arguments["claims"]?.arrayValue?.count ?? 0
        return "Verifying \(count) claim(s)"
    }

    func isReadOnly(_ toolName: String) -> Bool {
        // CRITICAL: returning true unconditionally lets `commandSucceeds`
        // run arbitrary shell through `bridge.exec` while telling the
        // PermissionMatrix and mutation-status escalation that this tool
        // has no side effects. Return false so the matrix's `.confirm`
        // rule on `verify_completion` actually fires. There is currently
        // NO per-claim shape gate — a pure `fileExists` claim still pays
        // the same confirmation cost as a `commandSucceeds` claim. That
        // is the conservative trade until a claim-aware classifier lands.
        // Also disables result caching for the gate, which is intended:
        // an `urlReturns` probe against a remote endpoint can change
        // between turns and stale-cached "success" would be deceptive.
        false
    }

    // MARK: - Claim Decoding

    /// Result of decoding a single claim dictionary. Modeled as an enum
    /// rather than `Result<Claim, String>` because Swift's `Result` requires
    /// `Failure: Error` and a string error message is lighter-weight than
    /// inventing an error type for this single call site.
    enum ClaimDecodeResult {
        case success(Claim)
        case failure(String)
    }

    /// Decode one claim dictionary into a `Claim` enum value. Returns either
    /// the claim or a human-readable parse error.
    static func decodeClaim(_ dict: [String: ToolValue]) -> ClaimDecodeResult {
        guard let typeRaw = dict["type"]?.stringValue else {
            return .failure("missing 'type' discriminator")
        }
        switch typeRaw {
        case "fileExists":
            guard let path = dict["path"]?.stringValue, !path.isEmpty else {
                return .failure("fileExists requires non-empty 'path'")
            }
            return .success(.fileExists(path: path))

        case "fileContains":
            guard let path = dict["path"]?.stringValue, !path.isEmpty else {
                return .failure("fileContains requires non-empty 'path'")
            }
            guard let sub = dict["substring"]?.stringValue, !sub.isEmpty else {
                return .failure("fileContains requires non-empty 'substring'")
            }
            return .success(.fileContains(path: path, substring: sub))

        case "commandSucceeds":
            guard let cmd = dict["cmd"]?.stringValue, !cmd.isEmpty else {
                return .failure("commandSucceeds requires non-empty 'cmd'")
            }
            return .success(.commandSucceeds(cmd: cmd))

        case "urlReturns":
            guard let url = dict["url"]?.stringValue, !url.isEmpty else {
                return .failure("urlReturns requires non-empty 'url'")
            }
            // Accept Int or Double for statusCode — some providers stringify
            // numbers when serializing tool args.
            let code = dict["statusCode"]?.intValue
                ?? dict["status_code"]?.intValue
                ?? 200
            return .success(.urlReturns(url: url, statusCode: code))

        case "testPasses":
            let name = dict["testName"]?.stringValue
                ?? dict["test_name"]?.stringValue
                ?? ""
            return .success(.testPasses(testName: name))

        default:
            return .failure("unknown claim type '\(typeRaw)'")
        }
    }

    // MARK: - Report Formatting

    static func formatReport(_ verification: Verification) -> String {
        var lines: [String] = []
        lines.append("Verification \(verification.overallPass ? "PASSED" : "FAILED")")
        lines.append("Ran \(verification.results.count) claim(s); \(verification.results.filter(\.passed).count) passed, \(verification.results.filter { !$0.passed }.count) failed.")
        lines.append("")
        for (idx, result) in verification.results.enumerated() {
            let marker = result.passed ? "✓" : "✗"
            lines.append("\(marker) \(idx + 1). \(result.claim.description) → \(result.actual)")
            if let detail = result.detail, !result.passed {
                lines.append("    \(detail)")
            }
        }
        if !verification.overallPass {
            lines.append("")
            lines.append("overallPass=false. Fix the failing claims and call verify_completion again.")
        }
        return lines.joined(separator: "\n")
    }
}
