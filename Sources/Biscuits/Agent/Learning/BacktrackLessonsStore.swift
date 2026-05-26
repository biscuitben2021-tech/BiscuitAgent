import Foundation
import Combine
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Backtrack Lessons Store
//
// Append-only markdown ledger of "rules of thumb" the agent learned by
// backing out of a dead end. Two callers write into it:
//
//   1. `GoalStackProvider.executeBacktrack` — the LLM voluntarily abandons
//      a subtree and explains why. Recorded with category "backtrack".
//   2. `AutonomousAgentLoop.executeTask` — the loop hits the per-task error
//      budget and pivots in-process. Recorded with category "auto_backtrack".
//
// File location: `~/Library/Application Support/Biscuits/v2/Memory/lessons.md`
//
// Why a separate type instead of extending the existing
// `Agent/Uncertainty/LessonsStore` actor: that one is the calibrator's
// dismissed-question history (DismissedPattern { question, goal, assumption })
// living under `v2/Uncertainty/`. Conflating two semantically distinct
// "lessons" notions in one type would muddle them and force every reader to
// disambiguate by category. Two small stores beat one polymorphic one.
//
// **Out of scope** for this prompt (intentional, see `// TODO(prompt 17)`):
//   - LLM call to *generate* a polished rule-of-thumb wording. The caller
//     passes raw `body` text right now.
//   - System-prompt injection so the agent reads its own lessons before
//     planning a new task. The `recentLessons` accessors are the hooks the
//     future PR will wire into `AssistantService.buildSystemPromptBlocks`.
//   - Periodic pruning. The file just grows; the user can edit/delete by
//     hand or hit a future "reset lessons" settings button.

@MainActor
final class BacktrackLessonsStore: ObservableObject {

    struct Lesson: Identifiable, Equatable {
        let id: UUID
        let date: Date
        let category: String
        let body: String
    }

    /// In-memory mirror so SwiftUI views (a future "Lessons" panel) can
    /// observe additions without re-reading the file. Capped to keep
    /// `@Published` updates cheap.
    @Published private(set) var lessons: [Lesson] = []

    private let fileURL: URL

    init(directory: URL = BiscuitsStorage.directory(named: "v2/Memory")) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.fileURL = directory.appendingPathComponent("lessons.md")
        loadFromDisk()
    }

    // MARK: - Public API

    /// Append a single lesson. Best-effort: write errors are logged and
    /// swallowed because the loop must keep running even if the disk is
    /// full or the file is locked.
    ///
    /// When `conversationTouchedCredentials` is true the body may contain
    /// paraphrased credential material — replace the raw text with a
    /// redaction placeholder so secrets don't leak into the long-lived
    /// `lessons.md` file (and from there into SkillEvolver prompts).
    func appendLesson(category: String, body: String, conversationTouchedCredentials: Bool = false) {
        let sanitized: String
        if conversationTouchedCredentials {
            sanitized = "[REDACTED — credentials-gated tool output paraphrased into backtrack reason]"
        } else {
            sanitized = body
        }
        let trimmed = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let lesson = Lesson(
            id: UUID(),
            date: Date(),
            category: category,
            body: trimmed
        )
        lessons.append(lesson)
        if lessons.count > 500 {
            lessons.removeFirst(lessons.count - 500)
        }
        appendToFile(lesson)
    }

    /// Newest-first slice for system-prompt injection (TODO prompt 17) and
    /// for any future "Lessons" UI panel. Defaults to 30 to keep the prompt
    /// budget bounded.
    // TODO(prompt 17): inject result into AssistantService system prompt
    func recentLessons(limit: Int = 30) -> [Lesson] {
        Array(lessons.suffix(limit).reversed())
    }

    /// Same shape, filtered to a single category. Useful when the agent
    /// wants only "auto_backtrack" lessons (i.e. things it learned from
    /// hard failures, not soft model decisions).
    // TODO(prompt 17): inject result into AssistantService system prompt
    func recentLessons(matching category: String, limit: Int = 30) -> [Lesson] {
        Array(lessons.filter { $0.category == category }.suffix(limit).reversed())
    }

    /// Wipe everything. Exposed for the future "reset lessons" settings
    /// button. Idempotent — calling on a missing file is fine.
    func reset() {
        lessons.removeAll()
        try? FileManager.default.removeItem(at: fileURL)
    }

    // MARK: - Private

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let raw = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
        // Parse the body lines under the "## Lessons" header. Format:
        //   - 2026-04-07 14:33 [backtrack] body text here
        // Anything malformed is dropped silently — the file is human-editable
        // and an editor mishap shouldn't crash the agent.
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        var inLessons = false
        for line in raw.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("## Lessons") {
                inLessons = true
                continue
            }
            guard inLessons, trimmed.hasPrefix("- ") else { continue }
            let body = String(trimmed.dropFirst(2))
            // body looks like: "2026-04-07 14:33 [category] body text"
            guard body.count >= 18 else { continue }
            let dateStr = String(body.prefix(16))
            let rest = body.dropFirst(16).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("["), let close = rest.firstIndex(of: "]") else { continue }
            let category = String(rest[rest.index(after: rest.startIndex)..<close])
            let text = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespaces)
            let date = formatter.date(from: dateStr) ?? Date()
            lessons.append(Lesson(id: UUID(), date: date, category: category, body: text))
        }
        if lessons.count > 500 {
            lessons.removeFirst(lessons.count - 500)
        }
    }

    /// File-handle append idiom copied from `LessonsStore.appendToFile`
    /// (Sources/Biscuits/Agent/Uncertainty/LessonsStore.swift:200-216):
    /// open for writing, seek to end, write the new line, close. Errors are
    /// logged via `BiscuitsLog.storage` and swallowed — losing one lesson is
    /// recoverable, throwing here would derail the loop.
    private func appendToFile(_ lesson: Lesson) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        let line = "- \(formatter.string(from: lesson.date)) [\(lesson.category)] \(lesson.body.singleLine())\n"
        let data = Data(line.utf8)

        if FileManager.default.fileExists(atPath: fileURL.path) {
            do {
                let handle = try FileHandle(forWritingTo: fileURL)
                defer { try? handle.close() }
                _ = try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } catch {
                BiscuitsLog.storage.error("BacktrackLessonsStore.append failed: \(error.localizedDescription)")
            }
        } else {
            // Seed with a header so a fresh user opening the file in an
            // editor knows what it is and that it's safe to edit.
            let header = """
            # Failure Lessons

            This file accumulates rules-of-thumb the agent learned from its own failures.
            Edit or delete entries freely.

            ## Lessons

            """
            // TOCTOU guard (drift from fix #91 pattern): each lesson `line`
            // is an LLM-paraphrased rule-of-thumb extracted from a failed
            // tool trace — frequently references URL paths, tool args, and
            // error text the agent observed, any of which can contain
            // credentials pulled from upstream tool output. Narrow the seed
            // write to 0600.
            let oldMask = umask(0o077)
            defer { umask(oldMask) }
            do {
                try (header + line).write(to: fileURL, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            } catch {
                BiscuitsLog.storage.error("BacktrackLessonsStore.seed failed: \(error.localizedDescription)")
            }
        }
    }
}

private extension String {
    /// Strip newlines so a multi-line body still serialises onto a single
    /// markdown line. The lessons file is line-delimited.
    func singleLine() -> String {
        replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
