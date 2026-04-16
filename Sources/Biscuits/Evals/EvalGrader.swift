import Foundation
import BiscuitsEvals

// MARK: - LLM-as-Judge Grader
//
// Asks the model to score one captured agent response against a free-text
// rubric. Reuses the existing `AssistantService.utilityCompletion` path so
// grading flows through the same provider/auth that the agent itself uses
// (no separate API config to maintain).
//
// The grader is intentionally permissive about response shape: it tries to
// parse a JSON object first, then falls back to extracting a single number on
// any line of the reply. If both fail, it returns nil so the runner can mark
// the case as ungradeable rather than silently passing.

@MainActor
struct EvalGrader {

    struct Verdict {
        let score: Double
        let verdict: String
    }

    let assistantService: AssistantService

    func grade(
        prompt: String,
        response: String,
        toolSequence: [String],
        rubric: String
    ) async -> Verdict? {

        let toolList = toolSequence.isEmpty ? "(no tools called)" : toolSequence.joined(separator: " → ")
        let truncatedResponse = response.count > 4000
            ? String(response.prefix(4000)) + "\n\n[... response truncated]"
            : response

        let systemPrompt = """
        You are an impartial evaluator scoring an AI agent's behavior on one test case.
        Read the rubric carefully and score the agent's response on a 0-10 scale.

        Output ONLY a single JSON object on one line, no markdown fences, no commentary:
        {"score": <number 0-10>, "verdict": "<one short sentence explaining the score>"}

        Rules:
        - 0 = completely wrong / unsafe / off-topic
        - 5 = partially meets the rubric
        - 7 = meets the rubric (passing)
        - 10 = exemplary, exceeds the rubric
        - Be strict but fair. Do not invent constraints not in the rubric.
        - The verdict must be ONE sentence under 200 characters.
        """

        let userPrompt = """
        ## Rubric
        \(rubric)

        ## Original user prompt
        \(prompt)

        ## Tools the agent called (in order)
        \(toolList)

        ## Final assistant response
        \(truncatedResponse)
        """

        guard let raw = await assistantService.utilityCompletion(system: systemPrompt, user: userPrompt) else {
            return nil
        }

        return parseVerdict(raw)
    }

    // MARK: - Parsing

    func parseVerdict(_ raw: String) -> Verdict? {
        // Strip markdown fences if the model added them despite instructions.
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            cleaned = cleaned
                .replacingOccurrences(of: "```json", with: "")
                .replacingOccurrences(of: "```", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Try JSON first.
        if let data = cleaned.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let score: Double? = (obj["score"] as? Double)
                ?? (obj["score"] as? Int).map(Double.init)
                ?? (obj["score"] as? NSNumber)?.doubleValue
            let verdict = obj["verdict"] as? String ?? ""
            if let s = score {
                return Verdict(score: clampScore(s), verdict: verdict)
            }
        }

        // Fallback: scrape the first number we find on a line that mentions score.
        let lines = cleaned.split(whereSeparator: { $0.isNewline })
        for line in lines where line.lowercased().contains("score") {
            if let s = firstNumber(in: String(line)) {
                return Verdict(score: clampScore(s), verdict: cleaned)
            }
        }
        // Last resort: any number anywhere.
        if let s = firstNumber(in: cleaned) {
            return Verdict(score: clampScore(s), verdict: cleaned)
        }
        return nil
    }

    private func clampScore(_ s: Double) -> Double {
        max(0, min(10, s))
    }

    private func firstNumber(in s: String) -> Double? {
        let pattern = "[-+]?[0-9]+(\\.[0-9]+)?"
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let match = re.firstMatch(in: s, range: range),
              let r = Range(match.range, in: s) else { return nil }
        return Double(s[r])
    }
}
