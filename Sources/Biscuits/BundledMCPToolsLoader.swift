import Foundation

/// First-run loader that registers the bundled MCP servers shipped inside
/// the .app bundle (`Resources/BundledMCPTools/<id>/src/index.js`) as
/// installed plugins in the `PluginManager`.
///
/// Design:
///   * Source-of-truth lives inside the signed .app bundle, so the app does
///     not depend on the developer-machine path. Runtime npm dependencies
///     are installed into an app-data cache by `PluginExecutor` before start.
///   * On every launch, `runIfNeeded()` walks the bundled tree and — for any
///     bundled server NOT already registered in `installedManifests` —
///     reads `<id>/package.json` for the npm short-name, resolves the
///     absolute path to `<id>/src/index.js`, constructs a `PluginManifest`
///     via `PluginManifest.bundled(...)`, and hands it to
///     `PluginManager.registerBundled(...)` which persists the manifest
///     under `v2/Plugins/<id>.json` and surfaces the server in the launcher.
///   * Idempotent: servers already registered (matched by `id`) are skipped.
///     A user who later uninstalls a bundled server will see it re-register
///     on next launch — matching the behaviour of `BundledSkillsLoader` and
///     the intended semantics of a bundled catalog.
///   * Bundled servers are registered as installed but NOT auto-started.
///     `@modelcontextprotocol/sdk`'s `node_modules` tree is prepared by
///     `PluginExecutor` in a writable runtime cache the first time the server
///     starts. Newly imported bundled servers are started once after import so
///     first launch exposes the same MCP tools later launches expose.
///   * Parse / I/O failures log a warning and skip that server — a single
///     malformed package.json must never crash the loader.
///
/// No Yams dependency: we parse package.json via `JSONSerialization` which
/// is already linked in Foundation. The frontmatter schema is:
///   {
///     "name": "academic-research-mcp",
///     "version": "1.0.0",
///     "description": "…",
///     "main": "src/index.js",
///     …
///   }
/// We care about `name` (package short-name, reused as `mcpPackageID`) and
/// optionally `description` (used as the human-readable app name when the
/// package's `name` is kebab-case).
@MainActor
final class BundledMCPToolsLoader {
    private let pluginManager: PluginManager

    init(pluginManager: PluginManager) {
        self.pluginManager = pluginManager
    }

    // MARK: - Public

    /// Walk the bundled MCP tree and register any server whose `id` is not
    /// already present in `PluginManager.installedManifests`. Safe to call
    /// on every launch.
    func runIfNeeded() async {
        guard let bundleRoot = Bundle.module.url(
            forResource: "BundledMCPTools", withExtension: nil
        ) else {
            BiscuitsLog.plugin.warning(
                "BundledMCPToolsLoader: Bundle.module has no BundledMCPTools resource — import skipped."
            )
            return
        }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: bundleRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            BiscuitsLog.plugin.warning(
                "BundledMCPToolsLoader: failed to enumerate \(bundleRoot.path, privacy: .public)"
            )
            return
        }

        // Existing installed ids for O(1) dedup.
        let existingIDs = Set(pluginManager.installedManifests.keys)

        var imported = 0
        var skipped = 0
        var failed = 0

        for dir in entries {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }

            // Skip any `_shared` / vendor subdirs (reserved for a future shared
            // `node_modules/` tree) so they don't get registered as servers.
            let id = dir.lastPathComponent
            if id.hasPrefix("_") || id.hasPrefix(".") { continue }

            if existingIDs.contains(id) {
                skipped += 1
                continue
            }

            let packageJSONURL = dir.appendingPathComponent("package.json")
            let entrypointURL = dir.appendingPathComponent("src/index.js")

            guard fm.fileExists(atPath: packageJSONURL.path),
                  fm.fileExists(atPath: entrypointURL.path) else {
                BiscuitsLog.plugin.warning(
                    "BundledMCPToolsLoader: \(id, privacy: .public) missing package.json or src/index.js — skipped."
                )
                failed += 1
                continue
            }

            guard let parsed = Self.parsePackageJSON(at: packageJSONURL) else {
                BiscuitsLog.plugin.warning(
                    "BundledMCPToolsLoader: package.json parse failed for \(id, privacy: .public)"
                )
                failed += 1
                continue
            }

            let manifest = PluginManifest.bundled(
                id: id,
                name: Self.humanReadableName(from: id, description: parsed.description),
                packageName: parsed.name,
                entrypointPath: entrypointURL.path
            )

            do {
                try pluginManager.registerBundled(
                    manifest: manifest,
                    systemImage: "shippingbox",
                    category: .utility
                )
                imported += 1
            } catch {
                BiscuitsLog.plugin.error(
                    "BundledMCPToolsLoader: registerBundled failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                failed += 1
            }
        }

        BiscuitsLog.plugin.info(
            "BundledMCPToolsLoader: imported=\(imported, privacy: .public) skipped=\(skipped, privacy: .public) failed=\(failed, privacy: .public)"
        )

        if imported > 0 {
            await pluginManager.startAllInstalled()
        }
    }

    // MARK: - package.json parsing

    /// Subset of npm package.json fields we care about.
    struct ParsedPackageJSON {
        var name: String           // e.g. "academic-research-mcp"
        var version: String        // e.g. "1.0.0"
        var description: String?   // optional long description
    }

    /// Read + parse package.json via JSONSerialization. Returns nil if
    /// `name` is absent or empty.
    static func parsePackageJSON(at url: URL) -> ParsedPackageJSON? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let name = (obj["name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return nil
        }
        let version = (obj["version"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "1.0.0"
        let description = (obj["description"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedPackageJSON(
            name: name,
            version: version.isEmpty ? "1.0.0" : version,
            description: description?.isEmpty == true ? nil : description
        )
    }

    // MARK: - Display-name derivation

    /// Turn `academic-research-mcp` into `Academic Research`, dropping the
    /// trailing `-mcp` suffix. If the kebab-case id doesn't match the MCP
    /// naming convention, fall back to `id` verbatim.
    static func humanReadableName(from id: String, description: String?) -> String {
        var stem = id
        if stem.hasSuffix("-mcp") {
            stem = String(stem.dropLast(4))
        }
        let words = stem.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let derived = words.joined(separator: " ")
        return derived.isEmpty ? id : derived
    }
}
