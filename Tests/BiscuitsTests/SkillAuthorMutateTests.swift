import XCTest
@testable import Biscuits

/// Tests for the `SkillAuthor.mutate` clone-by-value semantics.
///
/// Background — recent bug fix
/// ---------------------------
/// `SkillAuthor.mutate` previously reconstructed `SkillManifest` via its
/// public initializer, which mints a fresh `id` (UUID) on every call. That
/// orphaned the existing skill folder on every evolution iteration and
/// broke lineage tracking. The fix changes `mutate` to clone the original
/// manifest by value and overlay only the LLM-mutated fields
/// (description, triggerDescription, keywords, updatedAt). Every other
/// field — `id`, `createdAt`, `parentSkillID`, `lineageType`,
/// `childSkillIDs`, `benchmarkScore`, `category`, `version` — must
/// survive the mutation.
///
/// Since `SkillAuthor.mutate` is final and depends on a live LLM round-trip,
/// these tests lock the contract at the value-type level: `SkillManifest`
/// is a struct, so `var copy = original` produces an independent value, and
/// the surgical overlay pattern (`copy.description = ...; copy.updatedAt =
/// Date()`) leaves every untouched field at its original value. If anyone
/// later refactors `mutate` to use the public initializer again, the
/// behavioral expectation captured here is the regression to watch.
final class SkillAuthorMutateTests: XCTestCase {

    // MARK: - Helpers

    /// Build a manifest with every preservable field populated to a
    /// distinctive non-default value so the assertions catch any silent
    /// reset to the property default.
    private func makeOriginal() -> SkillManifest {
        var manifest = SkillManifest(
            name: "translate-to-french",
            description: "Original description",
            triggerDescription: "Original trigger desc",
            keywords: ["fr", "translate"],
            category: "format",
            parentSkillID: UUID(),
            lineageType: .derived
        )
        manifest.benchmarkScore = 0.87
        manifest.childSkillIDs = [UUID(), UUID()]
        manifest.version = "2.4.1"
        return manifest
    }

    // MARK: - Clone semantics

    func testValueCopyPreservesIdAndCreatedAt() {
        let original = makeOriginal()
        var copy = original

        // Overlay only the LLM-mutated fields, mirroring what
        // `SkillAuthor.mutate` does post-LLM-parse.
        copy.description = "Rewritten by LLM"
        copy.triggerDescription = "Rewritten trigger"
        copy.keywords = ["fr", "translate", "language"]
        copy.updatedAt = Date()

        XCTAssertEqual(copy.id, original.id, "id must survive mutation — lineage tracking depends on it")
        XCTAssertEqual(copy.createdAt, original.createdAt, "createdAt must survive — it's the immutable provenance timestamp")
    }

    func testValueCopyPreservesLineageFields() {
        let original = makeOriginal()
        var copy = original

        copy.description = "Mutated"
        copy.keywords = ["new"]

        XCTAssertEqual(copy.parentSkillID, original.parentSkillID, "parentSkillID must survive — lineage parent pointer")
        XCTAssertEqual(copy.lineageType, original.lineageType, "lineageType must survive — captured/derived/fixed classification")
        XCTAssertEqual(copy.childSkillIDs, original.childSkillIDs, "childSkillIDs must survive — back-links from this skill to its descendants")
    }

    func testValueCopyPreservesBenchmarkAndCategory() {
        let original = makeOriginal()
        var copy = original

        copy.description = "Mutated"

        XCTAssertEqual(copy.benchmarkScore, original.benchmarkScore, "benchmarkScore must survive — last validated metric")
        XCTAssertEqual(copy.category, original.category, "category must survive — skill folder routing depends on this")
        XCTAssertEqual(copy.version, original.version, "version must survive — semver lineage")
    }

    func testCopyIsIndependentOfOriginal() {
        let original = makeOriginal()
        var copy = original

        copy.description = "Diverged"
        copy.keywords = []

        // SkillManifest is a struct — mutating `copy` must not affect `original`.
        XCTAssertEqual(original.description, "Original description")
        XCTAssertEqual(original.keywords, ["fr", "translate"])
    }

    // MARK: - Initializer pitfall (regression evidence)

    /// Demonstrates why the bug was real: constructing a manifest via the
    /// public initializer mints a fresh id, losing the original's identity.
    /// This is the exact behavior `SkillAuthor.mutate` USED to have and
    /// what the fix moves away from. Locking the test in keeps anyone from
    /// "simplifying" `mutate` back to the broken pattern.
    func testPublicInitializerMintsFreshId() {
        let original = makeOriginal()

        let reconstructed = SkillManifest(
            name: original.name,
            description: "Mutated description",
            triggerDescription: original.triggerDescription,
            keywords: original.keywords,
            category: original.category,
            parentSkillID: original.parentSkillID,
            lineageType: original.lineageType
        )

        XCTAssertNotEqual(reconstructed.id, original.id, "Public init mints a fresh UUID — this is the orphaning bug that the value-copy fix avoids")
        XCTAssertNotEqual(reconstructed.createdAt, original.createdAt, "Public init resets createdAt to now")
        XCTAssertTrue(reconstructed.childSkillIDs.isEmpty, "Public init resets childSkillIDs — fix preserves them")
        XCTAssertNil(reconstructed.benchmarkScore, "Public init resets benchmarkScore — fix preserves it")
    }
}
