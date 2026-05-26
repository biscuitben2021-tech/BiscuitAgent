import Foundation

@MainActor
enum ComposerReferenceSearch {
    static func suggestions(
        query rawQuery: String,
        codebaseIndexer: CodebaseIndexer?,
        languageServer: IDELanguageServer?,
        workspace: WorkspaceHandle?,
        limit: Int = 12
    ) async -> [ComposerReferenceSuggestion] {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var suggestions: [ComposerReferenceSuggestion] = []
        var seen = Set<String>()

        func append(_ suggestion: ComposerReferenceSuggestion) {
            guard suggestions.count < limit else { return }
            guard !seen.contains(suggestion.id) else { return }
            seen.insert(suggestion.id)
            suggestions.append(suggestion)
        }

        if let codebaseIndexer {
            for path in codebaseIndexer.findFiles(matching: query, limit: 6) {
                append(ComposerReferenceFormatting.file(path: path))
            }

            if !query.isEmpty {
                for symbol in codebaseIndexer.findSymbol(name: query, limit: 6) {
                    append(ComposerReferenceFormatting.symbol(
                        name: symbol.name,
                        kind: .symbol,
                        symbolKind: symbol.kind,
                        file: symbol.file,
                        line: symbol.line,
                        detail: symbol.signature
                    ))
                }

                if codebaseIndexer.isReady {
                    for hit in codebaseIndexer.searchSemantic(query: query, k: 4) {
                        append(ComposerReferenceFormatting.symbol(
                            name: hit.symbol.name,
                            kind: .semantic,
                            symbolKind: hit.symbol.kind,
                            file: hit.symbol.file,
                            line: hit.symbol.line,
                            detail: hit.symbol.signature
                        ))
                    }
                }
            }
        }

        if suggestions.count < limit, let workspace {
            for path in workspaceFileMatches(query: query, workspace: workspace, limit: 6) {
                append(ComposerReferenceFormatting.file(path: path))
            }
        }

        if suggestions.count < limit,
           !query.isEmpty,
           let languageServer {
            let symbols = (try? await languageServer.workspaceSymbols(query: query, limit: 6)) ?? []
            for symbol in symbols {
                let path = IDELSPURIMapper.workspaceRelativePath(
                    fromURI: symbol.uri,
                    workspace: workspace
                ) ?? symbol.uri
                append(ComposerReferenceFormatting.symbol(
                    name: symbol.name,
                    kind: .lspSymbol,
                    symbolKind: symbol.kind.display,
                    file: path,
                    line: symbol.range.start.line + 1,
                    detail: symbol.detail
                ))
            }
        }

        return suggestions
    }

    private static func workspaceFileMatches(
        query: String,
        workspace: WorkspaceHandle,
        limit: Int
    ) -> [String] {
        let root = workspace.rootURL
        let needle = query.lowercased()
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsPackageDescendants, .skipsHiddenFiles]
        ) else {
            return []
        }

        var matches: [(path: String, score: Int)] = []
        var visited = 0
        for case let url as URL in enumerator {
            visited += 1
            if visited > 3_000 { break }

            let name = url.lastPathComponent
            if shouldSkip(name: name) {
                enumerator.skipDescendants()
                continue
            }

            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                continue
            }

            let relative = relativePath(url: url, root: root)
            guard !relative.isEmpty else { continue }
            let haystack = relative.lowercased()
            guard needle.isEmpty || haystack.contains(needle) else { continue }

            let basename = name.lowercased()
            let score: Int
            if needle.isEmpty {
                score = 10
            } else if basename == needle {
                score = 0
            } else if basename.hasPrefix(needle) {
                score = 1
            } else if basename.contains(needle) {
                score = 2
            } else {
                score = 3
            }
            matches.append((relative, score))
            if matches.count >= limit * 4 { break }
        }

        return matches
            .sorted {
                if $0.score != $1.score { return $0.score < $1.score }
                return $0.path.localizedCaseInsensitiveCompare($1.path) == .orderedAscending
            }
            .prefix(limit)
            .map(\.path)
    }

    private static func shouldSkip(name: String) -> Bool {
        let skipped: Set<String> = [
            ".git", ".biscuits", "Credentials", "node_modules", ".build",
            "build", "dist", ".venv", "__pycache__", "DerivedData"
        ]
        return skipped.contains(name)
    }

    private static func relativePath(url: URL, root: URL) -> String {
        let rootComponents = root.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.starts(with: rootComponents) else { return url.lastPathComponent }
        return components.dropFirst(rootComponents.count).joined(separator: "/")
    }
}
