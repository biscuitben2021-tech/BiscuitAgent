import Foundation
import GRDB

/// Database app — open SQLite databases, run queries, import CSVs.
/// GUI: sidebar of open databases + table list, query editor, results pane.
/// Agent: db_open / db_query / db_exec / db_schema / db_import_csv.
///
/// Databases live on the host Mac side under
/// `~/Library/Application Support/Biscuits/v2/Databases/<name>.db` so GRDB can
/// open them in-process. Absolute paths are accepted as-is. CSV import paths
/// are resolved against the host first, then fall back to the Linux VM via
/// `LinuxBridge.downloadFile`.
@MainActor
final class VMDatabaseApp: VMApp, ObservableObject {
    let descriptor = VMAppRegistry.descriptor(for: "database") ?? VMAppDescriptor(
        id: "database", name: "Database", systemImage: "cylinder",
        colorHex: "#34D399", category: .development,
        isBuiltIn: true, isInstalled: true
    )
    let vmState: VMState
    let bridge: LinuxBridge

    /// Per-database handle. Holds the GRDB pool plus a friendly display name.
    final class DatabaseHandle: Identifiable, ObservableObject {
        let id: String          // canonical path on disk
        let name: String        // last path component minus extension
        let path: String        // canonical absolute path
        let pool: DatabasePool
        @Published var tables: [String] = []

        init(name: String, path: String, pool: DatabasePool) {
            self.id = path
            self.name = name
            self.path = path
            self.pool = pool
        }
    }

    /// Result of a `db_query` call — used by the GUI to render the table.
    struct QueryResult: Equatable {
        let columns: [String]
        let rows: [[String]]
        let truncated: Bool
    }

    @Published var openDatabases: [DatabaseHandle] = []
    @Published var activeDBPath: String?
    @Published var queryEditorText: String = "SELECT name FROM sqlite_master WHERE type='table';"
    @Published var lastQueryResult: QueryResult?
    @Published var lastError: String?
    @Published var lastStatus: String?

    var snapshotCapture: EditSnapshotCapture?

    /// Cap on rows returned to the agent / rendered in the GUI.
    private static let maxRowsReturned = 200
    /// Cap on dump size used for edit-history snapshots.
    private static let maxSnapshotChars = 200_000

    init(vmState: VMState, bridge: LinuxBridge) {
        self.vmState = vmState
        self.bridge = bridge
    }

    var activeDB: DatabaseHandle? {
        guard let path = activeDBPath else { return openDatabases.first }
        return openDatabases.first { $0.path == path } ?? openDatabases.first
    }

    func setActive(_ handle: DatabaseHandle) {
        activeDBPath = handle.path
    }

    func readableState() -> String {
        guard !openDatabases.isEmpty else { return "Database: no databases open." }
        var lines = ["Database: \(openDatabases.count) database(s) open"]
        for db in openDatabases {
            let active = db.path == activeDBPath ? " (active)" : ""
            lines.append("  - \(db.name)\(active) at \(db.path) — \(db.tables.count) table(s)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Path resolution

    private static var databasesDirectory: URL {
        BiscuitsStorage.directory(named: "v2/Databases")
    }

    /// Known sensitive database paths on macOS that must never be opened.
    private static let blockedDatabasePaths: [String] = [
        "Library/Application Support/com.apple.TCC/TCC.db",
        "Library/Messages/chat.db",
        "Library/Safari/History.db",
        "Library/Cookies/Cookies.binarycookies",
        "Library/Application Support/Google/Chrome/Default/History",
        "Library/Application Support/Google/Chrome/Default/Login Data",
        "Library/Application Support/Firefox",
        "Library/Keychains",
        "Library/Accounts",
        "Library/Mail",
        ".ssh",
        ".gnupg",
    ]

    /// Resolve a user-supplied database path. Absolute paths are validated
    /// against a blocklist of known sensitive databases; bare names land
    /// under the workspace `Downloads/` directory and get a `.db` extension
    /// if missing.
    private func resolveDatabasePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // SECURITY: Check for path traversal in the RAW input BEFORE any
        // standardization. `(NSString).standardizingPath` resolves ".."
        // components, so checking after standardization is a no-op that
        // provides a false sense of security. By checking the raw input we
        // catch attempts like "/tmp/foo/../../etc/passwd" before they're
        // resolved to "/etc/passwd".
        if trimmed.contains("..") {
            BiscuitsLog.vm.warning("db_open blocked: path traversal detected in '\(raw)'")
            return Self.databasesDirectory.appendingPathComponent("_blocked_.db").path
        }

        // BUG FIX (write-to-Downloads contract, WorkspaceHandle.swift:203-217):
        // bare-name db_open calls previously landed under
        // `~/Library/Application Support/Biscuits/v2/Databases/` — a path
        // completely outside the user's visible workspace. Every sibling
        // creation tool (`files_write`, `notes_create`, `code_create`,
        // `image_generate`) now routes bare filenames to
        // `<workspace>/Downloads/` per the WorkspaceHandle default-write-
        // path rule. Aligning db_open here means a user who runs
        // `db_open "notes"` finds `notes.db` in their workspace's
        // Downloads folder alongside every other agent-dropped file,
        // instead of having to know about an App Support path they
        // can't see without Finder's "Go to Folder" dialog.
        //
        // We resolve the agent-facing VM path `/root/Workspace/Downloads/<name>`
        // (the same path `VMFilesApp.downloadsVMPath` emits for sibling
        // tools) through `AgentOSPaths.hostURL` so the translation to the
        // host URL respects the current root and the legacy `/root/` ->
        // `/home/` rewrite. GRDB opens the returned host path directly.
        let resolved: String
        if trimmed.hasPrefix("/") {
            resolved = trimmed
        } else {
            var name = trimmed.isEmpty ? "scratch" : trimmed
            if (name as NSString).pathExtension.isEmpty { name += ".db" }
            // `VMFilesApp.downloadsVMPath` strips separators/`..`/leading
            // dots via its shared sanitizer, so a bare agent input can't
            // walk outside Downloads via this path. The returned string is
            // the agent-facing VM path; translate it to a host URL.
            let agentPath = VMFilesApp.downloadsVMPath(filename: name)
            if let hostURL = try? AgentOSPaths.hostURL(forAgentPath: agentPath) {
                resolved = hostURL.path
            } else {
                // Defensive fallback: if translation fails (malformed root),
                // fall back to the legacy managed directory so the agent's
                // request isn't silently dropped.
                resolved = Self.databasesDirectory.appendingPathComponent(name).path
            }
        }
        let standardized = (resolved as NSString).standardizingPath

        // SECURITY: Block access to known sensitive database files on the
        // host Mac. Even though db_open uses the `confirm` permission tier,
        // these databases contain highly sensitive data (messages, passwords,
        // privacy settings) that should never be opened by the agent.
        if standardized.hasPrefix("/") {
            let home = NSHomeDirectory()
            let relativePath = standardized.hasPrefix(home)
                ? String(standardized.dropFirst(home.count + 1))
                : standardized
            for blockedPath in Self.blockedDatabasePaths {
                if relativePath.hasPrefix(blockedPath) {
                    BiscuitsLog.vm.warning("db_open blocked: access to '\(blockedPath)' denied")
                    return Self.databasesDirectory.appendingPathComponent("_blocked_.db").path
                }
            }

            // Restrict absolute paths: must be under the workspace root,
            // the managed databases directory (legacy callers), or the
            // user's home directory. Paths like "/tmp/secrets.db" outside
            // these roots are blocked.
            let managedDir = Self.databasesDirectory.path
            let workspaceRoot = AgentOSPaths.root.standardizedFileURL.path
            if !standardized.hasPrefix(managedDir),
               !standardized.hasPrefix(workspaceRoot),
               !standardized.hasPrefix(home) {
                BiscuitsLog.vm.warning("db_open blocked: absolute path '\(standardized)' is outside home directory")
                return Self.databasesDirectory.appendingPathComponent("_blocked_.db").path
            }
        }

        return standardized
    }

    /// Resolve a CSV path. The path MUST resolve to somewhere under
    /// `AgentOSPaths.root` — the agent workspace. Absolute host paths, tilde
    /// expansion, and `..` traversal are refused because `db_import_csv`
    /// would otherwise pull arbitrary host files (e.g. `~/.ssh/id_rsa`) into
    /// a queryable table, bypassing the workspace containment model.
    private func resolveCSVURL(_ raw: String) async throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DBError.badArgs("CSV path is empty") }

        // Refuse tilde-home expansion up front — the resolver below cannot
        // represent "~/anything" as an agent-workspace path.
        if trimmed.hasPrefix("~") {
            throw DBError.badArgs("CSV path '\(raw)' is outside the agent workspace")
        }

        // Route every path through the workspace-contained resolver. This
        // rejects "..", symlink escapes, and absolute host paths that don't
        // live under AgentOSPaths.root.
        if let hostURL = try? AgentOSPaths.hostURL(forAgentPath: trimmed),
           FileManager.default.fileExists(atPath: hostURL.path) {
            // Re-verify containment after symlink resolution.
            let resolved = hostURL.resolvingSymlinksInPath().standardizedFileURL
            let rootPath = AgentOSPaths.root.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.path.hasPrefix(rootPath) else {
                throw DBError.badArgs("CSV path '\(raw)' escapes the workspace via symlink")
            }
            return resolved
        }

        // Last resort: download from the Linux VM — this path goes through
        // LinuxBridge, which stages the fetched bytes into the workspace.
        return try await bridge.downloadFile(from: trimmed)
    }

    // MARK: - Open / list databases

    @discardableResult
    func openDatabase(at rawPath: String) throws -> DatabaseHandle {
        let path = resolveDatabasePath(rawPath)
        if let existing = openDatabases.first(where: { $0.path == path }) {
            activeDBPath = path
            return existing
        }

        let dir = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let pool = try DatabasePool(path: path)
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let handle = DatabaseHandle(name: stem.isEmpty ? "database" : stem, path: path, pool: pool)
        openDatabases.append(handle)
        activeDBPath = path
        try refreshTables(for: handle)

        vmState.openWindow(appID: "database", title: handle.name)
        vmState.logActivity(.appOpened, appID: "database", title: "Opened database \(handle.name)")
        return handle
    }

    private func refreshTables(for handle: DatabaseHandle) throws {
        let names: [String] = try handle.pool.read { db in
            try Row.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            ).compactMap { $0["name"] as String? }
        }
        handle.tables = names
    }

    // MARK: - Query / exec

    private struct StatementInfo {
        let isMutating: Bool
        let isSchema: Bool
        let affectedTables: [String]
    }

    /// Heuristic SQL classification good enough to (a) decide whether to record
    /// a snapshot and (b) extract the table being touched. Multi-statement
    /// scripts return the union of all statements.
    private static func classify(_ sql: String) -> StatementInfo {
        var mutating = false
        var schema = false
        var tables: Set<String> = []

        let statements = sql
            .components(separatedBy: ";")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for stmt in statements {
            let upper = stmt.uppercased()
            // Strip a leading comment block / whitespace before keyword detection.
            let head = upper.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""

            switch head {
            case "INSERT":
                mutating = true
                if let t = match(stmt, pattern: "(?i)INSERT\\s+(?:OR\\s+\\w+\\s+)?INTO\\s+([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            case "UPDATE":
                mutating = true
                if let t = match(stmt, pattern: "(?i)UPDATE\\s+([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            case "DELETE":
                mutating = true
                if let t = match(stmt, pattern: "(?i)DELETE\\s+FROM\\s+([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            case "REPLACE":
                mutating = true
                if let t = match(stmt, pattern: "(?i)REPLACE\\s+(?:OR\\s+\\w+\\s+)?INTO\\s+([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            case "CREATE":
                mutating = true
                schema = true
                if let t = match(stmt, pattern: "(?i)CREATE\\s+(?:TEMP(?:ORARY)?\\s+)?(?:TABLE|VIEW|INDEX)\\s+(?:IF\\s+NOT\\s+EXISTS\\s+)?([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            case "DROP":
                mutating = true
                schema = true
                if let t = match(stmt, pattern: "(?i)DROP\\s+(?:TABLE|VIEW|INDEX)\\s+(?:IF\\s+EXISTS\\s+)?([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            case "ALTER":
                mutating = true
                schema = true
                if let t = match(stmt, pattern: "(?i)ALTER\\s+TABLE\\s+([\"'`]?)([\\w\\.]+)\\1") {
                    tables.insert(t)
                }
            default:
                break
            }
        }

        return StatementInfo(isMutating: mutating, isSchema: schema, affectedTables: Array(tables).sorted())
    }

    private static func match(_ input: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(input.startIndex..., in: input)
        guard let m = regex.firstMatch(in: input, range: range), m.numberOfRanges >= 3 else { return nil }
        guard let r = Range(m.range(at: 2), in: input) else { return nil }
        return String(input[r])
    }

    /// Allowed statement prefixes for the read-only `db_query` tool.
    /// Rejects ATTACH, DETACH, INSERT, UPDATE, DELETE, DROP, CREATE, ALTER
    /// and any other non-SELECT statement to prevent privilege escalation
    /// from the lower-permission `db_query` path.
    private static let allowedQueryPrefixes: Set<String> = [
        "SELECT", "PRAGMA", "EXPLAIN", "WITH"
    ]

    /// Validate that a SQL string is a read-only statement suitable for `db_query`.
    /// Strips leading whitespace and SQL comments before checking the first keyword.
    private static func validateReadOnlySQL(_ sql: String) throws {
        // Strip leading whitespace and block/line comments to find the real first keyword.
        var s = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip leading block comments (/* ... */) and line comments (-- ...)
        while true {
            if s.hasPrefix("/*") {
                guard let endRange = s.range(of: "*/") else { break }
                s = String(s[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if s.hasPrefix("--") {
                if let nlIdx = s.firstIndex(of: "\n") {
                    s = String(s[s.index(after: nlIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    // The entire string is a comment
                    s = ""
                    break
                }
            } else {
                break
            }
        }
        let firstWord = s.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).first
            .map { String($0).uppercased() } ?? ""
        guard allowedQueryPrefixes.contains(firstWord) else {
            throw DBError.badArgs(
                "db_query only allows SELECT, PRAGMA, EXPLAIN, and WITH statements. "
                + "Use db_exec for mutations. Got: \(firstWord.isEmpty ? "(empty)" : firstWord)"
            )
        }
        // Reject dangerous PRAGMA names anywhere in the SQL (e.g.
        // `PRAGMA writable_schema=1`). Pragmas run on the read pool's
        // connection today, so the attack is weak — but narrowing the
        // allowlist also blocks a future regression where db_query moved
        // to a reused connection. Only pure introspection pragmas are
        // useful to `db_query`; everything else goes through db_exec.
        let pragmaPattern = "(?i)\\bPRAGMA\\s+([A-Za-z_][A-Za-z0-9_]*)"
        if let regex = try? NSRegularExpression(pattern: pragmaPattern) {
            let nsSQL = s as NSString
            let matches = regex.matches(in: s, range: NSRange(location: 0, length: nsSQL.length))
            for match in matches where match.numberOfRanges >= 2 {
                let name = nsSQL.substring(with: match.range(at: 1)).lowercased()
                if Self.blockedPragmas.contains(name) {
                    throw DBError.badArgs(
                        "PRAGMA \(name) is not allowed in db_query."
                    )
                }
            }
        }

        // Additionally reject ATTACH/DETACH even in CTE bodies (WITH ... ATTACH is not
        // valid SQL, but defense in depth against creative injection).
        let upper = s.uppercased()
        for forbidden in ["ATTACH", "DETACH"] {
            // Check for the keyword at a word boundary
            if let range = upper.range(of: forbidden) {
                let afterIdx = range.upperBound
                let beforeIdx = range.lowerBound
                let charBefore = beforeIdx > upper.startIndex
                    ? upper[upper.index(before: beforeIdx)]
                    : Character(" ")
                let charAfter = afterIdx < upper.endIndex
                    ? upper[afterIdx]
                    : Character(" ")
                if (charBefore.isWhitespace || charBefore == ";") &&
                   (charAfter.isWhitespace || charAfter == " ") {
                    throw DBError.badArgs(
                        "db_query does not allow \(forbidden) statements. Use db_exec if needed."
                    )
                }
            }
        }
    }

    /// Run a SELECT and return rows + columns. Errors propagate.
    @discardableResult
    func runQuery(_ sql: String, on handle: DatabaseHandle) throws -> QueryResult {
        try Self.validateReadOnlySQL(sql)
        let rows = try handle.pool.read { db in
            try Row.fetchAll(db, sql: sql)
        }
        let limited = Array(rows.prefix(Self.maxRowsReturned))
        let columns: [String]
        if let first = limited.first ?? rows.first {
            columns = Array(first.columnNames)
        } else {
            columns = []
        }

        let stringRows: [[String]] = limited.map { row in
            columns.map { col -> String in
                let dbValue: DatabaseValue = row[col]
                return Self.formatValue(dbValue)
            }
        }
        return QueryResult(
            columns: columns,
            rows: stringRows,
            truncated: rows.count > Self.maxRowsReturned
        )
    }

    private static func formatValue(_ dbValue: DatabaseValue) -> String {
        switch dbValue.storage {
        case .null: return "NULL"
        case .int64(let i): return String(i)
        case .double(let d):
            if d.truncatingRemainder(dividingBy: 1) == 0, abs(d) < 1e15 {
                return String(Int64(d))
            }
            return String(d)
        case .string(let s): return s
        case .blob(let data): return "<blob \(data.count) bytes>"
        }
    }

    /// Render a QueryResult as a markdown pipe-table for the agent / chat.
    static func renderMarkdown(_ result: QueryResult) -> String {
        guard !result.columns.isEmpty else { return "(no rows)" }
        var widths = result.columns.map { $0.count }
        for row in result.rows {
            for (i, cell) in row.enumerated() where i < widths.count {
                widths[i] = max(widths[i], min(cell.count, 60))
            }
        }
        func pad(_ s: String, _ w: Int) -> String {
            let truncated = s.count > 60 ? String(s.prefix(57)) + "..." : s
            if truncated.count >= w { return truncated }
            return truncated + String(repeating: " ", count: w - truncated.count)
        }

        var lines: [String] = []
        let header = zip(result.columns, widths).map { pad($0.0, $0.1) }.joined(separator: " | ")
        lines.append("| \(header) |")
        let sep = widths.map { String(repeating: "-", count: $0) }.joined(separator: " | ")
        lines.append("| \(sep) |")
        for row in result.rows {
            let cells = zip(row, widths).map { pad($0.0, $0.1) }.joined(separator: " | ")
            lines.append("| \(cells) |")
        }
        if result.truncated {
            lines.append("(truncated to \(maxRowsReturned) rows)")
        } else {
            lines.append("(\(result.rows.count) row\(result.rows.count == 1 ? "" : "s"))")
        }
        return lines.joined(separator: "\n")
    }

    /// Blocked keywords for `db_exec`. ATTACH/DETACH could open arbitrary
    /// files on the host Mac via GRDB's in-process SQLite, bypassing the
    /// VM sandbox entirely.
    private static let blockedExecKeywords: Set<String> = ["ATTACH", "DETACH"]

    /// Dangerous `PRAGMA` targets that can escalate a db_exec call beyond
    /// the expected table-level mutation blast radius. `writable_schema=1`
    /// in particular lets `UPDATE sqlite_master` succeed, allowing schema
    /// rewriting or malicious trigger injection. `temp_store_directory`,
    /// `journal_mode`, and filesystem-touching pragmas are also blocked.
    private static let blockedPragmas: Set<String> = [
        "writable_schema",
        "temp_store_directory",
        "data_store_directory",
        "journal_mode",
        "locking_mode",
        "synchronous",
        "foreign_keys",
    ]

    /// Scan the entire SQL (not just the first statement) for ATTACH/DETACH
    /// at word boundaries. `db.execute(sql:)` in GRDB executes multiple
    /// semicolon-separated statements sequentially, so a first-word-only
    /// check can be bypassed via `CREATE TABLE t(x); ATTACH DATABASE ...`.
    /// This scan is deliberately overbroad: it rejects the forbidden
    /// keyword anywhere in the SQL, which is the safe default for a tool
    /// the agent shouldn't need ATTACH for in the first place.
    private static func rejectForbiddenKeywords(_ sql: String) throws {
        // CRITICAL: strip comments before keyword scanning. SQLite treats
        // /* ... */ and -- ... \n as whitespace, so an unsanitised scan
        // misses payloads like `CREATE TABLE z(x);/*c*/ATTACH DATABASE ...`
        // or `PRAGMA/**/writable_schema=1`. The two scans below run against
        // the comment-stripped form so /**/-style splits no longer slip past.
        let stripped = stripSQLComments(sql)
        let upper = stripped.uppercased()
        for forbidden in blockedExecKeywords {
            var searchStart = upper.startIndex
            while let range = upper.range(of: forbidden, range: searchStart..<upper.endIndex) {
                let before = range.lowerBound > upper.startIndex
                    ? upper[upper.index(before: range.lowerBound)]
                    : Character(" ")
                let after = range.upperBound < upper.endIndex
                    ? upper[range.upperBound]
                    : Character(" ")
                let boundaryBefore = before.isWhitespace || before == ";" || before == "("
                let boundaryAfter = after.isWhitespace || after == "("
                if boundaryBefore && boundaryAfter {
                    throw DBError.badArgs(
                        "\(forbidden) is not allowed. ATTACH/DETACH could access files outside this database."
                    )
                }
                searchStart = range.upperBound
            }
        }

        // Reject dangerous PRAGMA writes anywhere in the SQL. PRAGMAs are
        // per-connection session settings; `db_exec` runs on a write pool
        // connection where `PRAGMA writable_schema=1` would let a
        // subsequent `UPDATE sqlite_master SET sql=...` succeed.
        let pragmaPattern = "(?i)\\bPRAGMA\\s+([A-Za-z_][A-Za-z0-9_]*)"
        if let regex = try? NSRegularExpression(pattern: pragmaPattern) {
            let nsSQL = stripped as NSString
            let matches = regex.matches(in: stripped, range: NSRange(location: 0, length: nsSQL.length))
            for match in matches where match.numberOfRanges >= 2 {
                let name = nsSQL.substring(with: match.range(at: 1)).lowercased()
                if blockedPragmas.contains(name) {
                    throw DBError.badArgs(
                        "PRAGMA \(name) is not allowed. It can escalate the tool beyond expected mutations."
                    )
                }
            }
        }
    }

    /// Strip SQL comments (`/* ... */` block, `-- ... \n` line) for keyword
    /// scanning. SQLite parses these as whitespace, so any safety check that
    /// runs against the raw input is bypassable via `CREATE TABLE z(x);
    /// /*c*/ATTACH …`. This is a lexer-light pass — single/double-quoted
    /// strings are preserved so a literal `"-- not a comment"` stays intact.
    private static func stripSQLComments(_ sql: String) -> String {
        var out = ""
        out.reserveCapacity(sql.count)
        let chars = Array(sql)
        var i = 0
        var inSingle = false
        var inDouble = false
        while i < chars.count {
            let c = chars[i]
            if inSingle {
                out.append(c)
                if c == "'" { inSingle = false }
                i += 1; continue
            }
            if inDouble {
                out.append(c)
                if c == "\"" { inDouble = false }
                i += 1; continue
            }
            if c == "'" { inSingle = true; out.append(c); i += 1; continue }
            if c == "\"" { inDouble = true; out.append(c); i += 1; continue }
            // /* ... */ block comment
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") {
                    i += 1
                }
                i = min(i + 2, chars.count)
                out.append(" ")
                continue
            }
            // -- line comment
            if c == "-", i + 1 < chars.count, chars[i + 1] == "-" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
                out.append(" ")
                continue
            }
            out.append(c)
            i += 1
        }
        return out
    }

    /// Run a non-SELECT statement. Returns the affected-row count from the last statement.
    /// Rejects ATTACH/DETACH to prevent the agent from opening arbitrary files
    /// on the host Mac through SQLite's database attachment mechanism. The
    /// check scans the full SQL (word-boundary matches) so multi-statement
    /// payloads cannot bypass by hiding ATTACH behind an allowed prefix.
    @discardableResult
    func runExec(_ sql: String, on handle: DatabaseHandle) throws -> Int {
        try Self.rejectForbiddenKeywords(sql)
        return try handle.pool.write { db in
            try db.execute(sql: sql)
            return db.changesCount
        }
    }

    // MARK: - Schema dumps (used both by db_schema and by snapshot capture)

    /// Returns a human-readable schema dump for an entire database.
    func schemaDump(for handle: DatabaseHandle) throws -> String {
        let tables = try handle.pool.read { db -> [(String, String?)] in
            try Row.fetchAll(
                db,
                sql: "SELECT name, sql FROM sqlite_master WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name"
            ).map { row in
                let name: String? = row["name"]
                let createSQL: String? = row["sql"]
                return (name ?? "?", createSQL)
            }
        }
        if tables.isEmpty { return "(empty database — no tables yet)" }

        var lines: [String] = ["Database: \(handle.name) (\(handle.path))", ""]
        for (table, createSQL) in tables {
            lines.append("Table: \(table)")
            let columnRows: [[String: DatabaseValue]] = (try? handle.pool.read { db in
                try Row.fetchAll(db, sql: "PRAGMA table_info('\(table.replacingOccurrences(of: "'", with: "''"))')").map { row in
                    var dict: [String: DatabaseValue] = [:]
                    for col in row.columnNames { dict[col] = row[col] }
                    return dict
                }
            }) ?? []
            for col in columnRows {
                let name = (col["name"]?.storage).flatMap { Self.storageString($0) } ?? "?"
                let type = (col["type"]?.storage).flatMap { Self.storageString($0) } ?? ""
                let notNull = (col["notnull"]?.storage).flatMap { Self.storageInt($0) } == 1 ? " NOT NULL" : ""
                let pk = (col["pk"]?.storage).flatMap { Self.storageInt($0) } == 1 ? " PRIMARY KEY" : ""
                lines.append("  - \(name) \(type)\(notNull)\(pk)")
            }
            if let sql = createSQL {
                lines.append("  SQL: \(sql)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func storageString(_ s: DatabaseValue.Storage) -> String? {
        if case .string(let v) = s { return v }
        return nil
    }
    private static func storageInt(_ s: DatabaseValue.Storage) -> Int64? {
        if case .int64(let v) = s { return v }
        return nil
    }

    /// Dump a single table as JSON for snapshot capture. Capped at maxSnapshotChars
    /// so an enormous table doesn't blow up the edit-history database.
    /// Dump a single table as JSON for snapshot capture. Capped at maxSnapshotChars
    /// so an enormous table doesn't blow up the edit-history database.
    ///
    /// On failure, the returned string is prefixed with `[DUMP_FAILED]` so the
    /// snapshot revert system can detect that this is an error marker (not actual
    /// table content) and warn the user instead of attempting to "restore" an
    /// error message as data.
    private func tableDump(_ table: String, on handle: DatabaseHandle) -> String {
        do {
            let rows = try handle.pool.read { db -> [[String: String]] in
                let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
                let raw = try Row.fetchAll(db, sql: "SELECT * FROM \"\(escaped)\" LIMIT 1000")
                return raw.map { row in
                    var dict: [String: String] = [:]
                    for col in row.columnNames {
                        let dbValue: DatabaseValue = row[col]
                        dict[col] = Self.formatValue(dbValue)
                    }
                    return dict
                }
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = (try? encoder.encode(rows)) ?? Data()
            var text = String(data: data, encoding: .utf8) ?? "[]"
            if text.count > Self.maxSnapshotChars {
                text = String(text.prefix(Self.maxSnapshotChars)) + "\n... (truncated)"
            }
            return text
        } catch {
            // Prefix with a sentinel so the revert system can detect this is
            // a failed dump (not actual table data) and warn the user.
            return "[DUMP_FAILED] table dump failed for '\(table)': \(error.localizedDescription)"
        }
    }

    // MARK: - CSV import

    private struct CSVData {
        let header: [String]
        let rows: [[String]]
    }

    private static func parseCSV(_ text: String) -> CSVData {
        var rows: [[String]] = []
        var current: [String] = []
        var field = ""
        var inQuotes = false
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if inQuotes {
                if ch == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex && text[next] == "\"" {
                        field.append("\"")
                        i = text.index(after: next)
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(ch)
                }
            } else {
                if ch == "\"" {
                    inQuotes = true
                } else if ch == "," {
                    current.append(field)
                    field = ""
                } else if ch == "\n" || ch == "\r\n" || ch == "\r" {
                    current.append(field)
                    field = ""
                    if !(current.count == 1 && current[0].isEmpty) {
                        rows.append(current)
                    }
                    current = []
                    // Skip a paired \n if we just consumed \r
                    if ch == "\r" {
                        let next = text.index(after: i)
                        if next < text.endIndex && text[next] == "\n" {
                            i = text.index(after: next)
                            continue
                        }
                    }
                } else {
                    field.append(ch)
                }
            }
            i = text.index(after: i)
        }
        if !field.isEmpty || !current.isEmpty {
            current.append(field)
            rows.append(current)
        }

        guard let header = rows.first else {
            return CSVData(header: [], rows: [])
        }
        return CSVData(header: header, rows: Array(rows.dropFirst()))
    }

    /// Pick a SQLite affinity for a column based on a sample of values.
    private static func inferType(_ samples: [String]) -> String {
        var sawAny = false
        var allInt = true
        var allReal = true
        for raw in samples {
            let v = raw.trimmingCharacters(in: .whitespaces)
            if v.isEmpty { continue }
            sawAny = true
            if Int64(v) == nil { allInt = false }
            if Double(v) == nil { allReal = false }
            if !allInt && !allReal { break }
        }
        if !sawAny { return "TEXT" }
        if allInt { return "INTEGER" }
        if allReal { return "REAL" }
        return "TEXT"
    }

    private static func sanitizeIdentifier(_ name: String) -> String {
        let cleaned = name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "")
        return cleaned.isEmpty ? "col" : cleaned
    }

    func importCSV(at csvPath: String, table: String, on handle: DatabaseHandle) async throws -> (rowsInserted: Int, columns: [String]) {
        let url = try await resolveCSVURL(csvPath)
        let raw = try String(contentsOf: url, encoding: .utf8)
        let csv = Self.parseCSV(raw)

        guard !csv.header.isEmpty else { throw DBError.badArgs("CSV has no header row") }
        let columns = csv.header.map { Self.sanitizeIdentifier($0) }

        // Infer column types from up to the first 200 rows.
        let sample = Array(csv.rows.prefix(200))
        let types: [String] = (0..<columns.count).map { col in
            let colSamples = sample.compactMap { row in col < row.count ? row[col] : nil }
            return Self.inferType(colSamples)
        }

        let escapedTable = table.replacingOccurrences(of: "\"", with: "\"\"")
        let columnDefs = zip(columns, types).map { "\"\($0.0.replacingOccurrences(of: "\"", with: "\"\""))\" \($0.1)" }.joined(separator: ", ")
        let createSQL = "CREATE TABLE IF NOT EXISTS \"\(escapedTable)\" (\(columnDefs))"
        let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        let insertSQL = "INSERT INTO \"\(escapedTable)\" VALUES (\(placeholders))"

        // Encode values into Sendable DatabaseValue boxes ahead of time. The
        // GRDB closure must be @Sendable, and `[DatabaseValueConvertible?]`
        // doesn't conform — but `[DatabaseValue]` does, since DatabaseValue is
        // a value type with Sendable storage.
        let typedRows: [[DatabaseValue]] = csv.rows.map { row in
            (0..<columns.count).map { i -> DatabaseValue in
                let raw = i < row.count ? row[i] : ""
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { return DatabaseValue.null }
                switch types[i] {
                case "INTEGER":
                    if let n = Int64(trimmed) { return n.databaseValue }
                    return raw.databaseValue
                case "REAL":
                    if let d = Double(trimmed) { return d.databaseValue }
                    return raw.databaseValue
                default:
                    return raw.databaseValue
                }
            }
        }

        let inserted = try await handle.pool.write { db -> Int in
            try db.execute(sql: createSQL)
            var count = 0
            for values in typedRows {
                try db.execute(sql: insertSQL, arguments: StatementArguments(values))
                count += 1
            }
            return count
        }

        try refreshTables(for: handle)
        return (inserted, columns)
    }

    // MARK: - Snapshot helpers

    /// Build a "before" content blob for a mutating SQL operation. Schema
    /// statements snapshot the entire schema; data statements snapshot the
    /// affected tables.
    private func captureBefore(_ info: StatementInfo, on handle: DatabaseHandle) -> String {
        if info.isSchema {
            return (try? schemaDump(for: handle)) ?? ""
        }
        return info.affectedTables
            .map { "-- table: \($0)\n\(tableDump($0, on: handle))" }
            .joined(separator: "\n\n")
    }

    private func captureAfter(_ info: StatementInfo, on handle: DatabaseHandle) -> String {
        captureBefore(info, on: handle)
    }

    private func snapshotPath(for info: StatementInfo, handle: DatabaseHandle) -> String {
        if info.isSchema { return "\(handle.path)::schema" }
        if let first = info.affectedTables.first { return "\(handle.path)::\(first)" }
        return handle.path
    }

    // MARK: - VMAppToolProvider

    var providedToolNames: [String] {
        ["db_open", "db_query", "db_exec", "db_schema", "db_import_csv", "db_list"]
    }

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(
                name: "db_open",
                description: "Open or create a SQLite database. The path may be a bare name (resolved under the managed databases directory and given a .db extension if missing) or an absolute path.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Database name or absolute path, e.g. 'sales' or '/tmp/foo.db'"),
                ], required: ["path"]),
                format: format
            ),
            h.tool(
                name: "db_query",
                description: "Run a SELECT query against an open database and return the rows as a markdown table.",
                schema: h.schema(properties: [
                    "sql": h.stringProp("SELECT statement"),
                    "db": h.stringProp("Optional database path. Defaults to the most recently opened database."),
                ], required: ["sql"]),
                format: format
            ),
            h.tool(
                name: "db_exec",
                description: "Run an INSERT/UPDATE/DELETE/CREATE/DROP/ALTER statement and return the affected row count. Mutating operations are recorded in the edit history.",
                schema: h.schema(properties: [
                    "sql": h.stringProp("Mutating SQL statement"),
                    "db": h.stringProp("Optional database path. Defaults to the most recently opened database."),
                ], required: ["sql"]),
                format: format
            ),
            h.tool(
                name: "db_schema",
                description: "Return the schema (tables, columns, types) of an open database.",
                schema: h.schema(properties: [
                    "db": h.stringProp("Optional database path. Defaults to the active database."),
                ]),
                format: format
            ),
            h.tool(
                name: "db_import_csv",
                description: "Bulk-load a CSV file into a database table. Creates the table if it doesn't exist; column types are inferred from the first 200 rows. Path may be on the host or in the Linux VM.",
                schema: h.schema(properties: [
                    "path": h.stringProp("Path to a CSV file on the host or in the Linux VM"),
                    "table": h.stringProp("Destination table name"),
                    "db": h.stringProp("Optional database path. Defaults to the active database."),
                ], required: ["path", "table"]),
                format: format
            ),
            h.tool(
                name: "db_list",
                description: "List all currently open databases and their tables.",
                schema: h.schema(properties: [:]),
                format: format
            ),
        ]
    }

    func execute(_ call: ToolCall) async -> ToolResultPayload {
        let id = call.id
        do {
            switch call.name {
            case "db_open":
                guard let path = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                let handle = try openDatabase(at: path)
                vmState.updateAgentStatus(.working, task: "Opened database \(handle.name)", appID: "database", file: handle.path)
                lastStatus = "Opened \(handle.name) (\(handle.tables.count) tables)"
                return ok(id, "Opened database '\(handle.name)' at \(handle.path). Tables: \(handle.tables.isEmpty ? "(none yet)" : handle.tables.joined(separator: ", "))")

            case "db_query":
                guard let sql = call.arguments["sql"]?.stringValue else { return err(id, "Missing sql") }
                let handle = try requireHandle(call.arguments["db"]?.stringValue)
                vmState.updateAgentStatus(.reading, task: "Querying \(handle.name)", appID: "database", file: handle.path)
                let result = try runQuery(sql, on: handle)
                lastQueryResult = result
                lastError = nil
                queryEditorText = sql
                let rendered = Self.renderMarkdown(result)
                return ok(id, rendered)

            case "db_exec":
                guard let sql = call.arguments["sql"]?.stringValue else { return err(id, "Missing sql") }
                let handle = try requireHandle(call.arguments["db"]?.stringValue)
                vmState.updateAgentStatus(.writing, task: "Executing SQL on \(handle.name)", appID: "database", file: handle.path)

                let info = Self.classify(sql)
                let before = info.isMutating ? captureBefore(info, on: handle) : nil
                let changes = try runExec(sql, on: handle)
                if info.isSchema { try refreshTables(for: handle) }

                if info.isMutating {
                    let after = captureAfter(info, on: handle)
                    snapshotCapture?.record(
                        filePath: snapshotPath(for: info, handle: handle),
                        operation: info.isSchema ? "schema" : "exec",
                        toolName: "db_exec",
                        appID: "database",
                        contentBefore: before,
                        contentAfter: after,
                        metadata: [
                            "sql": String(sql.prefix(2000)),
                            "tables": info.affectedTables.joined(separator: ","),
                            "changes": String(changes)
                        ]
                    )
                }
                lastStatus = "Executed (\(changes) row(s) affected)"
                // Log the full SQL (up to 2000 chars) for mutating operations
                // so destructive queries have an audit trail beyond the 120-char
                // activity log. Non-mutating statements (e.g., VACUUM) use the
                // shorter prefix since they don't risk data loss.
                let auditDetail = info.isMutating
                    ? String(sql.prefix(2000))
                    : String(sql.prefix(120))
                vmState.logActivity(.toolCalled, appID: "database", title: "db_exec on \(handle.name)", detail: auditDetail)
                if info.isMutating {
                    BiscuitsLog.vm.info("db_exec MUTATING on \(handle.name) [\(info.affectedTables.joined(separator: ","))]: \(String(sql.prefix(2000)))")
                }
                return ok(id, "Executed. \(changes) row(s) affected.")

            case "db_schema":
                let handle = try requireHandle(call.arguments["db"]?.stringValue)
                let dump = try schemaDump(for: handle)
                return ok(id, dump)

            case "db_import_csv":
                guard let csvPath = call.arguments["path"]?.stringValue else { return err(id, "Missing path") }
                guard let table = call.arguments["table"]?.stringValue else { return err(id, "Missing table") }
                let handle = try requireHandle(call.arguments["db"]?.stringValue)

                // Snapshot schema + table before so the import can be reverted by
                // restoring the previous state of the destination table.
                let beforeInfo = StatementInfo(isMutating: true, isSchema: false, affectedTables: [table])
                let before = captureBefore(beforeInfo, on: handle)

                vmState.updateAgentStatus(.writing, task: "Importing CSV into \(table)", appID: "database", file: handle.path)
                let result = try await importCSV(at: csvPath, table: table, on: handle)

                let after = captureAfter(beforeInfo, on: handle)
                snapshotCapture?.record(
                    filePath: "\(handle.path)::\(table)",
                    operation: "import_csv",
                    toolName: "db_import_csv",
                    appID: "database",
                    contentBefore: before,
                    contentAfter: after,
                    metadata: [
                        "csv": csvPath,
                        "table": table,
                        "rows": String(result.rowsInserted),
                        "columns": result.columns.joined(separator: ",")
                    ]
                )
                lastStatus = "Imported \(result.rowsInserted) rows into \(table)"
                vmState.logActivity(.fileCreated, appID: "database", title: "Imported CSV into \(table)", detail: "\(result.rowsInserted) rows")
                return ok(id, "Imported \(result.rowsInserted) rows into '\(table)'. Columns: \(result.columns.joined(separator: ", "))")

            case "db_list":
                if openDatabases.isEmpty { return ok(id, "No databases open. Call db_open first.") }
                var lines: [String] = []
                for db in openDatabases {
                    let active = db.path == activeDBPath ? " *" : ""
                    let tables = db.tables.isEmpty ? "(no tables)" : db.tables.joined(separator: ", ")
                    lines.append("\(db.name)\(active) — \(db.path)\n  tables: \(tables)")
                }
                return ok(id, lines.joined(separator: "\n"))

            default:
                return err(id, "Unknown database tool: \(call.name)")
            }
        } catch let dbError as DBError {
            lastError = dbError.message
            return err(id, dbError.message)
        } catch {
            lastError = error.localizedDescription
            return err(id, error.localizedDescription)
        }
    }

    private func requireHandle(_ optionalPath: String?) throws -> DatabaseHandle {
        if let raw = optionalPath, !raw.isEmpty {
            let resolved = resolveDatabasePath(raw)
            if let handle = openDatabases.first(where: { $0.path == resolved }) {
                activeDBPath = resolved
                return handle
            }
            return try openDatabase(at: raw)
        }
        if let active = activeDB { return active }
        throw DBError.badArgs("No database open. Call db_open first.")
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "db_open": return "Open database: \(call.arguments["path"]?.stringValue ?? "")"
        case "db_query": return "Run SQL query"
        case "db_exec": return "Run SQL: \(String((call.arguments["sql"]?.stringValue ?? "").prefix(80)))"
        case "db_schema": return "Show database schema"
        case "db_import_csv": return "Import CSV into \(call.arguments["table"]?.stringValue ?? "table")"
        case "db_list": return "List open databases"
        default: return call.name
        }
    }

    func isReadOnly(_ toolName: String) -> Bool {
        ["db_query", "db_schema", "db_list", "db_open"].contains(toolName)
    }

    // MARK: - Helpers

    enum DBError: Error {
        case badArgs(String)
        var message: String {
            switch self { case .badArgs(let m): return m }
        }
    }

    private func ok(_ id: String, _ c: String) -> ToolResultPayload {
        ToolResultPayload(toolCallID: id, content: c)
    }
    private func err(_ id: String, _ m: String) -> ToolResultPayload {
        lastError = m
        return ToolResultPayload(toolCallID: id, content: "Error: \(m)", isError: true)
    }
}
