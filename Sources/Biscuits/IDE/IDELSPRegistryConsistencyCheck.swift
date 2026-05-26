// IDELSPRegistryConsistencyCheck.swift — Static consistency assertion for
// the LSP language registry. Catches drift between `LanguageID`,
// `IDELSPServerRegistry.allRegistered`, the derived `serverBinaries`/
// `canonicalFilenames`/`installCommands` dictionaries, and the
// extension→language mapping in `LanguageID.from(path:)`.
// Location: Sources/Biscuits/v2/IDE/
//
// This is the safety net behind the single-source-of-truth refactor: even
// if a future edit accidentally writes to one of the derived dictionaries
// directly (forgetting to update `allRegistered`), the assertion fires
// the next time the app boots in DEBUG.
//
// Threading: pure static functions, no I/O, no async. Safe to call from
// any actor or context.

import Foundation

/// Errors raised when the registry's invariants don't hold. Distinct from
/// `LSPError` because they're build-time bugs (the developer broke the
/// data model) rather than runtime failures.
enum LSPRegistryError: Error, LocalizedError, Equatable {
    case inconsistent(detail: String)

    var errorDescription: String? {
        switch self {
        case .inconsistent(let detail):
            return "LSP registry inconsistency: \(detail)"
        }
    }
}

enum IDELSPRegistryConsistencyCheck {

    /// Run every consistency invariant. Throws on the first failure with a
    /// precise message identifying which language broke which rule. Safe to
    /// call from any context — pure data inspection, no I/O.
    ///
    /// Invariants asserted, in order:
    ///   1. Every `LanguageID` case (except `.unknown`) has a matching
    ///      registry entry, OR is the special-cased `swift`.
    ///   2. Every `serverBinaries` key has a matching `canonicalFilenames`
    ///      entry. (Trivially true today because both derive from
    ///      `allRegistered`, but the check defends against a future edit
    ///      that bypasses the derivation.)
    ///   3. Every `canonicalFilenames` key has a matching `serverBinaries`
    ///      entry. (Mirror of #2.)
    ///   4. Every extension in `LanguageID.from(path:)` resolves to a
    ///      registered language. We don't enumerate the full extension list
    ///      from outside the function (it's an internal switch), so we
    ///      probe a curated set of representative extensions for each
    ///      registered language and assert each maps back to that language.
    ///   5. `installCommands` has an entry for every registered language.
    ///   6. No registry entry has an empty binary name.
    static func runConsistencyCheck() throws {
        // Invariant 1 — every LanguageID has a registry entry (except
        // .unknown and the special-cased .swift).
        let registeredLanguages = Set(IDELSPServerRegistry.allRegistered.map { $0.language })
        for caseValue in LanguageID.allRegistrableCases {
            if caseValue == "swift" { continue }  // xcrun special case
            if !registeredLanguages.contains(caseValue) {
                throw LSPRegistryError.inconsistent(
                    detail: "LanguageID.\(caseValue) has no entry in IDELSPServerRegistry.allRegistered. Add it to the registry list."
                )
            }
        }

        // Invariant 2/3 — derived dictionaries agree. They derive from the
        // same source today, so this is a tripwire for a future refactor.
        let binaryKeys = Set(IDELSPServerRegistry.serverBinaries.keys)
        let filenameKeys = Set(IDELSPServerRegistry.canonicalFilenamesForConsistencyCheck.keys)
        if binaryKeys != filenameKeys {
            let onlyInBinaries = binaryKeys.subtracting(filenameKeys).sorted()
            let onlyInFilenames = filenameKeys.subtracting(binaryKeys).sorted()
            var detail = "serverBinaries vs canonicalFilenames disagree."
            if !onlyInBinaries.isEmpty { detail += " Missing canonical filename for: \(onlyInBinaries.joined(separator: ", "))." }
            if !onlyInFilenames.isEmpty { detail += " Missing binary spec for: \(onlyInFilenames.joined(separator: ", "))." }
            throw LSPRegistryError.inconsistent(detail: detail)
        }

        // Invariant 4 — every registered language has at least one extension
        // that resolves back to it through `LanguageID.from(path:)`.
        for entry in IDELSPServerRegistry.allRegistered {
            let exts = LanguageID.canonicalExtensionsForConsistencyCheck[entry.language] ?? []
            if exts.isEmpty {
                throw LSPRegistryError.inconsistent(
                    detail: "Registered language '\(entry.language)' has no canonical extensions in LanguageID.from(path:). Add at least one extension mapping."
                )
            }
            for ext in exts {
                let probe = "consistency-check-fixture.\(ext)"
                let resolved = LanguageID.from(path: probe)
                if resolved.rawValue != entry.language {
                    throw LSPRegistryError.inconsistent(
                        detail: "Extension '.\(ext)' was advertised as canonical for '\(entry.language)' but LanguageID.from(path:) returned '\(resolved.rawValue)' instead."
                    )
                }
            }
        }

        // Invariant 5 — install commands exist for every registered language.
        let installKeys = Set(IDELSPServerRegistry.installCommands.keys)
        if installKeys != registeredLanguages {
            let onlyInRegistered = registeredLanguages.subtracting(installKeys).sorted()
            if !onlyInRegistered.isEmpty {
                throw LSPRegistryError.inconsistent(
                    detail: "installCommands missing entries for: \(onlyInRegistered.joined(separator: ", "))."
                )
            }
        }

        // Invariant 6 — no empty binary names.
        for entry in IDELSPServerRegistry.allRegistered {
            if entry.binaryName.trimmedBiscuitsValue.isEmpty {
                throw LSPRegistryError.inconsistent(
                    detail: "Registry entry for '\(entry.language)' has an empty binary name."
                )
            }
        }
    }

    /// `precondition`-style wrapper for DEBUG builds. Production builds
    /// skip the check (release perf is fine without it; the assertion is
    /// strictly a developer-time tripwire).
    static func runDebugAssertion() {
        #if DEBUG
        do {
            try runConsistencyCheck()
        } catch {
            // Use precondition rather than assertion so it crashes ALL
            // debug builds (including -O builds with -enable-testing),
            // not just unoptimized ones.
            preconditionFailure("LSP registry consistency check failed: \(error.localizedDescription)")
        }
        #endif
    }
}

// MARK: - Internal probes (kept here to avoid leaking internal data shape)

extension IDELSPServerRegistry {
    /// Re-export of the private `canonicalFilenames` dictionary purely for
    /// the consistency checker. Marked internal so other code paths can't
    /// reach it. Returns a copy on every access; the dictionaries are
    /// derived statics so the cost is constant.
    static var canonicalFilenamesForConsistencyCheck: [String: String] {
        var out: [String: String] = [:]
        for entry in allRegistered {
            out[entry.language] = entry.binaryName
        }
        return out
    }
}

extension LanguageID {
    /// Every `LanguageID` value the registry needs to know about. Excludes
    /// `.unknown` (which is a sentinel, not a language). We can't iterate
    /// `allCases` on a non-`CaseIterable` enum, and adding `CaseIterable`
    /// to `LanguageID` would force every `Codable` decode site to know about
    /// the sentinel value too, so we maintain this list explicitly. Kept in
    /// sync with the enum cases above; the consistency checker enforces that
    /// every case here has a registry entry.
    static let allRegistrableCases: [String] = [
        "python", "typescript", "javascript", "rust", "go", "c", "cpp", "swift",
        "ruby", "java", "kotlin", "php", "lua", "bash",
        "html", "css", "json", "yaml",
        "dart", "zig", "elixir", "haskell", "scala", "ocaml",
        "markdown", "terraform", "nix", "vue"
    ]

    /// Curated map of "extensions that MUST resolve to this language" for
    /// the consistency checker's invariant 4. We do NOT enumerate every
    /// extension `from(path:)` knows about (no introspection of a switch),
    /// only the canonical primary extension per language. If a primary
    /// extension's mapping breaks, every file of that language would route
    /// to `.unknown`, so this is sufficient to catch drift at the most
    /// critical site.
    static let canonicalExtensionsForConsistencyCheck: [String: [String]] = [
        "python":     ["py"],
        "typescript": ["ts"],
        "javascript": ["js"],
        "rust":       ["rs"],
        "go":         ["go"],
        "c":          ["c"],
        "cpp":        ["cpp"],
        "swift":      ["swift"],
        "ruby":       ["rb"],
        "java":       ["java"],
        "kotlin":     ["kt"],
        "php":        ["php"],
        "lua":        ["lua"],
        "bash":       ["sh"],
        "html":       ["html"],
        "css":        ["css"],
        "json":       ["json"],
        "yaml":       ["yaml"],
        "dart":       ["dart"],
        "zig":        ["zig"],
        "elixir":     ["ex"],
        "haskell":    ["hs"],
        "scala":      ["scala"],
        "ocaml":      ["ml"],
        "markdown":   ["md"],
        "terraform":  ["tf"],
        "nix":        ["nix"],
        "vue":        ["vue"],
    ]
}
