import Foundation
#if canImport(AppKit)
import AppKit
import ApplicationServices
#endif
import Combine

// MARK: - Models

/// A running application visible to the host control bridge.
struct HostApp: Codable, Equatable, Identifiable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let pid: Int32
    let isActive: Bool
}

/// A window owned by a running application. `id` is a synthetic stable string
/// (`pid:index`) that the agent passes back to read/click against the same
/// AXUIElement during a session.
struct HostWindow: Codable, Equatable, Identifiable {
    let id: String          // "<pid>:<index>"
    let pid: Int32
    let appName: String
    let title: String
    let frame: HostRect
    let isMain: Bool
}

struct HostRect: Codable, Equatable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    /// Empty / placeholder rect used when AX returns no frame for a window.
    /// The activity indicator falls back to a centered HUD when this is set.
    static let zero = HostRect(x: 0, y: 0, width: 0, height: 0)
}

/// One node in the AX tree dump returned by `host_read_window`.
struct HostAXNode: Codable, Equatable {
    let role: String
    let title: String?
    let value: String?
    let path: String      // "0/2/1" — index path used by host_click
    let depth: Int
    let frame: HostRect?
    let isClickable: Bool
}

enum HostControlError: LocalizedError {
    case axNotAvailable
    case permissionDenied
    case appNotFound(String)
    case windowNotFound(String)
    case elementNotFound(String)
    case appleScriptError(String)
    case allowlistDenied(String)

    var errorDescription: String? {
        switch self {
        case .axNotAvailable:
            return "Accessibility API is unavailable on this platform."
        case .permissionDenied:
            return "Accessibility permission was not granted. Open System Settings → Privacy & Security → Accessibility and enable Biscuits."
        case .appNotFound(let name):
            return "App not running: \(name)."
        case .windowNotFound(let id):
            return "Window not found: \(id). Call host_list_windows again — the window may have closed."
        case .elementNotFound(let path):
            return "Element not found at path \(path). Call host_read_window again — the AX tree may have changed."
        case .appleScriptError(let msg):
            return "AppleScript error: \(msg)"
        case .allowlistDenied(let bundleID):
            return "Host control denied for \(bundleID). Approve it in Settings → Host Control."
        }
    }
}

// MARK: - HostControlService

/// Bridges the agent into the user's *real* macOS via the Accessibility API
/// and an AppleScript backend. Both backends are wrapped behind a per-app
/// allowlist so the user always opts in before the agent touches an app.
@MainActor
final class HostControlService: ObservableObject {

    // MARK: Allowlist & activity state

    /// Per-app session allowlist. The bundle IDs in here have been approved
    /// for this run of Biscuits and won't re-prompt until next launch (or
    /// until the user revokes via Settings).
    @Published private(set) var allowedBundleIDs: Set<String> = []

    /// Bundle IDs the user has explicitly persisted as "always allow". These
    /// are loaded from BiscuitsSettings on init and never expire across runs.
    @Published private(set) var persistentAllowedBundleIDs: Set<String> = []

    /// The window the agent is currently interacting with, used by
    /// `HostActivityIndicator` to flash a gold border around the real Mac
    /// window. `nil` when idle.
    @Published var activeTouch: HostWindow?

    /// Live publisher for activity events that the indicator subscribes to.
    /// Emits a window each time the agent starts touching it; emits nil when
    /// the touch ends.
    let activityPublisher = PassthroughSubject<HostWindow?, Never>()

    private let settingsStore: BiscuitsSettingsStore?

    init(settingsStore: BiscuitsSettingsStore? = nil) {
        self.settingsStore = settingsStore
        // Hydrate persistent allowlist from settings if present.
        if let store = settingsStore {
            persistentAllowedBundleIDs = Set(store.settings.hostControlAllowedBundleIDs)
            allowedBundleIDs = persistentAllowedBundleIDs
        }
    }

    // MARK: Permissions

    /// True when AX is currently trusted. Pass `prompt: true` to surface the
    /// system grant dialog (only effective the first time per process per
    /// permission grant).
    @discardableResult
    func ensureAXPermission(prompt: Bool = true) -> Bool {
        #if canImport(AppKit)
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts: CFDictionary = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
        #else
        return false
        #endif
    }

    // MARK: Allowlist API

    /// True when the bundle ID is currently approved (either for the session
    /// or persistently). Used by the tool provider as a precondition.
    func isAllowed(_ bundleID: String) -> Bool {
        allowedBundleIDs.contains(bundleID) || persistentAllowedBundleIDs.contains(bundleID)
    }

    /// Add a bundle ID to the session allowlist. Used by the approval flow
    /// after the user clicks "Allow once".
    func allowForSession(_ bundleID: String) {
        allowedBundleIDs.insert(bundleID)
    }

    /// Add a bundle ID to the persistent allowlist (saved to settings) and
    /// the session allowlist.
    func allowAlways(_ bundleID: String) {
        // BUG FIX (idempotent: skip disk write if already present): repeated
        // calls to `allowAlways` for the same bundleID used to write
        // settings.json N times, each a synchronous disk write with umask
        // manipulation. `Set.insert(_:)` returns `(inserted: Bool, …)`; use
        // it to short-circuit when nothing changed.
        let didInsertPersistent = persistentAllowedBundleIDs.insert(bundleID).inserted
        let didInsertSession = allowedBundleIDs.insert(bundleID).inserted
        if didInsertPersistent || didInsertSession {
            persist()
        }
    }

    /// Revoke a single bundle ID from both lists.
    func revoke(_ bundleID: String) {
        allowedBundleIDs.remove(bundleID)
        persistentAllowedBundleIDs.remove(bundleID)
        persist()
    }

    /// Revoke ALL host-control approvals (both session and persistent).
    /// Used by the "Revoke all" button in the settings panel.
    func revokeAll() {
        allowedBundleIDs.removeAll()
        persistentAllowedBundleIDs.removeAll()
        persist()
    }

    private func persist() {
        guard let store = settingsStore else { return }
        store.settings.hostControlAllowedBundleIDs = Array(persistentAllowedBundleIDs).sorted()
        store.save()
    }

    // MARK: Activity indicator hooks

    /// Wraps a host-control operation so the floating gold border lights up
    /// while the agent is touching the window, then clears.
    func withActivity<T>(window: HostWindow?, _ body: () async throws -> T) async rethrows -> T {
        if let w = window {
            activeTouch = w
            activityPublisher.send(w)
        }
        defer {
            activeTouch = nil
            activityPublisher.send(nil)
        }
        return try await body()
    }

    // MARK: List apps

    func listApps() -> [HostApp] {
        #if canImport(AppKit)
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { app in
                guard let bid = app.bundleIdentifier else { return nil }
                let name = app.localizedName ?? bid
                return HostApp(
                    bundleID: bid,
                    name: name,
                    pid: app.processIdentifier,
                    isActive: app.isActive
                )
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        #else
        return []
        #endif
    }

    // MARK: List windows

    /// All windows for one app, or — when `bundleID` is nil — for every regular app.
    func listWindows(bundleID: String? = nil) throws -> [HostWindow] {
        #if canImport(AppKit)
        guard ensureAXPermission(prompt: false) else { throw HostControlError.permissionDenied }

        let apps: [NSRunningApplication]
        if let bid = bundleID {
            apps = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
            if apps.isEmpty { throw HostControlError.appNotFound(bid) }
        } else {
            apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        }

        var out: [HostWindow] = []
        for app in apps {
            guard let bid = app.bundleIdentifier else { continue }
            let appElement = AXUIElementCreateApplication(app.processIdentifier)
            var windowsValue: CFTypeRef?
            let res = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
            guard res == .success, let windows = windowsValue as? [AXUIElement] else { continue }

            var mainWindowRef: CFTypeRef?
            AXUIElementCopyAttributeValue(appElement, kAXMainWindowAttribute as CFString, &mainWindowRef)
            // Use ObjectIdentifier-style reference comparison via CFEqual.

            for (idx, w) in windows.enumerated() {
                let title = axStringAttribute(w, kAXTitleAttribute) ?? ""
                let frame = axFrameAttribute(w) ?? HostRect.zero
                let isMain: Bool
                if let mw = mainWindowRef {
                    isMain = CFEqual(mw, w)
                } else {
                    isMain = idx == 0
                }
                _ = bid // bundleID is currently informational only — ID is pid-keyed
                out.append(HostWindow(
                    id: "\(app.processIdentifier):\(idx)",
                    pid: app.processIdentifier,
                    appName: app.localizedName ?? bid,
                    title: title,
                    frame: frame,
                    isMain: isMain
                ))
            }
        }
        return out
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    // MARK: Read window AX tree

    /// Returns a flat outline of the AX tree under a window. Each row carries
    /// an index `path` ("0/2/1") that `host_click` accepts as the target.
    /// Limits: depth ≤ 12, total nodes ≤ 400 to keep the dump bounded.
    func readWindow(windowID: String) throws -> [HostAXNode] {
        #if canImport(AppKit)
        guard ensureAXPermission(prompt: false) else { throw HostControlError.permissionDenied }
        let window = try resolveWindow(windowID: windowID)

        var rows: [HostAXNode] = []
        walk(window.element, depth: 0, path: "0", limit: 400, rows: &rows)
        return rows
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    // MARK: Click

    /// Click an element identified by an index path inside a window.
    /// Tries `AXPress` first; falls back to a synthesized mouse click at the
    /// element's center if the element does not respond to `AXPress`.
    func click(windowID: String, elementPath: String) async throws {
        #if canImport(AppKit)
        guard ensureAXPermission(prompt: false) else { throw HostControlError.permissionDenied }
        let window = try resolveWindow(windowID: windowID)

        try await withActivity(window: window.descriptor) {
            guard let element = resolveElement(in: window.element, path: elementPath) else {
                throw HostControlError.elementNotFound(elementPath)
            }

            // Prefer the high-level AX action — works for buttons, menu items,
            // checkboxes, links. Only synthesize a real click if the element
            // refuses AXPress.
            //
            // BUG FIX (queued-vs-completed): `AXUIElementPerformAction`
            // returns `.success` after the action is QUEUED, not after it
            // completes. If the target window/element is destroyed between
            // queue and execution (window closed during animation, tab
            // switch), the press is silently dropped and the caller is
            // misled into thinking the click landed. Verify the element is
            // still observable after queuing — if the role attribute now
            // returns an error, the press never reached anything and we
            // should fall back to the synthetic click (which posts an
            // event-system click at the recorded frame, also handling the
            // "element gone" case by hitting whatever is at that point).
            let actionResult = AXUIElementPerformAction(element, kAXPressAction as CFString)
            if actionResult == .success {
                var roleValue: CFTypeRef?
                let probe = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue)
                if probe == .success {
                    return
                }
                // Element was destroyed between queue and probe — fall
                // through to the synthetic click below as the recovery path.
                BiscuitsLog.hostControl.warning("HostControl.click: AXPress queued .success but element no longer observable; falling back to synthetic click")
            }

            // Fall back to synthetic mouse click at the element center.
            guard let frame = axFrameAttribute(element) else {
                throw HostControlError.elementNotFound("\(elementPath) (no frame)")
            }
            let center = CGPoint(x: frame.x + frame.width / 2, y: frame.y + frame.height / 2)
            postSyntheticClick(at: center)
        }
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    // MARK: Type into focused field

    func typeText(_ text: String) async throws {
        #if canImport(AppKit)
        guard ensureAXPermission(prompt: false) else { throw HostControlError.permissionDenied }
        await withActivity(window: focusedWindowDescriptor()) {
            postSyntheticTyping(text)
        }
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    // MARK: AppleScript / JXA

    /// Capability-based AppleScript inspection.
    ///
    /// **Old model (replaced):** A negative-policy regex blocklist of ~16
    /// "dangerous" patterns (shell escape, keychain access, Finder delete,
    /// etc.). The model had documented evasions: Unicode homoglyphs that
    /// AppleScript's parser treats as keywords but the regex doesn't match,
    /// AppleScript line/block comments splitting keywords across regex
    /// boundaries, runtime string concatenation (`"do" & " shell " & "script"`)
    /// that produces the dangerous keyword only after evaluation, scripting
    /// addition loading via `using terms from`, and so on. Every audit cycle
    /// found at least one structural class the regex couldn't catch.
    ///
    /// **New model (this implementation):** A positive-policy capability
    /// allowlist. The script is rejected unless ALL of these hold:
    ///
    ///   1. After comment stripping and Unicode normalization, the source
    ///      contains NO occurrence of any AppleScript primitive that lets
    ///      the script reach below the `tell <app>` capability surface
    ///      (`do shell script`, `do script`, `load script`, `run script`,
    ///      `using terms from`, `system attribute`, UI-scripting verbs,
    ///      JXA bridge primitives). These are absolute denials: NEVER
    ///      allowed regardless of which app target encloses them.
    ///
    ///   2. Every `tell application "X"` and `tell application id "Y"`
    ///      target appears in `defaultAllowedAppleScriptApps` (literal
    ///      name) or `defaultAllowedAppleScriptBundleIDs` (bundle id).
    ///      Apps NOT in the allowlist — Finder, System Events, Terminal,
    ///      iTerm, Script Editor, Automator, Keychain Access, etc. — cause
    ///      the script to be rejected even if the per-bundle Host Control
    ///      allowlist (the OUTER gate) approved the app. The capability
    ///      model is the INNER gate.
    ///
    /// **Why positive policy is structurally better:** A negative blocklist
    /// must enumerate every known evasion. A positive allowlist enumerates
    /// the legitimate use cases (read events from Calendar, send a Message,
    /// search Notes) and rejects everything else. New evasion classes (a
    /// future scripting addition that exposes some capability we haven't
    /// thought of) cannot reach the script's app target unless that target
    /// itself is allowlisted, AND every primitive used must be on the
    /// inner allowlist. Two AND'd gates instead of an OR'd blocklist.
    ///
    /// **Defense-in-depth context:** The capability model is the THIRD
    /// gate. It sits inside two outer gates that the user already crosses:
    ///   - The matrix says `host_applescript` is `.confirm` — every call
    ///     surfaces a per-call dialog.
    ///   - `HostControlService.allowedBundleIDs` requires per-app approval
    ///     via the "Approved hosts" UI — a session or persistent grant
    ///     for each `tell <app>` target.
    /// A regex blocklist evasion would have defeated all three gates.
    /// A capability allowlist evasion has to defeat the inner gate AND
    /// match an allowlisted target AND obtain the outer two grants.

    /// AppleScript-language primitives that are NEVER allowed regardless of
    /// app target. These cover the structural escape vectors below the
    /// `tell <app>` capability surface — shell-out, dynamic script eval,
    /// scripting-addition loading, system control, UI scripting, and the
    /// JXA Objective-C bridge. NSAppleScript only compiles AppleScript so
    /// a pure JXA script won't compile, but JXA snippets smuggled inside
    /// an AppleScript via `do shell script "osascript -l JavaScript ..."`
    /// or `run script` would bypass that natural barrier — the JXA
    /// patterns below close those indirect paths.
    private static let forbiddenAppleScriptPrimitives: [(pattern: String, reason: String)] = [
        (#"\bdo\s+shell\s+script\b"#, "shell command execution"),
        (#"\bdo\s+script\b"#, "Terminal/iTerm command injection"),
        (#"\bload\s+script\b"#, "dynamic AppleScript loading"),
        (#"\brun\s+script\b"#, "dynamic AppleScript evaluation"),
        (#"\busing\s+terms\s+from\b"#, "scripting addition loading"),
        (#"\bmount\s+volume\b"#, "disk volume mounting"),
        (#"\bsystem\s+attribute\b"#, "environment variable read"),
        (#"\bsystem\s+info\b"#, "system metadata read"),
        (#"\bcurrent\s+application\b"#, "JXA-style application indirection"),
        (#"\bkeystroke\b"#, "synthetic keystroke (UI scripting)"),
        (#"\bkey\s+code\b"#, "synthetic key code (UI scripting)"),
        (#"\binfo\s+for\b"#, "filesystem metadata read"),
        // StandardAdditions filesystem primitives — usable WITHOUT a `tell
        // application` block. Without these, a top-level
        // `read POSIX file "/etc/passwd"` (or `write … to file …`,
        // `list folder`, `choose file`, `path to`) would slip past the
        // capability gate because the disallowed-target loop finds no
        // application name to reject.
        (#"\bread\s+(posix\s+)?(file|alias)\b"#, "filesystem read (Standard Additions)"),
        (#"\bwrite\s+\b"#, "filesystem write (Standard Additions)"),
        (#"\bpath\s+to\b"#, "host path discovery (Standard Additions)"),
        (#"\blist\s+folder\b"#, "directory enumeration (Standard Additions)"),
        (#"\bchoose\s+(file|folder|file\s+name)\b"#, "filesystem chooser dialog (Standard Additions)"),
        (#"\bsay\b"#, "speech synthesis (Standard Additions)"),
        (#"\brestart\b"#, "system restart"),
        (#"\bshut\s+down\b"#, "system shutdown"),
        (#"\beject\b"#, "volume eject"),
        (#"\bkeychain\b"#, "Keychain access"),
        (#"\bdisplay\s+dialog\b"#, "user dialog (phishing surface)"),
        (#"\bdisplay\s+notification\b"#, "user notification (phishing surface)"),
        (#"\$\.NS"#, "JXA Objective-C bridge"),
        (#"\bObjC\."#, "JXA Objective-C bridge"),
        (#"\bNSAppleScript\b"#, "nested NSAppleScript instantiation"),
        (#"\bAutomation\."#, "JXA automation API"),
        // BUG FIX (clipboard exfiltration gap): the user's clipboard may
        // contain passwords, OTP codes, or other secrets pasted by password
        // managers. `clipboard info`, `the clipboard`, and `set the clipboard
        // to …` let a script read or rewrite that material and return it as
        // the script's stdout (or silently swap it). All clipboard surface
        // is forbidden at the inner gate.
        (#"\bclipboard\b"#, "clipboard read/write"),
        // BUG FIX (variable-tell bypass): `tell <ident>` where ident was
        // previously bound to an application reference (`set f to application
        // "Finder"` or `a reference to application "Finder"`) reaches an app
        // target without matching the `tell application "X"` regex, so the
        // disallowed-target loop never sees it. Forbid the binding forms so
        // every application reference must appear inside a literal
        // `tell application "X"` block that the allowlist can inspect.
        (#"\ba\s+reference\s+to\s+application\b"#, "indirect application reference (variable-tell bypass)"),
        (#"=\s*application\s+(id\s+)?""#, "indirect application reference (variable-tell bypass)"),
        (#"\bset\s+\S+\s+to\s+application\s+(id\s+)?""#, "indirect application reference (variable-tell bypass)"),
        // BUG FIX (file alias bypass): `POSIX file "/etc/passwd"` and the
        // `alias "Path:to:file"` form can construct file references that
        // Standard Additions verbs operate on. The verbs themselves are
        // forbidden above; this closes off building the reference at all.
        (#"\bposix\s+file\b"#, "POSIX file reference construction"),
        (#"\balias\s+"#, "alias reference construction"),
    ]

    /// Default allowlist of AppleScript app targets (literal name, lowercased
    /// because AppleScript identifiers are case-insensitive). Apps NOT in
    /// this set cause the script to be rejected even if the user's per-bundle
    /// "Approved hosts" allowlist would otherwise let them through.
    ///
    /// Excluded by design (not exhaustive):
    ///   - **Finder** — its scripting dictionary includes `delete`, `move`,
    ///     `empty trash`, `eject`, and `open with`, which let the script
    ///     reach files the agent should not touch.
    ///   - **System Events** — has UI scripting (keystroke/click), file
    ///     operations, process listing, login-item manipulation, and
    ///     application launch. Far too broad for a capability surface.
    ///   - **Terminal / iTerm / Alacritty / WezTerm / Kitty** — tell
    ///     blocks against any terminal app would let the script issue
    ///     arbitrary shell commands via `do script`.
    ///   - **Script Editor / Automator** — could load and run other scripts
    ///     via the `open document` verb.
    ///   - **Keychain Access** — could exfiltrate stored credentials.
    ///
    /// The included list covers the legitimate automation scenarios the
    /// agent serves from AppleScript (Calendar, Reminders, Notes, Mail,
    /// Music, Messages, Contacts, Photos, Pages/Numbers/Keynote, Safari,
    /// TextEdit, Maps, Books). Sensitive operations against these apps
    /// (sending a Message, creating a Reminder) still trip the matrix's
    /// `host_applescript` `.confirm` rule and the per-bundle allowlist —
    /// the capability allowlist is the inner-most gate, not the only gate.
    static let defaultAllowedAppleScriptApps: Set<String> = [
        "calendar",
        "reminders",
        "notes",
        "mail",
        "music",
        "messages",
        "contacts",
        "photos",
        "pages",
        "numbers",
        "keynote",
        "safari",
        "textedit",
        "maps",
        "books",
    ]

    /// Bundle-ID form of the same allowlist. Scripts that use
    /// `tell application id "com.apple.iCal"` instead of the literal name
    /// are validated against this set. Keep in sync with the literal-name
    /// allowlist above.
    static let defaultAllowedAppleScriptBundleIDs: Set<String> = [
        "com.apple.ical",
        "com.apple.reminders",
        "com.apple.notes",
        "com.apple.mail",
        "com.apple.music",
        "com.apple.mobilesms",       // Messages
        "com.apple.addressbook",     // Contacts
        "com.apple.photos",
        "com.apple.iwork.pages",
        "com.apple.iwork.numbers",
        "com.apple.iwork.keynote",
        "com.apple.safari",
        "com.apple.textedit",
        "com.apple.maps",
        "com.apple.ibooks",          // Books
    ]

    /// Result of inspecting an AppleScript against the capability allowlist.
    struct AppleScriptInspectionResult {
        let isBlocked: Bool
        let reason: String?

        var warningMessage: String {
            isBlocked ? (reason ?? "AppleScript blocked") : ""
        }
    }

    /// Inspect an AppleScript source against the capability allowlist.
    ///
    /// Pipeline:
    ///   1. Strip line comments (`-- ...`) and block comments (`(* ... *)`).
    ///      The original code did not strip comments — `do shell{--}script`
    ///      could split keywords across an inline comment to evade the
    ///      regex. With comments stripped before pattern matching this
    ///      class of evasion is closed.
    ///   2. Apply NFKC Unicode normalization. Cyrillic homoglyphs of
    ///      `do shell script` (e.g. Cyrillic 'о' for Latin 'o') get
    ///      normalized to canonical compatibility forms before matching.
    ///   3. Collapse AppleScript continuation chars (`\u{00AC}`) and
    ///      whitespace runs (kept from the prior implementation).
    ///   4. Reject any forbidden primitive (Step 1 of the capability model).
    ///   5. Extract every `tell application "X"` / `tell application id "Y"`
    ///      target. Reject if any target is not allowlisted (Step 2).
    static func inspectAppleScript(_ source: String) -> AppleScriptInspectionResult {
        // BUG FIX (homoglyph false-confidence): NFKC normalization does NOT
        // map Cyrillic/Greek/fullwidth lookalikes to Latin equivalents — those
        // are confusables across scripts, not compatibility-equivalent. The
        // only robust defense is to reject any non-ASCII character in
        // *executable* text (comments and string literals can carry Unicode
        // for legitimate purposes; everything else is parsed AppleScript and
        // has no need for Cyrillic 'о' or fullwidth 'ｓｈｅｌｌ').
        //
        // We strip comments and string literals first, then require the
        // remaining executable text to be 7-bit ASCII. NFKC is still applied
        // afterwards as defense-in-depth for the compatibility-mapped class
        // (fullwidth Latin → ASCII Latin via NFKC).

        // 1. Strip line comments (`--` to end of line).
        var stripped = source.replacingOccurrences(
            of: #"--[^\r\n]*"#, with: " ", options: .regularExpression
        )
        // 2. Strip block comments `(* ... *)`. AppleScript block comments
        //    don't nest by spec, so a single non-greedy regex covers them.
        stripped = stripped.replacingOccurrences(
            of: #"\(\*[\s\S]*?\*\)"#, with: " ", options: .regularExpression
        )
        // 3. Apply NFKC normalization on the comment-stripped source. This
        //    catches the compatibility-mapped homoglyph class (e.g. fullwidth
        //    `ｓｈｅｌｌ` → `shell`).
        var normalized = (stripped as NSString).precomposedStringWithCompatibilityMapping

        // 4. Collapse AppleScript line-continuations BEFORE the non-ASCII
        //    scan. The continuation glyph `¬` (U+00AC) is itself non-ASCII —
        //    if we scanned first, every legitimate multi-line script using
        //    line continuation would be rejected as a "homoglyph evasion".
        //    The comma continuation `,` (U+002C, ASCII) is also valid; we
        //    collapse it for parity. After this step `¬<newline>` becomes a
        //    single space, so it no longer appears as a non-ASCII scalar
        //    when the executable-text guard runs.
        normalized = normalized.replacingOccurrences(of: "\u{00AC}\n", with: " ")
        normalized = normalized.replacingOccurrences(
            of: "\u{00AC}\\s*\n", with: " ", options: .regularExpression
        )

        // 5. Build a string-literal-masked view by walking the source with a
        //    tiny state machine. The previous regex-based mask `"[^"\r\n]*"`
        //    failed in two ways:
        //      (a) it ignored backslash-escaped quotes (`\"`), so a string
        //          like `"contains \"do shell script\" inside"` would mask
        //          only `"contains \"` then leave `do shell script\" inside`
        //          as executable text, producing false positives.
        //      (b) it never matched strings that contained the continuation
        //          glyph or newlines, leaving long strings unmasked.
        //    The state machine handles `\` as an escape inside a string, so
        //    `\"` does NOT close the literal. Strings cannot span explicit
        //    newlines in AppleScript, so we still close on `\n`/`\r`. The
        //    result preserves the surrounding quotes (so the `tell
        //    application "X"` extractor below still works on `masked` for
        //    its allowlisted-name lookup) but replaces the interior with
        //    spaces — same length characters, no semantic content.
        let masked: String = {
            var out: [Character] = []
            out.reserveCapacity(normalized.count)
            var inString = false
            var escaped = false
            for ch in normalized {
                if !inString {
                    out.append(ch)
                    if ch == "\"" {
                        inString = true
                        escaped = false
                    }
                    continue
                }
                // Inside a string.
                if escaped {
                    // Previous char was an unescaped `\`; mask this char.
                    out.append(" ")
                    escaped = false
                    continue
                }
                if ch == "\\" {
                    escaped = true
                    out.append(" ")
                    continue
                }
                if ch == "\"" {
                    out.append("\"")
                    inString = false
                    continue
                }
                if ch == "\n" || ch == "\r" {
                    // Unterminated string at line break — close it
                    // defensively to avoid masking the rest of the file.
                    out.append(ch)
                    inString = false
                    continue
                }
                out.append(" ")
            }
            return String(out)
        }()

        // 6. Reject any non-ASCII outside of string literals. The scan
        //    operates on `masked` (string contents replaced with spaces) so
        //    legitimate Unicode in user-supplied strings is allowed; only
        //    executable text must be 7-bit ASCII (after line-continuation
        //    collapse above).
        for scalar in masked.unicodeScalars where scalar.value > 0x7F {
            return AppleScriptInspectionResult(
                isBlocked: true,
                reason: "AppleScript blocked — non-ASCII character in executable text (homoglyph evasion guard). Confine non-ASCII to string literals or comments."
            )
        }
        // 7. Lowercase both views because AppleScript keywords are
        //    case-insensitive. We need lowercased `masked` for the
        //    forbidden-primitive scan (which MUST NOT see string contents)
        //    and lowercased `normalized` for the `tell application "X"`
        //    extractor (which DOES need to read the string contents to
        //    extract the app name).
        let maskedLower = masked.lowercased()
        normalized = normalized.lowercased()
        // 8. Collapse whitespace runs in both views. Note: the line-
        //    continuation collapse already happened above (step 4) so the
        //    `¬<newline>` sequence is now just a space.
        let collapseWS: (String) -> String = { s in
            s.replacingOccurrences(
                of: "[ \\t]+", with: " ", options: .regularExpression
            )
        }
        normalized = collapseWS(normalized)
        let maskedForScan = collapseWS(maskedLower)

        // 9. Forbidden primitives — these are NEVER allowed.
        //    Scan the MASKED view so the same forbidden word appearing
        //    inside a string literal (e.g. a Notes-app body that mentions
        //    "do shell script" as descriptive text) does not falsely match.
        let maskedNS = maskedForScan as NSString
        let maskedRange = NSRange(location: 0, length: maskedNS.length)
        for (pattern, reason) in forbiddenAppleScriptPrimitives {
            // Patterns are already lowercase-tolerant (literal lowercase
            // letters), and the script has been lowercased above, so
            // `.caseInsensitive` is redundant but kept for safety.
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            if regex.firstMatch(in: maskedForScan, range: maskedRange) != nil {
                return AppleScriptInspectionResult(
                    isBlocked: true,
                    reason: "AppleScript blocked — disallowed primitive: \(reason)"
                )
            }
        }

        // 10. Extract every `tell application "X"` and `tell application id "Y"`
        //    target. Reject if any falls outside the allowlist. These run
        //    against `normalized` (string literals INTACT) so the regex can
        //    read the app name from inside the quotes.
        let nsString = normalized as NSString
        let fullRange = NSRange(location: 0, length: nsString.length)
        var disallowed: Set<String> = []
        var sawAllowedTellApplication = false
        if let regex = try? NSRegularExpression(
            pattern: #"\btell\s+application\s+id\s+"([^"]+)""#,
            options: [.caseInsensitive]
        ) {
            for match in regex.matches(in: normalized, range: fullRange) where match.numberOfRanges >= 2 {
                let id = nsString.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                if !defaultAllowedAppleScriptBundleIDs.contains(id) {
                    disallowed.insert("id:\(id)")
                } else {
                    sawAllowedTellApplication = true
                }
            }
        }
        if let regex = try? NSRegularExpression(
            // The negative lookahead skips `tell application id "..."` —
            // those are validated as bundle IDs above. Without it, the
            // bundle-ID form would ALSO match this pattern with `target
            // = "id"`, which would always fail the literal-name lookup.
            pattern: #"\btell\s+application\s+(?!id\s+")"([^"]+)""#,
            options: [.caseInsensitive]
        ) {
            for match in regex.matches(in: normalized, range: fullRange) where match.numberOfRanges >= 2 {
                let name = nsString.substring(with: match.range(at: 1))
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                if !defaultAllowedAppleScriptApps.contains(name) {
                    disallowed.insert(name)
                } else {
                    sawAllowedTellApplication = true
                }
            }
        }

        if !disallowed.isEmpty {
            let listed = disallowed.sorted().joined(separator: ", ")
            return AppleScriptInspectionResult(
                isBlocked: true,
                reason: "AppleScript blocked — disallowed app target(s): \(listed). Allowed apps: \(defaultAllowedAppleScriptApps.sorted().joined(separator: ", "))"
            )
        }

        // 7. Require at least one allowlisted `tell application` block.
        //    Without this, a script that only uses StandardAdditions
        //    primitives at the top level (no `tell application "X"` block
        //    anywhere) passes the disallowed-target loop trivially because
        //    no targets are extracted to reject. The forbidden-primitive
        //    list catches the dangerous Standard Additions verbs, but the
        //    capability model is "agent can drive THESE apps", and an
        //    AppleScript with no application target is outside that model.
        if !sawAllowedTellApplication {
            return AppleScriptInspectionResult(
                isBlocked: true,
                reason: "AppleScript blocked — script has no allowlisted `tell application \"X\"` block. Allowed apps: \(defaultAllowedAppleScriptApps.sorted().joined(separator: ", "))"
            )
        }

        return AppleScriptInspectionResult(isBlocked: false, reason: nil)
    }

    /// Run an AppleScript and return its stdout. NSAppleScript runs the
    /// script in-process and respects Automation permissions per target app.
    ///
    /// **Security:** Before execution, the script is inspected against a
    /// positive-policy capability allowlist (see `inspectAppleScript`). The
    /// script is rejected unless every `tell application` target is in
    /// `defaultAllowedAppleScriptApps` AND no forbidden primitive appears
    /// (shell escape, dynamic script eval, scripting-addition loading, UI
    /// scripting, JXA bridge primitives). This is the inner-most of three
    /// gates: (1) the matrix's `host_applescript` `.confirm` tier surfaces
    /// a per-call dialog, (2) the per-bundle "Approved hosts" allowlist
    /// requires per-app approval, (3) this capability allowlist rejects
    /// scripts whose contents reach below the legitimate `tell <app>`
    /// surface. The previous regex blocklist was replaced because every
    /// audit cycle found new evasion classes (Unicode homoglyphs, comment
    /// splits, runtime string concatenation, scripting addition loading).
    func runAppleScript(_ source: String) throws -> String {
        // Capability-allowlist inspection — see `inspectAppleScript`.
        let inspection = Self.inspectAppleScript(source)
        if inspection.isBlocked {
            BiscuitsLog.hostControl.warning("AppleScript blocked: \(inspection.warningMessage)")
            throw HostControlError.appleScriptError(inspection.warningMessage)
        }

        #if canImport(AppKit)
        var errorInfo: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            throw HostControlError.appleScriptError("Failed to compile AppleScript")
        }
        let result = script.executeAndReturnError(&errorInfo)
        if let err = errorInfo {
            let msg = (err[NSAppleScript.errorMessage] as? String) ?? "Unknown AppleScript error"
            throw HostControlError.appleScriptError(msg)
        }
        return result.stringValue ?? ""
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    // MARK: Open URL / file

    func openURL(_ urlString: String) throws {
        #if canImport(AppKit)
        guard let url = URL(string: urlString) else {
            throw HostControlError.appleScriptError("Invalid URL: \(urlString)")
        }
        // SECURITY: Only allow http and https schemes to prevent the agent
        // from invoking arbitrary URL handlers (ssh://, smb://, file://, etc.)
        // on the user's real Mac.
        let allowedSchemes: Set<String> = ["http", "https"]
        guard let scheme = url.scheme?.lowercased(), allowedSchemes.contains(scheme) else {
            throw HostControlError.appleScriptError("URL scheme '\(url.scheme ?? "none")' is not allowed. Only http and https are supported.")
        }
        NSWorkspace.shared.open(url)
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    /// Sensitive directories on the host Mac that the agent must never open.
    /// These contain credentials, secrets, or private user data.
    private static let blockedPathPrefixes: [String] = [
        ".ssh", ".gnupg", ".aws", ".azure", ".gcloud", ".config/gcloud",
        ".kube", ".docker", ".npmrc", ".pypirc", ".netrc",
        "Library/Keychains", "Library/Cookies", "Library/Accounts",
        "Library/Application Support/com.apple.TCC",
        "Library/Messages", "Library/Mail",
        "Library/Safari/History.db", "Library/Safari/Bookmarks.plist",
        // BUG FIX: third-party password manager / vault containers under
        // Group Containers carry encrypted-at-rest vault data — opening the
        // raw vault file can reveal metadata even before decryption.
        "Library/Group Containers",
    ]

    /// Absolute system-level paths that must never be opened regardless of
    /// home-relative containment. The original blockedPathPrefixes were all
    /// computed under `$HOME` — files like `/etc/passwd` or
    /// `/private/var/db/dslocal/*` walked past every check.
    /// BUG FIX: add an absolute-path blocklist so the dotfile rule isn't the
    /// only line of defense for system-level secrets.
    private static let blockedAbsolutePathPrefixes: [String] = [
        "/etc",
        "/private/etc",
        "/var/db",
        "/private/var/db",
        "/var/root",
        "/private/var/root",
        "/usr/local/etc",
        "/Library/Keychains",
        "/Library/Application Support/com.apple.TCC",
    ]

    func openFile(_ path: String) throws {
        #if canImport(AppKit)
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        // SECURITY: resolve symlinks BEFORE running the blocked-prefix check.
        // Without this, a benign symlink under ~/Documents pointing at
        // ~/.ssh/id_rsa (or any blocked target) walks past every check below —
        // the path components are not hidden, the relative-to-home prefix
        // doesn't match a blocked entry, and `NSWorkspace.shared.open` then
        // follows the symlink to the real target. resolvingSymlinksInPath()
        // collapses the symlink so blocked-prefix matches operate on the
        // real destination.
        let resolvedURL = url.resolvingSymlinksInPath()
        let standardized = resolvedURL.standardizedFileURL.path

        // SECURITY: Block path traversal via ".." components — check both the
        // raw user input AND the resolved path components so a symlink chain
        // that re-introduces ".." segments is rejected.
        if path.contains("..") || standardized.contains("/../") {
            throw HostControlError.appleScriptError("Path traversal ('..') is not allowed: \(path)")
        }

        // SECURITY: Block dotfiles (hidden files/directories) on the resolved
        // path so a symlink target inside ~/.ssh is also caught.
        let components = standardized.split(separator: "/")
        for component in components {
            if component.hasPrefix(".") && component != "." {
                throw HostControlError.appleScriptError("Access to hidden files/directories is not allowed: \(path)")
            }
        }

        // BUG FIX (hardlink blindness): `resolvingSymlinksInPath()` collapses
        // symlinks but is BLIND to hardlinks. A hardlink at
        // `~/Documents/notes.txt` pointing at the SSH key inode looks like a
        // regular file — the dotfile-prefix and blocked-prefix loops below
        // examine the path components and never see anything sensitive. The
        // only robust mitigation is to restrict `openFile` to an explicit
        // allowlist of user-visible folders (Documents / Downloads / Desktop
        // / Public / the picked workspace root and AgentOS-managed roots).
        // The user can still hand-confirm files outside this subtree via the
        // matrix's `.confirm` tier when they actually want to open them.
        let home = NSHomeDirectory()
        let homeWithSep = home.hasSuffix("/") ? home : home + "/"
        let allowedRootsAbsolute: [String] = [
            homeWithSep + "Documents",
            homeWithSep + "Downloads",
            homeWithSep + "Desktop",
            homeWithSep + "Public",
            homeWithSep + "Pictures",
            homeWithSep + "Movies",
            homeWithSep + "Music"
        ]
        // The user's chosen workspace is implicitly allowed. We use the
        // canonical (symlink-resolved) form so the prefix check below sees
        // the same shape as `standardized`.
        var allowedRoots = allowedRootsAbsolute
        if AgentOSPaths.isConfigured {
            let workspaceRoot = AgentOSPaths.root.standardizedFileURL.path
            let canonical = URL(fileURLWithPath: workspaceRoot)
                .resolvingSymlinksInPath()
                .standardizedFileURL.path
            allowedRoots.append(canonical)
        }
        var inAllowed = false
        for root in allowedRoots {
            let rootWithSep = root.hasSuffix("/") ? root : root + "/"
            if standardized == root || standardized.hasPrefix(rootWithSep) {
                inAllowed = true
                break
            }
        }
        if !inAllowed {
            throw HostControlError.appleScriptError("openFile refuses '\(path)' — only files under Documents/Downloads/Desktop/Public/Pictures/Movies/Music or the workspace root may be opened. The hardlink-blind path-traversal guards are insufficient outside these allowlisted subtrees.")
        }

        // SECURITY: Block known sensitive directories against the resolved
        // (symlink-followed) path, not the user-supplied one.
        let relativePath = standardized.hasPrefix(home + "/")
            ? String(standardized.dropFirst(home.count + 1))
            : standardized
        // BUG FIX: anchor each prefix with a trailing `/` (or exact equality)
        // so `.aws` does not falsely match `.awesome/` and `Library/Mail` does
        // not falsely match `Library/MailX/`. The previous bare `hasPrefix`
        // over-blocked siblings AND was a containment-confusion footgun on
        // future entries.
        for prefix in Self.blockedPathPrefixes {
            if relativePath == prefix || relativePath.hasPrefix(prefix + "/") {
                throw HostControlError.appleScriptError("Access to '\(prefix)' is blocked for security")
            }
        }
        // BUG FIX: block absolute system-level paths — these are not under
        // $HOME so the home-relative loop above silently lets them through.
        // Standardized path is symlink-resolved.
        for prefix in Self.blockedAbsolutePathPrefixes {
            if standardized == prefix || standardized.hasPrefix(prefix + "/") {
                throw HostControlError.appleScriptError("Access to '\(prefix)' is blocked for security")
            }
        }

        guard FileManager.default.fileExists(atPath: standardized) else {
            throw HostControlError.appleScriptError("File not found: \(path)")
        }
        NSWorkspace.shared.open(resolvedURL)
        #else
        throw HostControlError.axNotAvailable
        #endif
    }

    // MARK: - Internal AX helpers

    #if canImport(AppKit)

    /// Resolved window: keeps both the AX element and the user-facing
    /// descriptor so the activity indicator has the frame to draw against.
    private struct ResolvedWindow {
        let element: AXUIElement
        let descriptor: HostWindow
    }

    private func resolveWindow(windowID: String) throws -> ResolvedWindow {
        let parts = windowID.split(separator: ":")
        guard parts.count == 2,
              let pid = pid_t(parts[0]),
              let idx = Int(parts[1]) else {
            throw HostControlError.windowNotFound(windowID)
        }
        let appElement = AXUIElementCreateApplication(pid)
        var windowsValue: CFTypeRef?
        let res = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
        guard res == .success,
              let windows = windowsValue as? [AXUIElement],
              idx >= 0,
              idx < windows.count else {
            throw HostControlError.windowNotFound(windowID)
        }
        let window = windows[idx]
        let app = NSRunningApplication(processIdentifier: pid)
        let bid = app?.bundleIdentifier ?? ""
        let title = axStringAttribute(window, kAXTitleAttribute) ?? ""
        let frame = axFrameAttribute(window) ?? HostRect.zero
        let descriptor = HostWindow(
            id: windowID, pid: pid,
            appName: app?.localizedName ?? bid,
            title: title, frame: frame, isMain: idx == 0
        )
        return ResolvedWindow(element: window, descriptor: descriptor)
    }

    private func resolveElement(in root: AXUIElement, path: String) -> AXUIElement? {
        // path "0" = the root itself; "0/2/1" = root.children[2].children[1]
        let parts = path.split(separator: "/").map(String.init)
        guard parts.first == "0" else { return nil }
        var current = root
        for component in parts.dropFirst() {
            guard let i = Int(component) else { return nil }
            var childrenValue: CFTypeRef?
            let res = AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenValue)
            guard res == .success,
                  let children = childrenValue as? [AXUIElement],
                  i >= 0,
                  i < children.count else {
                return nil
            }
            current = children[i]
        }
        return current
    }

    private func walk(_ element: AXUIElement, depth: Int, path: String, limit: Int, rows: inout [HostAXNode]) {
        guard rows.count < limit, depth < 12 else { return }

        let role = axStringAttribute(element, kAXRoleAttribute) ?? "AXUnknown"
        let title = axStringAttribute(element, kAXTitleAttribute)
        let value = axStringAttribute(element, kAXValueAttribute)
        let frame = axFrameAttribute(element)

        // Cheap clickability heuristic — used so the agent can prioritize
        // actionable nodes when scanning the dump for what to press.
        let isClickable = supportsAction(element, action: kAXPressAction)

        rows.append(HostAXNode(
            role: role, title: title, value: value,
            path: path, depth: depth, frame: frame,
            isClickable: isClickable
        ))

        var childrenValue: CFTypeRef?
        let res = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenValue)
        guard res == .success, let children = childrenValue as? [AXUIElement] else { return }
        for (i, child) in children.enumerated() {
            if rows.count >= limit { break }
            walk(child, depth: depth + 1, path: "\(path)/\(i)", limit: limit, rows: &rows)
        }
    }

    private func axStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        let res = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard res == .success else { return nil }
        if let s = value as? String { return s.isEmpty ? nil : s }
        if let n = value as? NSNumber { return n.stringValue }
        return nil
    }

    private func axFrameAttribute(_ element: AXUIElement) -> HostRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posCF = posRef, let sizeCF = sizeRef,
              CFGetTypeID(posCF) == AXValueGetTypeID(),
              CFGetTypeID(sizeCF) == AXValueGetTypeID() else {
            return nil
        }
        // SAFETY: The CFGetTypeID() == AXValueGetTypeID() guards above
        // guarantee these are AXValue instances. Force-cast is intentional:
        // `as?` on a CF-bridged type emits a "conditional downcast will always
        // succeed" warning in modern Swift toolchains, and `as` is invalid
        // because the compiler can't prove the relationship statically.
        let posAxValue = posCF as! AXValue  // swiftlint:disable:this force_cast
        let sizeAxValue = sizeCF as! AXValue  // swiftlint:disable:this force_cast
        var pos = CGPoint.zero
        var size = CGSize.zero
        if AXValueGetType(posAxValue) == .cgPoint {
            AXValueGetValue(posAxValue, .cgPoint, &pos)
        }
        if AXValueGetType(sizeAxValue) == .cgSize {
            AXValueGetValue(sizeAxValue, .cgSize, &size)
        }
        return HostRect(x: Double(pos.x), y: Double(pos.y), width: Double(size.width), height: Double(size.height))
    }

    private func supportsAction(_ element: AXUIElement, action: String) -> Bool {
        var actionsRef: CFArray?
        let res = AXUIElementCopyActionNames(element, &actionsRef)
        guard res == .success, let actions = actionsRef as? [String] else { return false }
        return actions.contains(action)
    }

    private func focusedWindowDescriptor() -> HostWindow? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &focusedRef) == .success,
              let focusedCF = focusedRef,
              CFGetTypeID(focusedCF) == AXUIElementGetTypeID() else {
            return nil
        }
        // SAFETY: CFGetTypeID() == AXUIElementGetTypeID() guard above proved
        // this is AXUIElement. Force-cast is intentional — see AXValue comment.
        let focusedApp = focusedCF as! AXUIElement  // swiftlint:disable:this force_cast
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winCF = winRef,
              CFGetTypeID(winCF) == AXUIElementGetTypeID() else {
            return nil
        }
        let windowEl = winCF as! AXUIElement  // swiftlint:disable:this force_cast — guarded by CFGetTypeID
        let frame = axFrameAttribute(windowEl) ?? HostRect.zero
        let title = axStringAttribute(windowEl, kAXTitleAttribute) ?? ""
        // PID lookup is best-effort — frontmost app is good enough for the indicator.
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        let frontName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
        return HostWindow(
            id: "\(frontPID):focused", pid: frontPID,
            appName: frontName, title: title,
            frame: frame, isMain: true
        )
    }

    private func postSyntheticClick(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
        let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    /// Maximum characters host_type will synthesize per call. The agent can
    /// always chain multiple calls if it really needs to dump a big buffer,
    /// but a single 1 MB synthetic-typing call would flood the event tap and
    /// can freeze the system. BUG FIX: cap to keep the event tap responsive.
    private static let maxSyntheticTypeChars = 10_000

    private func postSyntheticTyping(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        let bounded = text.count <= Self.maxSyntheticTypeChars
            ? text
            : String(text.prefix(Self.maxSyntheticTypeChars))
        for scalar in bounded.unicodeScalars {
            // CGEventKeyboardSetUnicodeString accepts a UTF-16 buffer; one
            // scalar at a time keeps the surrogate pair handling simple.
            let utf16 = Array(String(scalar).utf16)
            if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    #endif
}
