import Foundation
import BiscuitsEvals

// MARK: - Eval Case Source
//
// Resolves the directory the suite should load from. The runner looks in this
// order:
//   1. An explicit path passed via `--cases <path>` on the CLI.
//   2. `<repo root>/Evals/Cases/` — version-controlled, the canonical location.
//   3. The bundled `Evals/BundledCases/` resource shipped inside the .app, so
//      the in-app `EvalsView` works in a release build where the source repo
//      isn't on disk.
//
// Resolution returns the first directory that exists; both raw URLs and the
// list of cases are exposed so the in-app view can show *where* the cases came
// from.

enum EvalCaseSource {

    static func defaultCasesDirectory() -> URL? {
        // 1. Repo-relative `Evals/Cases/` (when running via `swift run`).
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let candidates: [URL] = [
            cwd.appendingPathComponent("Evals/Cases", isDirectory: true),
            cwd.appendingPathComponent("../Evals/Cases", isDirectory: true),
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            return url
        }

        // 2. Bundled fallback inside the .app. SPM places resources in
        //    Bundle.module (Biscuits_Biscuits.bundle), not Bundle.main.
        if let bundled = Bundle.module.url(forResource: "BundledCases", withExtension: nil) {
            return bundled
        }
        // 3. Last-resort fallback to Bundle.main (in case of Xcode builds).
        if let bundled = Bundle.main.url(forResource: "BundledCases", withExtension: nil) {
            return bundled
        }
        return nil
    }

    /// Load all cases from the resolved default directory. Returns an empty
    /// array (and logs a warning) if no source can be found — callers should
    /// surface this to the user instead of pretending the suite passed.
    static func loadDefaultCases() -> [EvalCase] {
        guard let dir = defaultCasesDirectory() else {
            BiscuitsLog.assistant.warning("EvalCaseSource: no eval cases directory found.")
            return []
        }
        do {
            return try EvalCaseLoader.loadCases(from: dir)
        } catch {
            BiscuitsLog.assistant.error("EvalCaseSource: failed to load cases — \(error.localizedDescription)")
            return []
        }
    }

    /// Resolve the directory used to write `Evals/Results/YYYY-MM-DD.json` files.
    /// Always inside the user's writable storage so release builds work too.
    static func resultsDirectory() -> URL {
        let dir = BiscuitsStorage.directory(named: "v2/EvalResults")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Persist a suite report next to its peers, named with today's date and
    /// the model name (so multiple runs per day per model are kept distinct).
    static func saveReport(_ report: EvalSuiteReport) -> URL? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let safeModel = report.modelName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let filename = "\(formatter.string(from: report.startedAt))_\(safeModel).json"
        let url = resultsDirectory().appendingPathComponent(filename)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(report)
            try data.write(to: url, options: [.atomic])
            return url
        } catch {
            BiscuitsLog.assistant.error("EvalCaseSource: failed to write report — \(error.localizedDescription)")
            return nil
        }
    }

    /// Load the most recent suite report (any model) for baseline diffing.
    static func latestReport(excluding url: URL? = nil) -> EvalSuiteReport? {
        let dir = resultsDirectory()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let candidates = entries
            .filter { $0.pathExtension.lowercased() == "json" && $0 != url }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            }
        for candidate in candidates {
            if let data = try? Data(contentsOf: candidate),
               let report = try? makeDecoder().decode(EvalSuiteReport.self, from: data) {
                return report
            }
        }
        return nil
    }

    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
