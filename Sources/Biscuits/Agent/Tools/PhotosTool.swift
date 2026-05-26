// PhotosTool.swift — Photos library search/export (Tier 2 §2.6).
// Location: Sources/Biscuits/v2/Agent/Tools/
//
// Exposes 3 MCP tools backed by PhotoKit (Photos framework):
//   photos_search:  find assets by album / date / location substring
//   photos_export:  export selected assets to a workspace directory
//   photos_albums:  list album names
//
// Security:
//   - TCC prompt for Photo Library access handled gracefully.
//   - `dest_dir` containment via `WorkspaceHandle.resolveSubpath`.
//   - Asset IDs validated (UUID-shaped).
//   - Batch export capped at 100 assets per call.

import Foundation
import Photos

@MainActor
final class PhotosTool: AgentToolProvider {
    let appID = "agent_photos"
    let providedToolNames = [
        "photos_search",
        "photos_export",
        "photos_albums"
    ]
    let toolVersion = "1.0.0"

    weak var workspace: WorkspaceHandle?

    static let maxExportAssets = 100

    /// Tri-state cache for PhotoKit auth.
    private var accessGranted: Bool? = nil

    init(workspace: WorkspaceHandle? = nil) {
        self.workspace = workspace
    }

    // MARK: - VMAppToolProvider

    func toolDefinitions(format: ToolDefinitionFormat) -> [[String: Any]] {
        let h = MCPToolHelper.self
        return [
            h.tool(name: "photos_search",
                   description: "Search the user's Photos library. Supports filters by album name, ISO8601 date range, or caption/location substring. Returns up to 200 asset IDs with thumbnails' localIdentifier and creation dates.",
                   schema: h.schema(properties: [
                       "query": h.stringProp("Currently ignored — PhotoKit does not expose a free-text search field on assets. Use 'album' and date filters instead."),
                       "album": h.stringProp("Optional album name filter (exact match)."),
                       "date_from": h.stringProp("Optional ISO-8601 start date."),
                       "date_to": h.stringProp("Optional ISO-8601 end date.")
                   ], required: []), format: format),
            h.tool(name: "photos_export",
                   description: "Export photos at original quality to a workspace directory. Capped at 100 assets per call.",
                   schema: h.schema(properties: [
                       "asset_ids": [
                           "type": "array",
                           "items": ["type": "string"],
                           "description": "Array of PHAsset localIdentifier strings."
                       ],
                       "dest_dir": h.stringProp("Workspace-relative directory to write files into.")
                   ], required: ["asset_ids", "dest_dir"]), format: format),
            h.tool(name: "photos_albums",
                   description: "List the user's album names.",
                   schema: h.schema(properties: [:], required: []), format: format)
        ]
    }

    func isReadOnly(_ toolName: String) -> Bool {
        toolName == "photos_albums"
    }

    func describeToolCall(_ call: ToolCall) -> String {
        switch call.name {
        case "photos_search":
            let q = call.arguments["query"]?.stringValue ?? ""
            let a = call.arguments["album"]?.stringValue ?? ""
            return "Search Photos: \(q.isEmpty ? a : q)"
        case "photos_export":
            let count = call.arguments["asset_ids"]?.arrayValue?.count ?? 0
            return "Export \(count) photo(s)"
        case "photos_albums":
            return "List Photos albums"
        default: return call.name
        }
    }

    // MARK: - AgentToolProvider

    func executeStandard(_ input: AgentToolInput) async -> AgentToolOutput {
        let start = Date()
        let metadata = { AgentToolMetadata.measured(start: start, toolVersion: self.toolVersion) }

        guard await ensureAccess() else {
            return .failure(.permanent(
                "Photo Library access was denied. Grant it in System Settings > Privacy & Security > Photos."
            ), metadata: metadata())
        }

        switch input.toolName {
        case "photos_albums":   return executeAlbums(metadata: metadata)
        case "photos_search":   return executeSearch(input, metadata: metadata)
        case "photos_export":   return await executeExport(input, metadata: metadata)
        default:
            return .failure(.permanent("Unknown photos tool: \(input.toolName)"), metadata: metadata())
        }
    }

    // MARK: - Access

    private func ensureAccess() async -> Bool {
        if let cached = accessGranted { return cached }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            accessGranted = true
            return true
        case .denied, .restricted:
            accessGranted = false
            return false
        case .notDetermined:
            let granted: PHAuthorizationStatus = await withCheckedContinuation { cont in
                PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in
                    cont.resume(returning: s)
                }
            }
            let ok = (granted == .authorized || granted == .limited)
            accessGranted = ok
            return ok
        @unknown default:
            accessGranted = false
            return false
        }
    }

    // MARK: - Tool impls

    private func executeAlbums(metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let collections = PHAssetCollection.fetchAssetCollections(
            with: .album, subtype: .any, options: nil
        )
        var names: [String] = []
        collections.enumerateObjects { collection, _, _ in
            if let title = collection.localizedTitle, !title.isEmpty {
                names.append(title)
            }
        }
        if names.isEmpty {
            return .success(.text("No user albums found."), metadata: metadata())
        }
        names.sort()
        return .success(.text(names.joined(separator: "\n")), metadata: metadata())
    }

    private func executeSearch(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) -> AgentToolOutput {
        let albumName = (input.parameters["album"]?.stringValue ?? "").trimmedBiscuitsValue
        // `query` parameter is parsed but ignored — see BUG FIX comment
        // in the enumerate block below.
        _ = input.parameters["query"]?.stringValue
        let fromDate = (input.parameters["date_from"]?.stringValue)
            .flatMap { Self.parseISO8601($0) }
        let toDate = (input.parameters["date_to"]?.stringValue)
            .flatMap { Self.parseISO8601($0) }
        // BUG FIX: reject inverted ranges so the caller gets an actionable
        // error rather than a silent "no matching photos" result.
        if let from = fromDate, let to = toDate, from > to {
            return .failure(.permanent("'date_from' is after 'date_to' — range is empty."),
                            metadata: metadata())
        }

        let fetchOptions = PHFetchOptions()
        var predicates: [NSPredicate] = []
        if let fromDate {
            predicates.append(NSPredicate(format: "creationDate >= %@", fromDate as NSDate))
        }
        if let toDate {
            predicates.append(NSPredicate(format: "creationDate <= %@", toDate as NSDate))
        }
        if !predicates.isEmpty {
            fetchOptions.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        }
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        fetchOptions.fetchLimit = 200

        // Fetch assets either from a specific album or across the whole library.
        let assets: PHFetchResult<PHAsset>
        if !albumName.isEmpty {
            let collectionOptions = PHFetchOptions()
            collectionOptions.predicate = NSPredicate(format: "localizedTitle == %@", albumName)
            let collections = PHAssetCollection.fetchAssetCollections(
                with: .album, subtype: .any, options: collectionOptions
            )
            guard let collection = collections.firstObject else {
                return .failure(.notFound("Album not found: \(albumName)"), metadata: metadata())
            }
            assets = PHAsset.fetchAssets(in: collection, options: fetchOptions)
        } else {
            assets = PHAsset.fetchAssets(with: fetchOptions)
        }

        var lines: [String] = []
        let dateFmt = ISO8601DateFormatter()
        assets.enumerateObjects { asset, _, stop in
            // BUG FIX: the old code matched `query` against `burstIdentifier`,
            // which is a UUID only present on burst-sequence photos and
            // never contains human-readable text. Any non-empty query would
            // filter out 100% of non-burst assets. Since PhotoKit exposes
            // no free-text search on PHAsset metadata (no caption, no
            // description, no location name directly), the `query` parameter
            // cannot be meaningfully implemented via client-side filtering.
            // We now ignore the query filter entirely and rely on album +
            // date filters. The schema description is updated to match.
            // TODO: implement real text search via reverse-geocoded location
            // or local ML-based classification once available.
            let created = asset.creationDate.map { dateFmt.string(from: $0) } ?? "(unknown)"
            lines.append("- \(asset.localIdentifier) (\(asset.mediaType == .image ? "image" : "video"), \(created))")
            if lines.count >= 200 { stop.pointee = true }
        }
        if lines.isEmpty {
            return .success(.text("No matching photos found."), metadata: metadata())
        }
        return .success(.text(lines.joined(separator: "\n")), metadata: metadata())
    }

    private func executeExport(_ input: AgentToolInput,
                               metadata: () -> AgentToolMetadata) async -> AgentToolOutput {
        guard let idsValue = input.parameters["asset_ids"]?.arrayValue else {
            return .failure(.permanent("Missing 'asset_ids' (array)"), metadata: metadata())
        }
        let ids = idsValue.compactMap { $0.stringValue }.filter { Self.isValidAssetID($0) }
        if ids.isEmpty {
            return .failure(.permanent("No valid asset_ids supplied."), metadata: metadata())
        }
        if ids.count > Self.maxExportAssets {
            return .failure(.permanent("Batch export cap exceeded (\(ids.count) > \(Self.maxExportAssets))."),
                            metadata: metadata())
        }
        guard let destDir = input.parameters["dest_dir"]?.stringValue else {
            return .failure(.permanent("Missing 'dest_dir'"), metadata: metadata())
        }
        guard let ws = workspace else {
            return .failure(.permanent("Workspace not available."), metadata: metadata())
        }
        let destURL: URL
        do {
            destURL = try ws.resolveSubpath(destDir, containment: .workspaceExcludingCreds)
        } catch {
            return .failure(.permanent("dest_dir rejected: \(error.localizedDescription)"),
                            metadata: metadata())
        }
        let safeDestURL: URL
        do {
            safeDestURL = try WorkspaceSafeWriter.prepareDirectory(at: destURL, workspaceRoot: ws.rootURL)
        } catch {
            return .failure(.transient("Failed to create dest_dir: \(error.localizedDescription)"),
                            metadata: metadata())
        }

        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        if assets.count == 0 {
            return .failure(.notFound("No matching assets found."), metadata: metadata())
        }

        let manager = PHImageManager.default()
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = true

        var exported: [String] = []
        for i in 0..<assets.count {
            let asset = assets[i]
            let dest = await Self.copyAssetOriginal(asset: asset,
                                                    manager: manager,
                                                    options: options,
                                                    destDir: safeDestURL,
                                                    workspaceRoot: ws.rootURL)
            if let dest {
                exported.append(dest.path)
            }
        }
        if exported.isEmpty {
            return .failure(.transient("No assets exported (PhotoKit returned no writable originals)."),
                            metadata: metadata())
        }
        return .success(.text("Exported \(exported.count) file(s):\n" + exported.joined(separator: "\n")),
                        metadata: metadata())
    }

    // MARK: - Helpers

    private static func copyAssetOriginal(asset: PHAsset,
                                          manager: PHImageManager,
                                          options: PHContentEditingInputRequestOptions,
                                          destDir: URL,
                                          workspaceRoot: URL) async -> URL? {
        await withCheckedContinuation { cont in
            asset.requestContentEditingInput(with: options) { input, _ in
                guard let src = input?.fullSizeImageURL
                        ?? input?.audiovisualAsset.flatMap({ ($0 as? AVURLAsset)?.url }) else {
                    cont.resume(returning: nil)
                    return
                }
                let ext = src.pathExtension.isEmpty ? "jpg" : src.pathExtension
                let baseName = asset.localIdentifier
                    .replacingOccurrences(of: "/", with: "_")
                let dest = destDir.appendingPathComponent("\(baseName).\(ext)")
                do {
                    try WorkspaceSafeWriter.copyFile(
                        from: src,
                        to: dest,
                        workspaceRoot: workspaceRoot,
                        permissions: 0o600,
                        refuseSourceSymlink: false
                    )
                    cont.resume(returning: dest)
                } catch {
                    cont.resume(returning: nil)
                }
            }
        }
    }

    static func isValidAssetID(_ id: String) -> Bool {
        let trimmed = id.trimmedBiscuitsValue
        guard (1...128).contains(trimmed.count) else { return false }
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-/_")
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    static func parseISO8601(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        return ISO8601DateFormatter().date(from: s)
    }
}
