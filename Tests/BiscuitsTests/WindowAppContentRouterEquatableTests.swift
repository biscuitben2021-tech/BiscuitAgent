import XCTest
import SwiftUI
@testable import Biscuits

/// Tests for `WindowAppContentRouter`'s `Equatable` conformance
/// (Sources/Biscuits/Views/Desktop/WindowChromeView.swift).
///
/// `WindowAppContentRouter` is the app-content renderer mounted inside
/// every workspace window. Its Equatable conformance is load-bearing for
/// the project guardrails UI anti-pattern #2 / #4 (per-token re-evaluation): the
/// parent `WindowChromeView` updates its `dragOffset` 60× per second
/// during a drag, and SwiftUI uses the conformance — via `.equatable()`
/// — to short-circuit `body` recomputation when nothing meaningful
/// changed. If the conformance drifts (extra fields not checked, or
/// inverted comparison), the entire content of every workspace window
/// re-evaluates on every drag tick, which stalls the desktop and
/// surfaces as a blank window.
@MainActor
final class WindowAppContentRouterEquatableTests: XCTestCase {

    // MARK: - Equal: identical appID + flags

    /// Two routers with the same `appID`, `acceptsFileDrop`, and
    /// `isDropTargeted` MUST compare equal — the `onDrop` closure is
    /// intentionally NOT part of the equality check (closures aren't
    /// equatable, and re-creating the closure on every parent body
    /// is the normal SwiftUI pattern).
    func testEqualWhenAllFieldsMatch() {
        let a = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: true,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        let b = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: true,
            isDropTargeted: .constant(false),
            onDrop: { _ in false }  // different closure
        )
        XCTAssertEqual(a, b,
                       "closures are not part of equality; identical inputs must compare equal")
    }

    // MARK: - Not equal: differing appID

    /// Different `appID` MUST yield not-equal — otherwise switching
    /// the window's content from `files` to `terminal` would not
    /// rebuild the inner view tree and the user would still see
    /// the file browser.
    func testNotEqualWhenAppIDDiffers() {
        let a = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: false,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        let b = WindowAppContentRouter(
            appID: "terminal",
            acceptsFileDrop: false,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        XCTAssertNotEqual(a, b,
                          "appID change must invalidate the cached body")
    }

    // MARK: - Not equal: differing acceptsFileDrop flag

    /// Toggling `acceptsFileDrop` from false → true means a file-drop
    /// overlay needs to mount; the cached body MUST be invalidated.
    func testNotEqualWhenAcceptsFileDropDiffers() {
        let a = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: false,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        let b = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: true,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        XCTAssertNotEqual(a, b)
    }

    // MARK: - Not equal: differing isDropTargeted

    /// `isDropTargeted` flipping from false → true MUST invalidate the
    /// cached body so the drop highlight overlay mounts immediately
    /// when the user drags a file into the window.
    func testNotEqualWhenIsDropTargetedDiffers() {
        let a = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: true,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        let b = WindowAppContentRouter(
            appID: "files",
            acceptsFileDrop: true,
            isDropTargeted: .constant(true),
            onDrop: { _ in true }
        )
        XCTAssertNotEqual(a, b,
                          "drop-target state change must surface the highlight overlay")
    }

    // MARK: - Reflexivity (defensive)

    /// `a == a` MUST hold. This is a smoke test against the kind of
    /// pathological equality that returns false for self — would
    /// thrash the SwiftUI body recomputation cache continuously.
    func testReflexive() {
        let a = WindowAppContentRouter(
            appID: "browser",
            acceptsFileDrop: false,
            isDropTargeted: .constant(false),
            onDrop: { _ in true }
        )
        XCTAssertEqual(a, a)
    }
}
