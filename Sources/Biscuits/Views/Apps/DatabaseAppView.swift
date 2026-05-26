import SwiftUI
import UniformTypeIdentifiers

/// SwiftUI front-end for VMDatabaseApp. Sidebar lists every open database +
/// its tables; right pane has a query editor on top and the result table
/// below. The Schema tab swaps the result for a full pretty-printed schema
/// dump.
struct DatabaseAppView: View {
    @EnvironmentObject var app: VMDatabaseApp
    @State private var showOpenSheet = false
    @State private var newDBName: String = ""
    @State private var rightPane: RightPane = .query
    // BUG FIX: Cache the schema dump so we don't fire a SQLite round-trip on
    // every view re-render. Previously `schemaPane` called `app.schemaDump`
    // inline in the body, which ran a full `sqlite_master` query plus
    // per-table index/FK scans every time SwiftUI recomputed the view (on
    // every active-tab switch, query run, list row change, etc.). On a
    // moderately-sized schema that visibly stuttered the UI. We now pull the
    // dump only when the user switches to the schema tab or swaps databases.
    @State private var cachedSchemaDump: String = ""
    @State private var cachedSchemaKey: String = ""

    enum RightPane: String, CaseIterable, Identifiable {
        case query, schema
        var id: String { rawValue }
        var label: String { rawValue.capitalized }
    }

    var body: some View {
        HSplitView {
            sidebar
                .frame(minWidth: 200, idealWidth: 240, maxWidth: 320)
            content
                .frame(minWidth: 360)
        }
        .sheet(isPresented: $showOpenSheet) { openSheet }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "cylinder.split.1x2.fill")
                    .foregroundColor(Color(hex: "#C084FC"))
                Text("Databases")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(action: { showOpenSheet = true }) {
                    Image(systemName: "plus.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open or create a database")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color(.controlBackgroundColor))

            Divider()

            if app.openDatabases.isEmpty {
                sidebarEmpty
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(app.openDatabases) { db in
                            databaseRow(db)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }

            Spacer(minLength: 0)
        }
        .background(Color(.windowBackgroundColor))
    }

    private var sidebarEmpty: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "cylinder.split.1x2")
                .font(.system(size: 28))
                .foregroundColor(.secondary.opacity(0.4))
            Text("No databases open")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Open Database") { showOpenSheet = true }
                .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func databaseRow(_ db: VMDatabaseApp.DatabaseHandle) -> some View {
        let isActive = app.activeDBPath == db.path
        return VStack(alignment: .leading, spacing: 2) {
            Button(action: { app.setActive(db) }) {
                HStack(spacing: 6) {
                    Image(systemName: isActive ? "cylinder.fill" : "cylinder")
                        .foregroundColor(isActive ? Color(hex: "#C084FC") : .secondary)
                        .font(.system(size: 11))
                    Text(db.name)
                        .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Spacer()
                    Text("\(db.tables.count)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isActive ? Color.accentColor.opacity(0.12) : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isActive {
                ForEach(db.tables, id: \.self) { table in
                    Button(action: { selectTable(table, in: db) }) {
                        HStack(spacing: 4) {
                            Image(systemName: "tablecells")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                            Text(table)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.primary.opacity(0.85))
                                .lineLimit(1)
                        }
                        .padding(.leading, 28)
                        .padding(.trailing, 10)
                        .padding(.vertical, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func selectTable(_ table: String, in db: VMDatabaseApp.DatabaseHandle) {
        app.setActive(db)
        let escaped = table.replacingOccurrences(of: "\"", with: "\"\"")
        app.queryEditorText = "SELECT * FROM \"\(escaped)\" LIMIT 100;"
        runQuery()
    }

    // MARK: - Right pane (query / schema)

    private var content: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch rightPane {
            case .query:
                queryEditorPane
                Divider()
                resultPane
                    .frame(minHeight: 180)
            case .schema:
                schemaPane
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let active = app.activeDB {
                Image(systemName: "cylinder.fill")
                    .foregroundColor(Color(hex: "#C084FC"))
                Text(active.name)
                    .font(.system(size: 12, weight: .semibold))
                Text(active.path)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else {
                Image(systemName: "cylinder.split.1x2")
                    .foregroundColor(.secondary)
                Text("No database selected")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }
            Spacer()
            Picker("", selection: $rightPane) {
                ForEach(RightPane.allCases) { p in
                    Text(p.label).tag(p)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 160)
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.controlBackgroundColor))
    }

    // MARK: - Query editor

    private var queryEditorPane: some View {
        VStack(spacing: 0) {
            HStack {
                Text("SQL")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                Spacer()
                Button(action: runQuery) {
                    Label("Run", systemImage: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(app.activeDB == nil)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.controlBackgroundColor).opacity(0.5))

            // Reuse TextPreviewPane styling: monospaced font on a text background.
            // Editing requires TextEditor (not Text), so the gutter is omitted —
            // it would drift out of sync with TextEditor's wrapped lines.
            TextEditor(text: $app.queryEditorText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(Color(.textBackgroundColor))
                .frame(minHeight: 100, idealHeight: 140)
        }
    }

    // MARK: - Result pane

    private var resultPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "tablecells")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                if let result = app.lastQueryResult {
                    Text("\(result.rows.count) row\(result.rows.count == 1 ? "" : "s")")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    if result.truncated {
                        Text("(truncated)")
                            .font(.system(size: 10))
                            .foregroundColor(.orange)
                    }
                } else if let status = app.lastStatus {
                    Text(status)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                } else {
                    Text("No results yet")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if let err = app.lastError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.controlBackgroundColor).opacity(0.5))

            Divider()

            if let result = app.lastQueryResult, !result.columns.isEmpty {
                resultTable(result)
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "rectangle.dashed")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary.opacity(0.4))
                    Text("Run a query to see results")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func resultTable(_ result: VMDatabaseApp.QueryResult) -> some View {
        // BUG FIX: the row container was a plain `VStack` which eagerly
        // builds every row's view on mount. SQLite `db_query` is capped
        // server-side, but even a few hundred rows of an eager VStack
        // stalls SwiftUI's layout pass and effectively freezes the result
        // pane. Switch to `LazyVStack` so only the visible rows are
        // measured/laid out. Per-cell text is also capped so a single
        // multi-megabyte BLOB / TEXT column can't blow up TextKit
        // (the project guardrails UI anti-pattern #5).
        let cellCap = 4_096
        return ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                // Header row
                HStack(spacing: 0) {
                    ForEach(Array(result.columns.enumerated()), id: \.offset) { _, col in
                        Text(col)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(minWidth: 80, alignment: .leading)
                            .background(Color.secondary.opacity(0.08))
                    }
                }
                Divider()
                ForEach(Array(result.rows.enumerated()), id: \.offset) { rowIdx, row in
                    HStack(spacing: 0) {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            let rendered = cell.count <= cellCap
                                ? cell
                                : String(cell.prefix(cellCap)) + "…"
                            Text(rendered)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .frame(minWidth: 80, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                    .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.04))
                }
            }
        }
        .background(Color(.textBackgroundColor))
    }

    // MARK: - Schema pane

    private var schemaPane: some View {
        ScrollView {
            if let active = app.activeDB {
                // BUG FIX (the project guardrails UI anti-pattern #5): a schema dump for a
                // database with many tables / indexes / foreign keys can
                // easily reach tens of KB. An unbounded `Text(...)` inside a
                // ScrollView still forces TextKit to measure the whole
                // string. Cap at 128 KB; the user can use `db_schema` for the
                // full content via the tool router.
                let schemaCap = 131_072
                let renderedSchema: String = cachedSchemaDump.count <= schemaCap
                    ? cachedSchemaDump
                    : String(cachedSchemaDump.prefix(schemaCap)) + "\n\n-- [Schema truncated — \(cachedSchemaDump.count) chars total. Use db_schema for the full dump.] --"
                Text(renderedSchema)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .textSelection(.enabled)
                    .onAppear { refreshSchemaDumpIfNeeded(for: active) }
                    .onChange(of: active.path) { _ in refreshSchemaDumpIfNeeded(for: active) }
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Text("Open a database to view its schema")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            }
        }
        .background(Color(.textBackgroundColor))
    }

    /// Regenerate the cached schema dump when the active database changes or
    /// when the schema tab is first shown. Keyed on the database path so
    /// swapping between two open databases reruns the query exactly once.
    private func refreshSchemaDumpIfNeeded(for handle: VMDatabaseApp.DatabaseHandle) {
        guard cachedSchemaKey != handle.path else { return }
        cachedSchemaKey = handle.path
        cachedSchemaDump = (try? app.schemaDump(for: handle)) ?? "(failed to read schema)"
    }

    // MARK: - Open sheet

    private var openSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open or Create Database")
                .font(.headline)
            Text("Enter a database name (e.g. `sales`) or an absolute path. New databases are stored under the managed databases directory.")
                .font(.caption)
                .foregroundColor(.secondary)
            TextField("Database name or path", text: $newDBName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(openFromSheet)
            HStack {
                Spacer()
                Button("Cancel") {
                    showOpenSheet = false
                    newDBName = ""
                }
                Button("Open") { openFromSheet() }
                    .buttonStyle(.borderedProminent)
                    .disabled(newDBName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func openFromSheet() {
        let raw = newDBName.trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return }
        do {
            _ = try app.openDatabase(at: raw)
            showOpenSheet = false
            newDBName = ""
        } catch {
            app.lastError = error.localizedDescription
        }
    }

    // MARK: - Actions

    private func runQuery() {
        let sql = app.queryEditorText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sql.isEmpty else { return }
        guard app.activeDB != nil else {
            app.lastError = "No database open"
            return
        }
        // Detect SELECT vs mutating purely from the leading keyword.
        let head = sql.uppercased().split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
        let isSelect = (head == "SELECT" || head == "WITH" || head == "PRAGMA" || head == "EXPLAIN")
        let toolName = isSelect ? "db_query" : "db_exec"
        let call = ToolCall(name: toolName, arguments: ["sql": .string(sql)])
        Task {
            _ = await app.execute(call)
        }
    }
}
