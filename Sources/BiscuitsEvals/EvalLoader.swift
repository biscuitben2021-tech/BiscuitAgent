import Foundation

// MARK: - Eval Case Loader

/// Loads `EvalCase` records from JSON files on disk. Each `.json` file under
/// the directory may contain either a single object or an array of objects;
/// both shapes are supported so cases can be grouped by category in one file.
///
/// This type lives in `BiscuitsEvals` (not the main app target) so it can be
/// used by future external graders, CI runners, or remote dashboards without
/// dragging in any Biscuits internals.
public enum EvalCaseLoader {

    public enum LoaderError: LocalizedError {
        case directoryUnreadable(URL)
        case fileUnreadable(URL, underlying: Error)
        case decodeFailed(URL, underlying: Error)

        public var errorDescription: String? {
            switch self {
            case .directoryUnreadable(let url):
                return "Could not list eval cases at \(url.path)"
            case .fileUnreadable(let url, let err):
                return "Could not read \(url.lastPathComponent): \(err.localizedDescription)"
            case .decodeFailed(let url, let err):
                return "Could not decode \(url.lastPathComponent): \(err.localizedDescription)"
            }
        }
    }

    /// Loads every `.json` file under `directory` (non-recursive). Returns the
    /// flattened list of cases sorted by `(category, name)`. Throws aggregated
    /// errors as a single `LoaderError` for the first bad file encountered.
    public static func loadCases(from directory: URL) throws -> [EvalCase] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            throw LoaderError.directoryUnreadable(directory)
        }

        var cases: [EvalCase] = []
        let decoder = JSONDecoder()
        for url in entries where url.pathExtension.lowercased() == "json" {
            let data: Data
            do { data = try Data(contentsOf: url) }
            catch { throw LoaderError.fileUnreadable(url, underlying: error) }

            // Try array first, then single object.
            if let many = try? decoder.decode([EvalCase].self, from: data) {
                cases.append(contentsOf: many)
            } else {
                do {
                    let one = try decoder.decode(EvalCase.self, from: data)
                    cases.append(one)
                } catch {
                    throw LoaderError.decodeFailed(url, underlying: error)
                }
            }
        }

        return cases.sorted { lhs, rhs in
            let lc = lhs.category ?? ""
            let rc = rhs.category ?? ""
            if lc != rc { return lc < rc }
            return lhs.name < rhs.name
        }
    }

    /// Convenience for in-memory loading from raw JSON data — used by the
    /// in-app `EvalsView` which loads cases from the bundle resource.
    public static func decodeCases(from data: Data) throws -> [EvalCase] {
        let decoder = JSONDecoder()
        if let many = try? decoder.decode([EvalCase].self, from: data) {
            return many
        }
        return [try decoder.decode(EvalCase.self, from: data)]
    }
}
