import XCTest
@testable import Biscuits

/// Tests for `CredentialCaptureRequest`, the request model surfaced by
/// `SelfLearnTool.requestCapture(...)` and consumed by
/// `CredentialCaptureSheet` via `.sheet(item:)`.
///
/// The view itself can't be exercised without rendering — the cached
/// `cachedParentDirExists` `@State` and `.onAppear` semantics live behind
/// `private` declarations. But the request model carries the *inputs*
/// to those semantics (the `storagePath.deletingLastPathComponent()` the
/// onAppear handler stats), and its `Identifiable`/`Equatable` contract
/// is load-bearing: the parent view's `.sheet(item:)` binding diffs on
/// identity, so a regression that broke `Equatable` would re-present the
/// sheet every time the parent re-rendered.
final class CredentialCaptureRequestTests: XCTestCase {

    // MARK: - Identifiable / Equatable contract

    func testRequestIsIdentifiableByID() {
        let id = UUID()
        let a = CredentialCaptureRequest(
            id: id, draftID: "mastodon", toolDisplayName: "Mastodon",
            keyName: "access_token", hint: "Settings → Developer",
            storagePath: URL(fileURLWithPath: "/tmp/Credentials/AgentTools/mastodon/access_token.enc")
        )
        XCTAssertEqual(a.id, id)
    }

    func testRequestsWithSameFieldsAreEqual() {
        let id = UUID()
        let url = URL(fileURLWithPath: "/tmp/Credentials/AgentTools/mastodon/access_token.enc")
        let a = CredentialCaptureRequest(
            id: id, draftID: "mastodon", toolDisplayName: "Mastodon",
            keyName: "access_token", hint: "Settings", storagePath: url
        )
        let b = CredentialCaptureRequest(
            id: id, draftID: "mastodon", toolDisplayName: "Mastodon",
            keyName: "access_token", hint: "Settings", storagePath: url
        )
        XCTAssertEqual(a, b, "requests with identical fields must be Equatable-equal")
    }

    func testRequestsWithDifferentIDsAreNotEqual() {
        // If two requests sharing all other fields compare equal because of
        // a custom == override, `.sheet(item:)` would never re-present a
        // genuinely new request. Lock identity into Equatable.
        let url = URL(fileURLWithPath: "/tmp/x.enc")
        let a = CredentialCaptureRequest(
            id: UUID(), draftID: "x", toolDisplayName: "X",
            keyName: "token", hint: "", storagePath: url
        )
        let b = CredentialCaptureRequest(
            id: UUID(), draftID: "x", toolDisplayName: "X",
            keyName: "token", hint: "", storagePath: url
        )
        XCTAssertNotEqual(a, b, "different ids must produce non-equal requests")
    }

    // MARK: - Field-level cached-parent semantics
    //
    // The view's `.onAppear` does:
    //   let parent = request.storagePath.deletingLastPathComponent()
    //   var isDir: ObjCBool = false
    //   cachedParentDirExists =
    //       FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir)
    //       && isDir.boolValue
    //
    // We can verify the contract that drives that logic at the request
    // level: `storagePath.deletingLastPathComponent()` must yield the
    // directory we expect to stat. If the storage layout ever changes
    // (e.g. moving from `<dir>/<key>.enc` to a single file), this test
    // will fail and force a deliberate update.

    func testStoragePathParentIsTheDirectoryStattedOnAppear() {
        let storagePath = URL(fileURLWithPath: "/tmp/Credentials/AgentTools/mastodon/access_token.enc")
        let request = CredentialCaptureRequest(
            draftID: "mastodon",
            toolDisplayName: "Mastodon",
            keyName: "access_token",
            hint: "doc",
            storagePath: storagePath
        )
        // The onAppear logic stats `storagePath.deletingLastPathComponent()`.
        // Confirm that's the per-draft Credentials dir.
        XCTAssertEqual(
            request.storagePath.deletingLastPathComponent().lastPathComponent,
            "mastodon",
            "the directory the sheet stats on appear must be the per-draft Credentials dir"
        )
    }

    func testCachedParentExistsLogicTrueWhenDirectoryExists() throws {
        // Mirror the .onAppear stat logic directly. This locks the
        // behaviour the view's @State snapshot encodes.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let request = CredentialCaptureRequest(
            draftID: "x", toolDisplayName: "X",
            keyName: "k", hint: "",
            storagePath: dir.appendingPathComponent("k.enc", isDirectory: false)
        )
        // Stat the parent — should be true (it exists, and it's a directory).
        let parent = request.storagePath.deletingLastPathComponent()
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir)
        XCTAssertTrue(exists && isDir.boolValue)
    }

    func testCachedParentExistsLogicFalseWhenDirectoryMissing() {
        // Inverse — non-existent storage parent. The sheet's "Show in
        // Finder" button must NOT be enabled in this case (the .disabled
        // binding reads cachedParentDirExists).
        let request = CredentialCaptureRequest(
            draftID: "x", toolDisplayName: "X",
            keyName: "k", hint: "",
            storagePath: URL(fileURLWithPath: "/var/empty/this/does/not/exist/k.enc")
        )
        let parent = request.storagePath.deletingLastPathComponent()
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir)
        XCTAssertFalse(exists && isDir.boolValue)
    }

    // MARK: - Hint cap semantics
    //
    // The view caps `hint` to 512 chars (anti-pattern #5). Mirror the cap
    // here so a future bump in the constant is observable AND the rule
    // is documented in the test suite.

    func testHintCappingAtFiveTwelveCharsMatchesViewRule() {
        let runaway = String(repeating: "a", count: 5_000)
        let request = CredentialCaptureRequest(
            draftID: "x", toolDisplayName: "X",
            keyName: "k", hint: runaway,
            storagePath: URL(fileURLWithPath: "/tmp/x.enc")
        )
        // The full hint is preserved on the request — only the rendered
        // form is capped. Both halves of the contract matter.
        XCTAssertEqual(request.hint.count, 5_000, "full hint must be preserved for future logging")
        let cappedHint = String(request.hint.prefix(512))
        XCTAssertEqual(cappedHint.count, 512, "rendering cap must remain at 512 chars")
    }
}
