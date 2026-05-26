import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Lessons Store
//
// Persistent file-based store for the `UncertaintyCalibrator`.
//
//   ~/Library/Application Support/Biscuits/v2/Uncertainty/
//     plan.md      ← append-only decisions log: every assumption the calibrator
//                    made on the user's behalf when it suppressed a question
//     lessons.md   ← append-only history of dismissed questions, used as the
//                    training signal for "downgrade similar future questions"
//
// Both files are markdown so the user can open them in any editor and audit /
// edit / delete entries directly. The store is an actor so multiple turns
// don't race on the file handle.

actor LessonsStore {

    static let shared = LessonsStore()

    private let directory: URL
    private let planURL: URL
    private let lessonsURL: URL

    /// In-memory cache of the most recent dismissed-question patterns. The
    /// calibrator reads this on every turn so we don't pay disk I/O per call.
    /// Loaded once on first access; appended to whenever `recordDismissal` fires.
    private var dismissalCache: [DismissedPattern] = []
    private var loaded: Bool = false

    /// One row in the lessons.md history. The calibrator does a simple
    /// substring/keyword overlap against `question` text to decide whether a
    /// new question should be downgraded.
    struct DismissedPattern: Equatable {
        let timestamp: Date
        let question: String
        let goal: String
        let assumption: String
    }

    init(base: URL = BiscuitsStorage.directory(named: "v2/Uncertainty")) {
        self.directory = base
        self.planURL = base.appendingPathComponent("plan.md")
        self.lessonsURL = base.appendingPathComponent("lessons.md")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    // MARK: - Public API

    /// Append a decision the calibrator made on the user's behalf to plan.md.
    /// Called when a question is suppressed (`unnecessary` verdict) so the user
    /// has an audit trail of every assumption that was substituted for asking.
    func recordDecision(goal: String, suppressedQuestion: String, assumption: String, conversationID: UUID?) {
        let block = renderPlanEntry(goal: goal, question: suppressedQuestion, assumption: assumption, conversationID: conversationID)
        appendToFile(planURL, block: block)
    }

    /// Append a dismissed question to lessons.md so future calls of the same
    /// shape get downgraded automatically. Called when the user clicks
    /// "Skip & assume" on a yellow card OR when a `unnecessary` verdict was
    /// auto-suppressed.
    func recordDismissal(question: String, goal: String, assumption: String) {
        let pattern = DismissedPattern(
            timestamp: Date(),
            question: question,
            goal: goal,
            assumption: assumption
        )
        // Append to in-memory cache first so the next calibrator call sees it
        // immediately, even before the disk write completes.
        if !loaded { loadFromDisk() }
        dismissalCache.append(pattern)
        if dismissalCache.count > 200 {
            dismissalCache.removeFirst(dismissalCache.count - 200)
        }
        let block = renderLessonEntry(pattern)
        appendToFile(lessonsURL, block: block)
    }

    /// Recent dismissed questions, newest first. The calibrator passes a
    /// truncated version of this list into its prompt so the LLM can match
    /// patterns. Defaults to the most recent 30 entries to keep prompt size
    /// bounded.
    func recentDismissals(limit: Int = 30) -> [DismissedPattern] {
        if !loaded { loadFromDisk() }
        return Array(dismissalCache.suffix(limit).reversed())
    }

    /// Returns true if a substring/keyword overlap suggests this question has
    /// been dismissed before. Cheap pre-LLM filter — the calibrator uses this
    /// to short-circuit the model call entirely on obvious repeats.
    func hasDismissedSimilar(_ question: String) -> Bool {
        if !loaded { loadFromDisk() }
        let normalized = normalize(question)
        let tokens = Set(normalized.split(separator: " ").map(String.init).filter { $0.count > 3 })
        guard !tokens.isEmpty else { return false }
        for entry in dismissalCache.suffix(60) {
            let entryTokens = Set(normalize(entry.question).split(separator: " ").map(String.init).filter { $0.count > 3 })
            guard !entryTokens.isEmpty else { continue }
            let overlap = tokens.intersection(entryTokens).count
            let smaller = min(tokens.count, entryTokens.count)
            // 60% token overlap on a >3-character vocab is a pretty firm signal
            // the user already shot down the same question shape.
            if smaller > 0 && Double(overlap) / Double(smaller) >= 0.6 {
                return true
            }
        }
        return false
    }

    /// Read the entire plan.md so the user can browse it from the UI.
    func loadPlan() -> String {
        (try? String(contentsOf: planURL, encoding: .utf8)) ?? ""
    }

    /// Read the entire lessons.md so the user can browse it from the UI.
    func loadLessons() -> String {
        (try? String(contentsOf: lessonsURL, encoding: .utf8)) ?? ""
    }

    /// Wipe both files. Exposed for the "reset calibrator history" settings
    /// button. Cache is also dropped so the next call reloads from a clean disk.
    func reset() {
        try? FileManager.default.removeItem(at: planURL)
        try? FileManager.default.removeItem(at: lessonsURL)
        dismissalCache.removeAll()
        loaded = false
    }

    // MARK: - Private

    private func loadFromDisk() {
        loaded = true
        guard let raw = try? String(contentsOf: lessonsURL, encoding: .utf8) else { return }
        // Lesson entries are delimited by "---" lines. Each block contains
        // "Q: ...", "Goal: ...", "Assumption: ...". We parse defensively —
        // anything malformed is dropped silently rather than crashing the load.
        let blocks = raw.components(separatedBy: "\n---\n")
        for block in blocks {
            guard let parsed = parseLessonBlock(block) else { continue }
            dismissalCache.append(parsed)
        }
        if dismissalCache.count > 200 {
            dismissalCache.removeFirst(dismissalCache.count - 200)
        }
    }

    private func parseLessonBlock(_ block: String) -> DismissedPattern? {
        var date: Date? = nil
        var question = ""
        var goal = ""
        var assumption = ""
        let formatter = ISO8601DateFormatter()
        for line in block.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Date: ") {
                date = formatter.date(from: String(trimmed.dropFirst("Date: ".count)))
            } else if trimmed.hasPrefix("Q: ") {
                question = String(trimmed.dropFirst("Q: ".count))
            } else if trimmed.hasPrefix("Goal: ") {
                goal = String(trimmed.dropFirst("Goal: ".count))
            } else if trimmed.hasPrefix("Assumption: ") {
                assumption = String(trimmed.dropFirst("Assumption: ".count))
            }
        }
        guard !question.isEmpty else { return nil }
        return DismissedPattern(
            timestamp: date ?? Date(),
            question: question,
            goal: goal,
            assumption: assumption
        )
    }

    private func renderPlanEntry(goal: String, question: String, assumption: String, conversationID: UUID?) -> String {
        let formatter = ISO8601DateFormatter()
        let convoTag = conversationID.map { " [\($0.uuidString.prefix(8))]" } ?? ""
        return """

        ---
        Date: \(formatter.string(from: Date()))\(convoTag)
        Goal: \(goal.singleLine())
        Suppressed Q: \(question.singleLine())
        Assumption: \(assumption.singleLine())
        """
    }

    private func renderLessonEntry(_ pattern: DismissedPattern) -> String {
        let formatter = ISO8601DateFormatter()
        return """

        ---
        Date: \(formatter.string(from: pattern.timestamp))
        Q: \(pattern.question.singleLine())
        Goal: \(pattern.goal.singleLine())
        Assumption: \(pattern.assumption.singleLine())
        """
    }

    private func appendToFile(_ url: URL, block: String) {
        let data = block.data(using: .utf8) ?? Data()
        let path = url.path
        // HIGH fix (deep-bug-hunt): use O_NOFOLLOW on all open calls to
        // prevent a symlink planted by the agent from redirecting writes
        // outside the workspace. Previously used FileHandle + path-based
        // setAttributes, both of which follow symlinks. Now mirrors the
        // O_NOFOLLOW discipline from AgentOSFilesystem.
        if FileManager.default.fileExists(atPath: path) {
            let fd = open(path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                BiscuitsLog.storage.error("LessonsStore: appendToFile open failed (errno \(errno)) for \(url.lastPathComponent)")
                return
            }
            defer { close(fd) }
            // Tighten perms on the open fd (not path-based, so no symlink follow).
            fchmod(fd, 0o600)
            data.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                _ = write(fd, base, buf.count)
            }
        } else {
            // Seed the file with a small header so a fresh user opening the
            // file in an editor knows what it is.
            let header = url.lastPathComponent == "plan.md"
                ? "# Calibrator Decisions Log\n\nEvery assumption the agent's `UncertaintyCalibrator` made on your behalf is recorded here. Edit or delete entries freely.\n"
                : "# Calibrator Lessons\n\nQuestions you've dismissed via Skip & Assume. The calibrator uses these as training signal to downgrade similar future questions.\n"
            let seedData = (header + block).data(using: .utf8) ?? Data()
            // Create with O_CREAT | O_EXCL | O_NOFOLLOW so a pre-planted
            // symlink at the target path causes EEXIST/ELOOP, not a write
            // through the link.
            let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                BiscuitsLog.storage.error("LessonsStore: seed create failed (errno \(errno)) for \(url.lastPathComponent)")
                return
            }
            defer { close(fd) }
            seedData.withUnsafeBytes { buf in
                guard let base = buf.baseAddress else { return }
                _ = write(fd, base, buf.count)
            }
        }
    }

    private func normalize(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "?", with: "")
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: ".", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension String {
    /// Strip newlines so a multi-line value still serializes onto one
    /// markdown line. plan.md / lessons.md are line-delimited.
    func singleLine() -> String {
        replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
