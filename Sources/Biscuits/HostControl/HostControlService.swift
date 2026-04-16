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
        persistentAllowedBundleIDs.insert(bundleID)
        allowedBundleIDs.insert(bundleID)
        persist()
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
            let actionResult = AXUIElementPerformAction(element, kAXPressAction as CFString)
            if actionResult == .success { return }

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

    /// Dangerous AppleScript patterns that could escape the sandbox or access
    /// sensitive data on the host Mac. Each entry is a case-insensitive regex
    /// pattern and a human-readable reason shown to the user if blocked.
    ///
    /// SECURITY: All patterns are matched with `.caseInsensitive` since
    /// AppleScript keywords are case-insensitive. The `\s+` is sufficient
    /// for AppleScript continuations (`\302\254` aka `option-L`), since
    /// `inspectAppleScript` normalizes the source first.
    static let dangerousAppleScriptPatterns: [(pattern: String, reason: String)] = [
        // Shell escape — lets the script run arbitrary shell commands on the real Mac
        (#"do\s+shell\s+script"#, "Executes a shell command on the host Mac"),
        // Keychain access — credential theft
        (#"keychain"#, "Accesses the macOS Keychain"),
        // System Events file operations — reads/writes outside the sandbox
        (#"System\s+Events.*(?:file|folder|disk\s+item|entire\s+contents)"#,
         "System Events file operations can read/write arbitrary files"),
        // Finder move/delete — destructive filesystem operations
        (#"tell\s+application\s+\"Finder\".*(?:delete|move|empty\s+trash)"#,
         "Finder delete/move operations"),
        // osascript nesting — meta-execution to bypass content checks
        (#"do\s+script\s+.*osascript"#, "Nested osascript execution"),
        // Terminal/iTerm command injection
        (#"tell\s+application\s+\"(?:Terminal|iTerm)\".*do\s+script"#,
         "Executes commands in Terminal/iTerm"),
        // Disk image mounting — could mount malicious DMGs
        (#"do\s+shell\s+script.*hdiutil"#, "Disk image operations"),
        // Process kill — could terminate security-sensitive processes
        (#"do\s+shell\s+script.*(?:kill|killall|pkill)"#, "Process termination"),
        // Defaults write — modify system/app preferences
        (#"do\s+shell\s+script.*defaults\s+write"#, "Modifying system preferences"),
        // Password/credential prompts designed to phish the user
        (#"display\s+dialog.*(?:password|passphrase|credential|secret|token)"#,
         "Suspicious password prompt (possible phishing)"),
        // JXA (JavaScript for Automation) patterns — same power as AppleScript
        // but with different syntax that the above patterns wouldn't catch.
        (#"ObjC\.import"#, "JXA Objective-C bridge import"),
        (#"\$\.NSTask"#, "JXA NSTask — can run arbitrary shell commands"),
        (#"app\.doShellScript"#, "JXA shell command execution"),
        (#"Application\s*\(\s*[\"'](?:Terminal|iTerm)"#, "JXA Terminal/iTerm access"),
        (#"currentApplication"#, "JXA current application access"),
        (#"NSAppleScript"#, "Nested AppleScript execution via JXA"),
        (#"Automation\.getDisplayString"#, "JXA automation access"),
    ]

    /// Result of inspecting an AppleScript for dangerous patterns.
    struct AppleScriptInspectionResult {
        let isBlocked: Bool
        let matchedPatterns: [(pattern: String, reason: String)]

        var warningMessage: String {
            if matchedPatterns.isEmpty { return "" }
            let reasons = matchedPatterns.map { "  - \($0.reason)" }.joined(separator: "\n")
            return "AppleScript blocked — dangerous patterns detected:\n\(reasons)"
        }
    }

    /// Inspect an AppleScript source for dangerous patterns before execution.
    /// Returns an inspection result indicating whether the script should be blocked.
    ///
    /// The source is normalized before scanning: AppleScript continuation
    /// characters (`\u{00AC}` aka option-L, `\302\254` in UTF-8) followed
    /// by a newline are collapsed so that split-keyword evasions like
    /// `do shell\u{00AC}\nscript` are matched correctly.
    static func inspectAppleScript(_ source: String) -> AppleScriptInspectionResult {
        // Normalize: collapse continuation characters + newline into a single space.
        var normalized = source.replacingOccurrences(of: "\u{00AC}\n", with: " ")
        // Also collapse line continuations with trailing whitespace before newline.
        normalized = normalized.replacingOccurrences(of: "\u{00AC}\\s*\n", with: " ",
                                                      options: .regularExpression)
        // Collapse multiple spaces/tabs into a single space for pattern matching.
        normalized = normalized.replacingOccurrences(of: "[ \\t]+", with: " ",
                                                      options: .regularExpression)

        var matched: [(pattern: String, reason: String)] = []
        for (pattern, reason) in dangerousAppleScriptPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               regex.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) != nil {
                matched.append((pattern, reason))
            }
        }
        return AppleScriptInspectionResult(isBlocked: !matched.isEmpty, matchedPatterns: matched)
    }

    /// Run an AppleScript and return its stdout. NSAppleScript runs the
    /// script in-process and respects Automation permissions per target app.
    ///
    /// **Security:** Before execution, the script is inspected for dangerous
    /// patterns (shell escape, Keychain access, file system operations via
    /// System Events, etc.). If any pattern matches, the script is rejected
    /// with a descriptive error. This is defense-in-depth on top of the
    /// `confirm` permission tier and per-app allowlist.
    func runAppleScript(_ source: String) throws -> String {
        // Content inspection — block dangerous patterns before execution.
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
    ]

    func openFile(_ path: String) throws {
        #if canImport(AppKit)
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let standardized = url.standardizedFileURL.path

        // SECURITY: Block path traversal via ".." components.
        if path.contains("..") {
            throw HostControlError.appleScriptError("Path traversal ('..') is not allowed: \(path)")
        }

        // SECURITY: Block dotfiles (hidden files/directories).
        let components = standardized.split(separator: "/")
        for component in components {
            if component.hasPrefix(".") && component != "." {
                throw HostControlError.appleScriptError("Access to hidden files/directories is not allowed: \(path)")
            }
        }

        // SECURITY: Block known sensitive directories.
        let home = NSHomeDirectory()
        let relativePath = standardized.hasPrefix(home)
            ? String(standardized.dropFirst(home.count + 1))
            : standardized
        for prefix in Self.blockedPathPrefixes {
            if relativePath.hasPrefix(prefix) {
                throw HostControlError.appleScriptError("Access to '\(prefix)' is blocked for security")
            }
        }

        guard FileManager.default.fileExists(atPath: standardized) else {
            throw HostControlError.appleScriptError("File not found: \(path)")
        }
        NSWorkspace.shared.open(url)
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

    private func postSyntheticTyping(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        for scalar in text.unicodeScalars {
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
