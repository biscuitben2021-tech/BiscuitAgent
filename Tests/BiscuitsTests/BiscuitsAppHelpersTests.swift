import XCTest
@testable import Biscuits

/// Tests for helper types declared inside `App/BiscuitsApp.swift`.
///
/// Focuses on `AgentOSMenuBarInstaller` — the lazy "install once per
/// process" wrapper that owns the menu-bar status item. The contract is:
///
///   - First call to `installIfNeeded(vmState:)` installs the menu bar.
///   - Subsequent calls are no-ops (the menu-bar item should not be
///     re-installed, which would leak `NSStatusItem` instances and stack
///     duplicate icons in the macOS menu bar).
///
/// We can't peek at the underlying `Flag.installed` (it's `private`), so
/// we drive the public surface and rely on the fact that re-installing
/// would alter `NSStatusBar.system.items` — counting before/after lets us
/// assert that a second call produces no new status item.
///
/// `AppearanceSchemeModifier` is `private`, so it isn't reachable from
/// tests. Its single responsibility (mapping `AppearanceMode` to a
/// `ColorScheme?`) is implicitly covered by the `AppearanceMode` enum's
/// `resolvedScheme`-style consumers in the chat UI.
@MainActor
final class BiscuitsAppHelpersTests: XCTestCase {

    /// Calling `installIfNeeded(vmState:)` twice in a row must NOT register
    /// the menu-bar item twice. Without the install-once flag, every scene
    /// `onAppear` (including reactivation after window close/re-open) would
    /// add another status item.
    func testAgentOSMenuBarInstallerOnlyInstallsOnce() {
        let installer = AgentOSMenuBarInstaller()
        let vmState = VMState()

        let before = NSStatusBar.system.value(forKey: "items") as? [Any]
        let beforeCount = before?.count ?? 0

        installer.installIfNeeded(vmState: vmState)
        installer.installIfNeeded(vmState: vmState) // duplicate call

        let after = NSStatusBar.system.value(forKey: "items") as? [Any]
        let afterCount = after?.count ?? 0

        // `NSStatusBar.system` is a process-wide singleton, so we can only
        // assert the DELTA from before to after — not the absolute count.
        // Two calls should add at most ONE new status item, never two.
        let delta = afterCount - beforeCount
        XCTAssertLessThanOrEqual(delta, 1,
            "AgentOSMenuBarInstaller installed the menu bar more than once. Delta=\(delta). The internal install-once flag is broken.")
    }

    /// Sanity: the installer can be constructed on the main actor without
    /// touching any other subsystem. (`AgentOSMenuBar` is `@MainActor`,
    /// so this is the no-deinit-side-effects guarantee.)
    func testAgentOSMenuBarInstallerInitDoesNotRequireVMState() {
        // Should not crash; should not panic. No assertions needed —
        // construction itself is the contract.
        _ = AgentOSMenuBarInstaller()
    }
}
