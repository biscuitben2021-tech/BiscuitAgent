// ProjectStore.swift — Per-project on-disk persistence + current-selection state.
// Location: Sources/Biscuits/Projects/
//
// Layout on disk:
//   <workspace>/.biscuits/projects/
//     index.json                               -- list of project IDs + ordering
//     current.json                             -- pointer to the active project ID
//     <projectID>/
//       project.json                           -- the Project record
//       routines/<routineID>.json              -- written/read by RoutineStore
//       schedules/<scheduleID>.json            -- written/read by RoutineScheduler
//       runs/<runID>.json                      -- written/read by RoutineTaskQueue
//
// Threading: `@MainActor` ObservableObject so SwiftUI views can bind
// directly. Disk reads/writes happen synchronously on this actor — the
// payloads are tiny (project metadata, no transcripts) so the cost is
// well under one frame even on cold start.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - ProjectStore

@MainActor
final class ProjectStore: ObservableObject {
    private static let visibleProjectContextFilenames = ["biscuit.md", "handoff.md"]

    /// All projects, ordered as the user has them in the sidebar.
    @Published private(set) var projects: [Project] = []
    /// Currently active project. Set on first launch from `current.json` or
    /// the seeded default. Switching projects updates this and persists the
    /// selection — the next launch boots into the same project.
    @Published private(set) var currentProjectID: UUID?

    /// Workspace this store lives inside. Re-bound when the user adopts a
    /// different workspace via `AppCoordinator.adoptWorkspace`.
    private(set) var workspace: WorkspaceHandle?

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        self.encoder = BiscuitsStorage.makeEncoder(prettyPrinted: true)
        self.decoder = BiscuitsStorage.makeDecoder()
    }

    /// Wire the store to a workspace. Idempotent on the same handle. Loads
    /// projects from disk; if none exist, seeds the default project so the
    /// app is never in a "zero projects" state.
    func bind(to workspace: WorkspaceHandle) {
        if let existing = self.workspace, existing.rootURL == workspace.rootURL {
            return
        }
        self.workspace = workspace
        do {
            try ensureLayout()
            loadFromDisk()
            if projects.isEmpty {
                let seed = Project.makeDefault()
                try persist(project: seed)
                projects = [seed]
                writeIndex()
            }
            // Restore current-project pointer (or fall back to first).
            if let restored = readCurrent(), projects.contains(where: { $0.id == restored }) {
                currentProjectID = restored
            } else {
                currentProjectID = projects.first?.id
                writeCurrent()
            }
            normalizeMissingVisibleProjectFolders()
        } catch {
            BiscuitsLog.storage.error("ProjectStore.bind failed: \(error.localizedDescription)")
        }
    }

    /// Active project record, looked up by ID. Nil only if the store is
    /// unbound or the current ID is somehow stale.
    var currentProject: Project? {
        guard let id = currentProjectID else { return nil }
        return projects.first(where: { $0.id == id })
    }

    // MARK: - CRUD

    @discardableResult
    func create(name: String, folderPath: String = "", summary: String = "") -> Project? {
        guard workspace != nil else {
            BiscuitsLog.storage.error("ProjectStore.create called before workspace bind")
            return nil
        }
        var usedFolderPaths = Set(
            projects
                .map { $0.folderPath.trimmedBiscuitsValue }
                .filter { !$0.isEmpty }
        )
        let resolvedFolderPath = folderPath.trimmedBiscuitsValue.isEmpty
            ? uniqueProjectFolderPath(forName: name, usedFolderPaths: &usedFolderPaths)
            : folderPath.trimmedBiscuitsValue
        let project = Project(name: name, folderPath: resolvedFolderPath, summary: summary)
        do {
            try ensureVisibleFolderExists(for: project)
            try persist(project: project)
            projects.append(project)
            writeIndex()
            BiscuitsLog.storage.info("ProjectStore: created '\(project.name, privacy: .public)'")
            return project
        } catch {
            BiscuitsLog.storage.error("ProjectStore.create failed: \(error.localizedDescription)")
            return nil
        }
    }

    @discardableResult
    func update(_ project: Project) -> Bool {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return false }
        var updated = project
        updated.updatedAt = Date()
        do {
            try persist(project: updated)
            projects[index] = updated
            return true
        } catch {
            BiscuitsLog.storage.error("ProjectStore.update failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func delete(id: UUID) -> Bool {
        guard let workspace,
              let project = projects.first(where: { $0.id == id }) else { return false }
        // BUG FIX (bug-hunter): refuse to delete the seeded Default
        // project. The Default project's `folderPath` is empty so its
        // `visibleDirectory` is the workspace root — even though
        // `removeVisibleProjectContextFiles` only removes `biscuit.md` and
        // `handoff.md`, deleting the Default project leaves the app in
        // an unrecoverable "no Default" state until the user reloads
        // the workspace. The Default project is referenced by routines
        // and schedules that landed without an explicit project (per
        // `Project.makeDefault`); deleting it would orphan all of them.
        if project.isDefaultProject {
            BiscuitsLog.storage.warning(
                "ProjectStore.delete: refused to delete seeded Default project \(id.uuidString, privacy: .public)"
            )
            return false
        }
        let dir = projectDirectory(for: id, in: workspace)
        do {
            try removeVisibleProjectContextFiles(for: project, in: workspace)
            try FileManager.default.removeItem(at: dir)
            // BUG FIX (2026-05-18 audit, HIGH-G): remove the user-visible
            // `Projects/<slug>/` folder iff it's empty after stripping the
            // project context files. If the user dropped other content into the
            // folder, leave it alone (and surface a notice) so we never
            // delete files the user authored. The Default project is
            // refused above; we get here only for non-Default projects
            // whose `folderPath` is non-empty.
            removeEmptyVisibleFolder(for: project, in: workspace)
            projects.removeAll(where: { $0.id == id })
            writeIndex()
            // Reassign current if we just deleted it. Pick the first remaining
            // project so the app is never left with currentProjectID == nil
            // when at least one project still exists.
            if currentProjectID == id {
                currentProjectID = projects.first?.id
                writeCurrent()
            }
            BiscuitsLog.storage.info("ProjectStore: deleted project \(id.uuidString, privacy: .public) and visible project context files")
            return true
        } catch {
            BiscuitsLog.storage.error("ProjectStore.delete failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Remove the user-visible `Projects/<slug>/` folder ONLY when it's
    /// empty (after `removeVisibleProjectContextFiles` has stripped `biscuit.md`
    /// and `handoff.md`). Non-empty folders contain user content and are
    /// left intact with a log notice so the user can clean up manually
    /// from Finder.
    private func removeEmptyVisibleFolder(for project: Project, in workspace: WorkspaceHandle) {
        // Default project's visibleDirectory is the workspace root — never
        // delete it. The earlier `isDefaultProject` guard prevents us from
        // reaching this point for the default project, but guard
        // defensively anyway.
        if project.isDefaultProject { return }
        guard let dir = visibleDirectory(for: project, in: workspace) else { return }
        // Don't try to delete the workspace root itself if a sibling
        // project somehow points its visibleDirectory there.
        if dir.standardizedFileURL.pathComponents == workspace.rootURL.standardizedFileURL.pathComponents {
            return
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        let contents = (try? fm.contentsOfDirectory(at: dir,
                                                    includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles])) ?? []
        guard contents.isEmpty else {
            BiscuitsLog.storage.info(
                "ProjectStore.delete: visible folder \(dir.path, privacy: .public) still has \(contents.count, privacy: .public) item(s) — leaving in place for manual review"
            )
            return
        }
        do {
            try fm.removeItem(at: dir)
        } catch {
            BiscuitsLog.storage.warning(
                "ProjectStore.delete: failed to remove empty visible folder \(dir.path, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Switch the active project. Persists the choice so the next launch
    /// resumes here.
    func selectProject(id: UUID) {
        guard projects.contains(where: { $0.id == id }) else { return }
        currentProjectID = id
        writeCurrent()
    }

    // MARK: - Disk layout

    /// `<workspace>/.biscuits/projects/`. Built on demand.
    func rootDirectory(in workspace: WorkspaceHandle) -> URL {
        workspace.metadataURL.appendingPathComponent("projects", isDirectory: true)
    }

    /// `<workspace>/.biscuits/projects/<projectID>/`. Helper used by every
    /// per-project store (routines, schedules, runs).
    func projectDirectory(for id: UUID, in workspace: WorkspaceHandle) -> URL {
        rootDirectory(in: workspace).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// User-visible folder for project-authored files and mirrored context
    /// docs. The seeded Default project intentionally maps to the workspace
    /// root; every other project gets a unique `Projects/<slug>` folder when
    /// no explicit folder path was provided.
    func visibleDirectory(for id: UUID, in workspace: WorkspaceHandle) -> URL? {
        guard let project = projects.first(where: { $0.id == id }) else { return nil }
        return visibleDirectory(for: project, in: workspace)
    }

    private func visibleDirectory(for project: Project, in workspace: WorkspaceHandle) -> URL? {
        let folderPath = project.folderPath.trimmedBiscuitsValue
        guard !folderPath.isEmpty else { return workspace.rootURL }
        // BUG FIX (bug-hunter): same containment hardening as
        // `ensureVisibleFolderExists` — a project whose `folderPath`
        // somehow points at `<workspace>/Credentials/` should NOT have a
        // resolvable visible directory, so `loadHandoff`/`saveBrain`/
        // delete cleanup can't reach the credentials vault even if a
        // legacy project.json predates this guard.
        return try? workspace.resolveSubpath(folderPath, containment: .workspaceExcludingCreds)
    }

    /// Ensure the top-level layout exists. Creates the projects/ folder
    /// inside `.biscuits/` on first call.
    private func ensureLayout() throws {
        guard let workspace else { return }
        let root = rootDirectory(in: workspace)
        if !FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
    }

    private func indexURL() -> URL? {
        guard let workspace else { return nil }
        return rootDirectory(in: workspace).appendingPathComponent("index.json", isDirectory: false)
    }

    private func currentURL() -> URL? {
        guard let workspace else { return nil }
        return rootDirectory(in: workspace).appendingPathComponent("current.json", isDirectory: false)
    }

    // MARK: - Persistence

    /// Atomic write with 0600 perms — same TOCTOU guard pattern as the rest
    /// of the codebase (see `SavedTaskStore`, `TaskScheduler`). Project
    /// metadata is benign by itself but folderPath could be a private
    /// subfolder name, and routine prompts (handled in RoutineStore) often
    /// contain sensitive context.
    private func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encoder.encode(value)
        let dir = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let oldMask = umask(0o077)
        defer { umask(oldMask) }
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func persist(project: Project) throws {
        guard let workspace else { return }
        let url = projectDirectory(for: project.id, in: workspace)
            .appendingPathComponent("project.json", isDirectory: false)
        try writeJSON(project, to: url)
    }

    private func writeIndex() {
        guard let url = indexURL() else { return }
        let payload = ProjectIndex(projectIDs: projects.map(\.id))
        do { try writeJSON(payload, to: url) }
        catch { BiscuitsLog.storage.error("ProjectStore.writeIndex failed: \(error.localizedDescription)") }
    }

    private func writeCurrent() {
        guard let url = currentURL(), let id = currentProjectID else { return }
        let payload = CurrentPointer(currentProjectID: id)
        do { try writeJSON(payload, to: url) }
        catch { BiscuitsLog.storage.error("ProjectStore.writeCurrent failed: \(error.localizedDescription)") }
    }

    private func readCurrent() -> UUID? {
        guard let url = currentURL(), FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? decoder.decode(CurrentPointer.self, from: data))?.currentProjectID
    }

    private func loadFromDisk() {
        guard let workspace else { return }
        let root = rootDirectory(in: workspace)
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root,
                                                         includingPropertiesForKeys: [.isDirectoryKey],
                                                         options: [.skipsHiddenFiles]) else {
            projects = []
            return
        }
        var loaded: [Project] = []
        for child in children {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: child.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let projectFile = child.appendingPathComponent("project.json")
            guard fm.fileExists(atPath: projectFile.path) else { continue }
            // BUG FIX (2026-05-18 audit, MEDIUM-D): the prior `try?`-swallow
            // pattern made corrupt project.json files vanish silently — the
            // user reopens the app, sees their project missing, and has no
            // clue why. Mirrors the project guardrails anti-pattern #10 (`try?` on
            // JSONDecoder().decode for paths that gate the app's UI) and
            // the parallel fix in `RoutineScheduler.loadFromDisk`.
            do {
                let data = try Data(contentsOf: projectFile)
                let project = try decoder.decode(Project.self, from: data)
                loaded.append(project)
            } catch {
                BiscuitsLog.storage.error(
                    "ProjectStore.loadFromDisk: failed to load \(projectFile.lastPathComponent, privacy: .public): \(String(describing: error), privacy: .public)"
                )
                // Keep going — one bad project shouldn't drop the rest.
            }
        }
        // Apply the index ordering when present, else sort by createdAt.
        if let url = indexURL(),
           let data = try? Data(contentsOf: url),
           let index = try? decoder.decode(ProjectIndex.self, from: data) {
            let map = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
            var ordered: [Project] = []
            for id in index.projectIDs {
                if let p = map[id] { ordered.append(p) }
            }
            // Append any project that exists on disk but isn't in the index
            // (e.g. created on another machine and synced).
            for p in loaded where !ordered.contains(where: { $0.id == p.id }) {
                ordered.append(p)
            }
            self.projects = ordered
        } else {
            self.projects = loaded.sorted { $0.createdAt < $1.createdAt }
        }
    }

    private func normalizeMissingVisibleProjectFolders() {
        guard workspace != nil else { return }
        var usedFolderPaths = Set(
            projects
                .map { $0.folderPath.trimmedBiscuitsValue }
                .filter { !$0.isEmpty }
        )
        for index in projects.indices {
            if projects[index].isDefaultProject {
                continue
            }
            var changed = false
            if projects[index].folderPath.trimmedBiscuitsValue.isEmpty {
                projects[index].folderPath = uniqueProjectFolderPath(
                    forName: projects[index].name,
                    usedFolderPaths: &usedFolderPaths
                )
                projects[index].updatedAt = Date()
                changed = true
            }
            do {
                try ensureVisibleFolderExists(for: projects[index])
                if changed {
                    try persist(project: projects[index])
                }
            } catch {
                BiscuitsLog.storage.warning("ProjectStore: failed to prepare visible folder for '\(self.projects[index].name, privacy: .public)': \(error.localizedDescription)")
            }
        }
    }

    private func ensureVisibleFolderExists(for project: Project) throws {
        guard let workspace else { return }
        let url: URL
        if project.folderPath.trimmedBiscuitsValue.isEmpty {
            url = workspace.rootURL
        } else if let resolved = try? workspace.resolveSubpath(
            project.folderPath,
            // BUG FIX (bug-hunter): use `.workspaceExcludingCreds` so a
            // user (or upstream caller) cannot point a project's
            // visible folder at `<workspace>/Credentials/`, which would
            // cause `biscuit.md` and `handoff.md` mirror writes to land
            // inside the credentials vault. The hidden-metadata path
            // (`projectDirectory`) is unaffected — that lives under
            // `<workspace>/.biscuits/projects/<id>/` which is denied
            // through a separate guard.
            containment: .workspaceExcludingCreds
        ) {
            url = resolved
        } else {
            throw FilesystemError.outsideWorkspace(project.folderPath)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func removeVisibleProjectContextFiles(for project: Project, in workspace: WorkspaceHandle) throws {
        guard let visibleDir = visibleDirectory(for: project, in: workspace) else { return }
        let fm = FileManager.default
        for filename in Self.visibleProjectContextFilenames {
            let url = visibleDir.appendingPathComponent(filename, isDirectory: false)
            guard fm.fileExists(atPath: url.path) else { continue }
            let attributes = try fm.attributesOfItem(atPath: url.path)
            let type = attributes[.type] as? FileAttributeType
            guard type == .typeRegular || type == .typeSymbolicLink else {
                BiscuitsLog.storage.warning("ProjectStore.delete skipped non-file visible project context path \(url.path, privacy: .public)")
                continue
            }
            try fm.removeItem(at: url)
        }
    }

    private func uniqueProjectFolderPath(forName name: String, usedFolderPaths: inout Set<String>) -> String {
        let slug = Self.slugifyProjectFolderName(name)
        let base = "Projects/\(slug)"
        var candidate = base
        var suffix = 2
        while usedFolderPaths.contains(candidate) || visibleFolderExists(candidate) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        usedFolderPaths.insert(candidate)
        return candidate
    }

    private func visibleFolderExists(_ folderPath: String) -> Bool {
        guard let workspace,
              let url = try? workspace.resolveSubpath(folderPath, containment: .workspaceExcludingCreds) else {
            return false
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func slugifyProjectFolderName(_ name: String) -> String {
        // BUG FIX (2026-05-18 audit, LOW-E): transliterate before stripping
        // non-alphanumerics. Without this, a CJK / emoji-only project name
        // (e.g. "🎨", "日本語") slugified to the empty string and every
        // such project collided on the fallback "project" slug — a user
        // who created "🎨", "🎵", "🎬" would see all three under
        // `Projects/project-2`, `project-3`, `project-4` with no visible
        // link to their actual names. Applying `.toLatin` before
        // stripping recovers Latin-script transliterations of CJK
        // characters (e.g. "日本語" → "ri ben yu" → "ri-ben-yu") so
        // each project gets a meaningful slug.
        let transliterated = (name as NSString).applyingTransform(.toLatin, reverse: false) ?? name
        let folded = transliterated
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            .lowercased()
        let allowed = CharacterSet.alphanumerics
        var result = ""
        var lastWasDash = false
        for scalar in folded.unicodeScalars {
            if allowed.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                result.append("-")
                lastWasDash = true
            }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return trimmed.isEmpty ? "project" : trimmed
    }
}

// MARK: - Index payloads

private struct ProjectIndex: Codable {
    let projectIDs: [UUID]
}

private struct CurrentPointer: Codable {
    let currentProjectID: UUID
}
